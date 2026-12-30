# Windows PowerShell 5.1. Dot-source; no side effects until functions are called.
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

function Read-Settings {
    $c = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'config.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    $root = [Environment]::ExpandEnvironmentVariables([string]$c.BackupRoot)
    if (-not [IO.Path]::IsPathRooted($root)) { $root = Join-Path $PSScriptRoot $root }
    $c.BackupRoot = [IO.Path]::GetFullPath($root).TrimEnd('\')
    if ($c.BackupRoot -notmatch '^[A-Za-z]:\\.+') { throw 'BackupRoot must be a dedicated local Windows folder, not a drive root or network share.' }
    if ([string]$c.DailyTime -notmatch '^([01][0-9]|2[0-3]):[0-5][0-9]$') { throw 'DailyTime must be HH:mm.' }
    if ([int]$c.RetentionDays -lt 1 -or [int]$c.RetentionDays -gt 3650) { throw 'Invalid RetentionDays.' }
    if ([int]$c.DefaultPort -lt 1 -or [int]$c.DefaultPort -gt 65535) { throw 'Invalid DefaultPort.' }
    if ([int]$c.DumpTimeoutMinutes -lt 1 -or [int]$c.DumpTimeoutMinutes -gt 720) { throw 'Invalid DumpTimeoutMinutes.' }
    return $c
}

function Assert-NoReparse([string]$Path) {
    $p = [IO.Path]::GetFullPath($Path)
    while ($p) {
        if (Test-Path -LiteralPath $p) {
            $item = Get-Item -LiteralPath $p -Force
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Backup path contains a junction or symbolic link.' }
        }
        $next = [IO.Path]::GetDirectoryName($p)
        if ($next -eq $p) { break }
        $p = $next
    }
}
function Protect-Directory([string]$Path) {
    Assert-NoReparse $Path
    [void][IO.Directory]::CreateDirectory($Path)
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User
    $acl = New-Object Security.AccessControl.DirectorySecurity
    $acl.SetOwner($sid)
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($id in @($sid, [Security.Principal.SecurityIdentifier]::new('S-1-5-18'))) {
        $rule = [Security.AccessControl.FileSystemAccessRule]::new($id, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')
        $acl.AddAccessRule($rule)
    }
    Set-Acl -LiteralPath $Path -AclObject $acl
}
function Initialize-Root([string]$Path) {
    Assert-NoReparse $Path
    $marker = Join-Path $Path '.herdbackup-root'
    if ((Test-Path -LiteralPath $Path) -and -not (Test-Path -LiteralPath $marker)) {
        if (@(Get-ChildItem -LiteralPath $Path -Force).Count -gt 0) { throw 'BackupRoot is nonempty and is not a HerdBackup folder. Choose a new dedicated folder.' }
    }
    Protect-Directory $Path
    if (-not (Test-Path -LiteralPath $marker)) { [IO.File]::WriteAllText($marker, 'HerdBackup v1') }
}
function Is-Within([string]$Path,[string]$Parent) {
    $p = [IO.Path]::GetFullPath($Path).TrimEnd('\')
    $q = [IO.Path]::GetFullPath($Parent).TrimEnd('\')
    return (($p -ieq $q) -or $p.StartsWith($q+'\',[StringComparison]::OrdinalIgnoreCase))
}
function Get-Sites($Settings) {
    $cmd = [string]$Settings.HerdCommand
    if (-not $cmd) {
        $found = Get-Command herd -CommandType Application,ExternalScript -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($found) { $cmd = $found.Source }
        else {
            foreach ($candidate in @("$env:USERPROFILE\.config\herd\bin\herd.bat", "$env:USERPROFILE\.config\herd\bin\herd.exe", "$env:USERPROFILE\.config\herd\bin\herd.cmd")) {
                if (Test-Path -LiteralPath $candidate -PathType Leaf) { $cmd = $candidate; break }
            }
        }
    }
    if (-not $cmd) { throw 'Herd CLI not found. Open a fresh terminal or set HerdCommand in config.json.' }
    # Capture stdout only; never execute or interpret JSON as code.
    $global:LASTEXITCODE = 0
    $raw = @(& $cmd sites --json 2>$null) -join "`n"
    if ($LASTEXITCODE -ne 0) { throw 'herd sites --json failed.' }
    $parsed = ConvertFrom-Json -InputObject $raw
    $sites = @($parsed | Where-Object { $null -ne $_ })
    foreach ($s in $sites) {
        if (-not $s.site -or -not $s.path -or -not [IO.Path]::IsPathRooted([string]$s.path)) { throw 'Unexpected Herd site JSON.' }
    }
    return $sites
}

# Restrictive PHP lexer. Comments and strings are indivisible tokens.
# Never run/include PHP; only literal top-level-looking define() calls are supported.
function Decode-PHPString([string]$Token) {
    if ($Token.Length -lt 2) { throw 'Invalid PHP string.' }
    $quote = $Token[0]
    $body = $Token.Substring(1,$Token.Length-2)
    if ($quote -eq [char]39) {
        return [regex]::Replace($body, '\\([\\''])', { param($m) $m.Groups[1].Value })
    }
    # Double quotes: support escaped slash, quote and dollar; reject interpolation and other escapes.
    $sb = New-Object Text.StringBuilder
    for ($i=0; $i -lt $body.Length; $i++) {
        $ch = $body[$i]
        if ($ch -eq '$') { throw 'Dynamic double-quoted PHP string is unsupported.' }
        if ($ch -eq '\') {
            $i++
            if ($i -ge $body.Length -or [string]$body[$i] -notin @('\','"','$')) { throw 'Unsupported PHP string escape; use literal single quotes.' }
            $ch = $body[$i]
        }
        [void]$sb.Append($ch)
    }
    return $sb.ToString()
}
function Read-WpConfig([string]$Path) {
    $src = [IO.File]::ReadAllText($Path)
    if ($src.Length -gt 2097152) { throw 'wp-config.php too large.' }
    # Regex lexes PHP comments, quoted strings and identifiers before punctuation.
    $pattern = @'
(?s)/\*.*?\*/|//[^\r\n]*|\#[^\r\n]*|'(?:\\.|[^'\\])*'|"(?:\\.|[^"\\])*"|[A-Za-z_][A-Za-z0-9_]*|<<<|\S
'@
    $tokens = @([regex]::Matches($src,$pattern) | ForEach-Object {$_.Value} | Where-Object { $_ -notmatch '^(?:/\*|//|#)' })
    if ($tokens -contains '<<<' -or $tokens -contains '`') { throw 'Heredoc or backtick PHP configuration is unsupported.' }
    $values = @{}
    for ($i=0; $i -lt $tokens.Count-2; $i++) {
        if ($tokens[$i] -ine 'define' -or $tokens[$i+1] -ne '(') { continue }
        $key = $tokens[$i+2]
        if (-not ($key -cmatch '^[''"](DB_NAME|DB_USER|DB_PASSWORD|DB_HOST)[''"]$')) { continue }
        $name = $Matches[1]
        if ($values.ContainsKey($name)) { throw "Duplicate $name definition." }
        if ($i+6 -ge $tokens.Count -or $tokens[$i+3] -ne ',' -or $tokens[$i+4] -notmatch '^([''"]).*\1$' -or $tokens[$i+5] -ne ')' -or $tokens[$i+6] -ne ';') {
            throw "Nonliteral $name definition. Dynamic PHP is deliberately not executed."
        }
        try { $values[$name] = [string](Decode-PHPString $tokens[$i+4]) } catch { throw "Unsupported literal for $name." }
    }
    foreach ($key in @('DB_NAME','DB_USER','DB_PASSWORD','DB_HOST')) {
        if (-not $values.ContainsKey($key)) { throw "Missing literal $key in wp-config.php." }
        if ($values[$key] -match '[\x00-\x1F\x7F]') { throw "Unsupported control character in $key." }
    }
    if (-not $values.DB_NAME -or $values.DB_NAME.StartsWith('-') -or $values.DB_NAME -in @('mysql','information_schema','performance_schema','sys')) { throw 'Invalid or system database name.' }
    if (-not $values.DB_USER) { throw 'Empty database username.' }
    return $values
}
function Get-Endpoint([string]$DbHost,[int]$DefaultPort) {
    if ($DbHost -notmatch '^(localhost|127\.0\.0\.1|\[::1\]|::1)(?::([0-9]{1,5}))?$') { throw 'Only local TCP MySQL hosts are supported (localhost, 127.0.0.1, ::1; optional port).' }
    $hostName = $Matches[1]
    $port = $DefaultPort
    if ($Matches[2]) { $port = [int]$Matches[2] }
    if ($port -lt 1 -or $port -gt 65535) { throw 'Invalid database port.' }
    if ($hostName -eq 'localhost') { $hostName = '127.0.0.1' }
    return @{ Host = $hostName.Trim([char[]]'[]'); Port = $port }
}
function Find-Dump($Settings,[int]$Port) {
    if ($Settings.MySqlDumpPath) {
        $p = [Environment]::ExpandEnvironmentVariables([string]$Settings.MySqlDumpPath)
        if (-not [IO.Path]::IsPathRooted($p)) { $p = Join-Path $PSScriptRoot $p }
        if (Test-Path -LiteralPath $p -PathType Leaf) { return [IO.Path]::GetFullPath($p) }
        throw 'Configured MySqlDumpPath was not found.'
    }
    $processes = @(Get-CimInstance Win32_Process -Filter "Name='mysqld.exe'" -ErrorAction SilentlyContinue)
    $portRegex = '(?i)--port(?:=|\s+)"?' + $Port + '"?(?:\s|$)'
    $candidates = @($processes | Where-Object { $_.ExecutablePath -and $_.CommandLine -match $portRegex } |
        ForEach-Object { Join-Path (Split-Path $_.ExecutablePath -Parent) 'mysqldump.exe' } |
        Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Sort-Object -Unique)
    if ($candidates.Count -eq 1) { return $candidates[0] }
    if ($candidates.Count -gt 1) { throw 'Multiple MySQL clients match the port; set MySqlDumpPath.' }
    $base = Join-Path $env:USERPROFILE '.config\herd\bin\services\mysql'
    if (Test-Path -LiteralPath $base) {
        $candidates = @(Get-ChildItem -LiteralPath $base -Directory | ForEach-Object { Join-Path $_.FullName 'bin\mysqldump.exe' } | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf })
        if ($candidates.Count -eq 1) { return $candidates[0] }
        if ($candidates.Count -gt 1) { throw 'Multiple Herd MySQL versions installed and no running match; start MySQL or configure MySqlDumpPath.' }
    }
    throw 'Herd mysqldump.exe not found. Start the database service or configure MySqlDumpPath.'
}

function Quote-Option([string]$Value) {
    return '"' + $Value.Replace('\','\\').Replace('"','\"') + '"'
}
# Correct Windows CRT argv quoting; no shell invocation.
function Quote-Arg([string]$Value) {
    return '"' + [regex]::Replace([regex]::Replace($Value, '(\\*)"', '$1$1\"'), '(\\+)$', '$1$1') + '"'
}
function Invoke-Dump([string]$Exe,[string]$OptionPath,[string]$SqlPath,[string]$Database,[int]$Timeout) {
    $argsList = @("--defaults-file=$OptionPath", '--no-login-paths', '--single-transaction', '--quick',
        '--skip-lock-tables', '--skip-dump-date', '--order-by-primary', '--hex-blob', '--no-tablespaces',
        '--set-gtid-purged=OFF', '--default-character-set=utf8mb4', '--routines', '--events', '--triggers',
        "--result-file=$SqlPath", '--databases', '--', $Database)
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $Exe
    $psi.Arguments = ($argsList | ForEach-Object { Quote-Arg $_ }) -join ' '
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardOutput = $true
    [void]$psi.EnvironmentVariables.Remove('MYSQL_PWD')
    $p = New-Object Diagnostics.Process
    $p.StartInfo = $psi
    try {
        [void]$p.Start()
        $errTask = $p.StandardError.ReadToEndAsync()
        $outTask = $p.StandardOutput.ReadToEndAsync()
        if (-not $p.WaitForExit($Timeout*60000)) {
            try { $p.Kill(); $p.WaitForExit() } catch {}
            throw 'mysqldump timed out.'
        }
        $errText = $errTask.GetAwaiter().GetResult()
        [void]$outTask.GetAwaiter().GetResult()
        if ($p.ExitCode -ne 0) {
            $code = $p.ExitCode
            $hint = ''
            if ($errText -match '(?i)(?:error|got error)[: ]+(\d{3,5})') { $hint = " (MySQL error $($Matches[1]))" }
            throw "mysqldump exit $code$hint. Check Herd service, credentials and dump permissions."
        }
        if (-not (Test-Path -LiteralPath $SqlPath -PathType Leaf) -or (Get-Item -LiteralPath $SqlPath).Length -eq 0) { throw 'mysqldump produced no SQL.' }
    } finally { $p.Dispose() }
}

function Get-ZipSqlHash([string]$Path) {
    $zip = [IO.Compression.ZipFile]::OpenRead($Path)
    try {
        if ($zip.Entries.Count -ne 1 -or $zip.Entries[0].FullName -cne 'database.sql' -or $zip.Entries[0].Length -le 0) { throw 'Unexpected ZIP contents.' }
        $stream = $zip.Entries[0].Open()
        $sha = [Security.Cryptography.SHA256]::Create()
        try { return [BitConverter]::ToString($sha.ComputeHash($stream)).Replace('-','').ToLowerInvariant() }
        finally { $sha.Dispose(); $stream.Dispose() }
    } finally { $zip.Dispose() }
}
function New-VerifiedZip([string]$Sql,[string]$Destination,[string]$Hash) {
    $partial = "$Destination.partial"
    try {
        $zip = [IO.Compression.ZipFile]::Open($partial,[IO.Compression.ZipArchiveMode]::Create)
        try { [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip,$Sql,'database.sql',[IO.Compression.CompressionLevel]::Optimal) }
        finally { $zip.Dispose() }
        if ((Get-ZipSqlHash $partial) -cne $Hash) { throw 'ZIP verification failed.' }
        [IO.File]::Move($partial,$Destination)
    } finally { if (Test-Path -LiteralPath $partial) { Remove-Item -LiteralPath $partial -Force } }
}
function Get-Archives([string]$Folder) {
    return @(Get-ChildItem -LiteralPath $Folder -File -Filter '*.zip' | Where-Object {
        $_.Name -cmatch '^\d{8}T\d{9}Z-[0-9a-f]{64}\.zip$' -and $_.Length -gt 64 -and -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint)
    } | Sort-Object Name -Descending)
}
function Invoke-Retention([string]$Folder,[int]$Days,[string]$Keep) {
    $cutoff = [DateTime]::UtcNow.AddDays(-$Days)
    foreach ($file in @(Get-Archives $Folder)) {
        if ($file.FullName -eq $Keep) { continue }
        $date = [datetime]::ParseExact($file.Name.Substring(0,19),'yyyyMMddTHHmmssfffZ',[Globalization.CultureInfo]::InvariantCulture,[Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal)
        if ($date -lt $cutoff) { Remove-Item -LiteralPath $file.FullName -Force }
    }
}
function Get-SiteFolderName([string]$Name) {
    # Herd site names are normally DNS labels. Reject surprises rather than mapping aliases.
    if ($Name -notmatch '^[a-zA-Z0-9][a-zA-Z0-9._-]{0,119}$' -or $Name.EndsWith('.')) { throw 'Unsupported Herd site name.' }
    return 'site-' + $Name.ToLowerInvariant()
}
function Get-TaskName {
    return 'HerdBackup-' + [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
}


# Per-site archives are sensitive. Use a fixed directory, no web root configuration edits.
function Get-SiteBackupPath([string]$SitePath) {
    if (-not [IO.Path]::IsPathRooted($SitePath) -or -not (Test-Path -LiteralPath $SitePath -PathType Container)) {
        throw 'Herd site path is not an existing absolute directory.'
    }
    return (Join-Path ([IO.Path]::GetFullPath($SitePath)) '.backups')
}
function Initialize-SiteBackup([string]$Folder) {
    Assert-NoReparse $Folder
    $marker = Join-Path $Folder '.herdbackup-site'
    if ((Test-Path -LiteralPath $Folder) -and -not (Test-Path -LiteralPath $marker -PathType Leaf)) {
        if (@(Get-ChildItem -LiteralPath $Folder -Force).Count -gt 0) { throw 'Existing .backups folder is not owned by HerdBackup; refusing to modify it.' }
    }
    Protect-Directory $Folder
    if (-not (Test-Path -LiteralPath $marker)) { [IO.File]::WriteAllText($marker,'HerdBackup site archive v2') }
    $ignore = Join-Path $Folder '.gitignore'
    Assert-NoReparse $ignore
    if (-not (Test-Path -LiteralPath $ignore)) {
        [IO.File]::WriteAllText($ignore,"*"+[Environment]::NewLine+"!.gitignore"+[Environment]::NewLine)
    } elseif (((Get-Content -LiteralPath $ignore -Raw) -replace '\r\n',"`n").Trim() -cne ("*`n!.gitignore")) {
        throw 'Existing .backups/.gitignore does not exclude all archive files; verify it before continuing.'
    }
}
function Get-WebProbeResult([Uri]$Uri) {
    # No proxies, no automatic redirects, no TLS bypass and no authentication.
    $request = [Net.WebRequest]::Create($Uri)
    $request.Proxy = $null
    $request.UseDefaultCredentials = $false
    $request.AllowAutoRedirect = $false
    $request.Method = 'GET'
    $request.Timeout = 5000
    $request.ReadWriteTimeout = 5000
    $request.AutomaticDecompression = [Net.DecompressionMethods]::None
    $request.CachePolicy = [Net.Cache.RequestCachePolicy]::new([Net.Cache.RequestCacheLevel]::NoCacheNoStore)
    $response = $null
    try {
        try { $response = $request.GetResponse() }
        catch [Net.WebException] { if ($_.Exception.Response) { $response = $_.Exception.Response } else { throw 'Local web probe could not connect or validate TLS.' } }
        return [pscustomobject]@{ Code = [int]$response.StatusCode; Location = [string]$response.Headers['Location'] }
    } finally { if ($response) { $response.Close() } }
}
function Assert-LocalBackupDenied($Site,[string]$Folder) {
    # Only probe the exact Herd URL; never use an external host or follow remote redirects.
    $url = $null
    if (-not [Uri]::TryCreate([string]$Site.url,[UriKind]::Absolute,[ref]$url) -or
        $url.Scheme -notin @('http','https') -or $url.UserInfo -or
        $url.AbsolutePath -ne '/' -or $url.Query -or $url.Fragment -or -not $url.IsDefaultPort) { throw 'Unexpected Herd site URL; cannot establish web protection.' }
    $addresses = @([Net.Dns]::GetHostAddresses($url.DnsSafeHost))
    if ($addresses.Count -eq 0 -or @($addresses | Where-Object { -not [Net.IPAddress]::IsLoopback($_) }).Count -gt 0) { throw 'Herd site URL does not resolve exclusively to loopback; refusing web-root backup.' }
    # Real, harmless test files use the same filename pattern and extensions as actual archives.
    $fakeHash = ([Guid]::NewGuid().ToString('N') + [Guid]::NewGuid().ToString('N'))
    $stamp = [DateTime]::UtcNow.ToString("yyyyMMdd'T'HHmmssfff'Z'",[Globalization.CultureInfo]::InvariantCulture)
    $probeName = "$stamp-$fakeHash.zip"
    $probe = Join-Path $Folder $probeName
    $partial = "$probe.partial"
    try {
        [IO.File]::WriteAllText($probe,'HerdBackup web access probe; no database data.')
        [IO.File]::WriteAllText($partial,'HerdBackup web access probe; no database data.')
        foreach ($relative in @('/.backups/',('/.backups/'+$probeName),('/.backups/'+$probeName+'.partial'))) {
            $http = [Uri]("http://"+$url.Authority+$relative)
            $https = [Uri]("https://"+$url.Authority+$relative)
            $checkTls = ($url.Scheme -eq 'https' -or $Site.secured -eq $true)
            $result = Get-WebProbeResult $http
            if ($result.Code -in @(301,302,303,307,308)) {
                $target = $null
                if (-not [Uri]::TryCreate($http,$result.Location,[ref]$target) -or $target.AbsoluteUri -cne $https.AbsoluteUri) {
                    throw 'Unexpected HTTP redirect; refusing to write plaintext backup in the site directory.'
                }
                $checkTls = $true
            } elseif ($result.Code -notin @(403,404)) {
                throw "HTTP backup probe returned $($result.Code), not 403/404; refusing to write plaintext backup in the site directory."
            }
            if ($checkTls) {
                $result = Get-WebProbeResult $https
                if ($result.Code -notin @(403,404)) { throw "HTTPS backup probe returned $($result.Code), not 403/404; refusing to write plaintext backup in the site directory." }
            }
        }
    } finally {
        foreach ($path in @($probe,$partial)) {
            if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force }
        }
    }
}
function Copy-LegacyArchive([string]$Source,[string]$Destination,[string]$Hash) {
    $partial = "$Destination.partial"
    if ((Get-ZipSqlHash $Source) -cne $Hash) { throw 'Legacy ZIP hash does not match its filename.' }
    if (Test-Path -LiteralPath $Destination) {
        Assert-NoReparse $Destination
        if ((Get-ZipSqlHash $Destination) -cne $Hash) { throw 'An existing destination ZIP has a different hash.' }
        return $false
    }
    try {
        [IO.File]::Copy($Source,$partial,$false)
        if ((Get-ZipSqlHash $partial) -cne $Hash) { throw 'Copied ZIP did not pass verification.' }
        [IO.File]::Move($partial,$Destination)
        return $true
    } finally {
        if (Test-Path -LiteralPath $partial) { Remove-Item -LiteralPath $partial -Force }
    }
}
