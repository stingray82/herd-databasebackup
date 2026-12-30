# No Herd/MySQL or scheduler needed. Tests use an isolated TEMP folder.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Core.ps1')
$passed=0
function Assert-True([bool]$Condition,[string]$Label) {
    if (-not $Condition) { throw "FAIL: $Label" }
    $script:passed++
    Write-Host "PASS: $Label"
}
function Assert-Throws([scriptblock]$Code,[string]$Label) {
    $thrown=$false
    try { & $Code | Out-Null } catch { $thrown=$true }
    Assert-True $thrown $Label
}
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('HerdBackup-test-'+[Guid]::NewGuid().ToString('N'))
try {
    foreach ($scriptFile in Get-ChildItem -LiteralPath $PSScriptRoot -Filter '*.ps1') {
        $tokens=$null; $errors=$null
        [void][Management.Automation.Language.Parser]::ParseFile($scriptFile.FullName,[ref]$tokens,[ref]$errors)
        Assert-True ($errors.Count -eq 0) ("PowerShell syntax: "+$scriptFile.Name)
    }
    [void][IO.Directory]::CreateDirectory($tmp)
    $cfg=Join-Path $tmp 'wp-config.php'
    $fixture=@'
<?php
// define('DB_NAME', 'wrong');
/* define('DB_USER','wrong'); */
define( 'DB_NAME', 'client_db' );
define("DB_USER","root");
define('DB_PASSWORD', 'abc\'d\\e$#;');
define('DB_HOST','127.0.0.1:3307');
'@
    [IO.File]::WriteAllText($cfg,$fixture)
    $db=Read-WpConfig $cfg
    Assert-True ($db.DB_NAME -ceq 'client_db') 'Ignore commented-out definitions'
    Assert-True ($db.DB_USER -ceq 'root') 'Double-quoted constant'
    Assert-True ($db.DB_PASSWORD -ceq 'abc''d\e$#;') 'Literal PHP single-quote/backslash handling'
    $ep=Get-Endpoint $db.DB_HOST 3306
    Assert-True ($ep.Port -eq 3307 -and $ep.Host -eq '127.0.0.1') 'Custom port from wp-config'
    Assert-True ((Get-Endpoint 'localhost' 3306).Port -eq 3306) 'Default port'
    Assert-True ((Get-Endpoint '[::1]:3307' 3306).Host -eq '::1') 'IPv6 loopback'
    Assert-Throws {Get-Endpoint 'example.com:3307' 3306} 'Remote host rejected'
    Assert-Throws {Get-Endpoint 'localhost:99999' 3306} 'Invalid port rejected'
    [IO.File]::WriteAllText($cfg,$fixture.Replace("'client_db'","getenv('DB_NAME')"))
    Assert-Throws {Read-WpConfig $cfg} 'Dynamic config rejected without executing it'
    [IO.File]::WriteAllText($cfg,$fixture+"`ndefine('DB_NAME','other');")
    Assert-Throws {Read-WpConfig $cfg} 'Duplicate definitions rejected'
    Assert-True ((Quote-Option 'a"b\c') -ceq '"a\"b\\c"') 'MySQL option quoting'
    Assert-True ((Quote-Arg 'C:\folder with spaces\') -ceq '"C:\folder with spaces\\"') 'Windows argv trailing slash quoting'
    Assert-True ((Get-SiteFolderName 'test1') -eq 'site-test1') 'Site folder mapping'
    Assert-Throws {Get-SiteFolderName '../unsafe'} 'Path traversal rejected'
    $sql=Join-Path $tmp 'source.sql'
    [IO.File]::WriteAllText($sql,"CREATE DATABASE test;`n")
    $hash=(Get-FileHash -LiteralPath $sql -Algorithm SHA256).Hash.ToLowerInvariant()
    $oldStamp=[DateTime]::UtcNow.AddDays(-20).ToString("yyyyMMdd'T'HHmmssfff'Z'")
    $older=Join-Path $tmp "$oldStamp-$hash.zip"
    New-VerifiedZip $sql $older $hash
    Assert-True ((Get-ZipSqlHash $older) -ceq $hash) 'ZIP round-trip matches original SHA-256'
    Assert-True (-not (Test-Path -LiteralPath "$older.partial")) 'Atomic publish leaves no partial'
    Invoke-Retention $tmp 14 $older
    Assert-True (Test-Path -LiteralPath $older) 'Only old backup is preserved indefinitely'
    [IO.File]::AppendAllText($sql,"INSERT INTO test VALUES (1);`n")
    $changed=(Get-FileHash -LiteralPath $sql -Algorithm SHA256).Hash.ToLowerInvariant()
    Assert-True ($changed -ne $hash) 'Changed SQL triggers a new hash'
    $newStamp=[DateTime]::UtcNow.ToString("yyyyMMdd'T'HHmmssfff'Z'")
    $new=Join-Path $tmp "$newStamp-$changed.zip"
    New-VerifiedZip $sql $new $changed
    [IO.File]::WriteAllText((Join-Path $tmp 'unrelated.zip'),'not ours')
    Invoke-Retention $tmp 14 $new
    Assert-True (-not (Test-Path -LiteralPath $older)) 'Expired superseded archive removed'
    Assert-True (Test-Path -LiteralPath $new) 'Current archive preserved'
    Assert-True (Test-Path -LiteralPath (Join-Path $tmp 'unrelated.zip')) 'Unrelated files preserved'
    Assert-True ((Get-Archives $tmp).Count -eq 1) 'Only matching backup filenames counted'
    $bad=Join-Path $tmp 'broken.zip'
    [IO.File]::WriteAllText($bad,'not a zip')
    Assert-Throws {Get-ZipSqlHash $bad} 'Corrupt archive rejected'
    # New per-site tests run with an isolated folder and mocked HTTP responses.
    $fakeSite = Join-Path $tmp 'example-site'
    [void][IO.Directory]::CreateDirectory($fakeSite)
    $local = Get-SiteBackupPath $fakeSite
    Assert-True ($local -eq (Join-Path $fakeSite '.backups')) 'Per-site destination mapping'
    Initialize-SiteBackup $local
    Assert-True (Test-Path -LiteralPath (Join-Path $local '.herdbackup-site')) 'Site ownership marker'
    Assert-True ((Get-Content -LiteralPath (Join-Path $local '.gitignore') -Raw) -match '(?m)^\*\s*$') 'Git ignore rule'
    $mockSite = [pscustomobject]@{ url='https://localhost'; secured=$true }
    $script:ProbeMode = 'deny'
    function Get-WebProbeResult([Uri]$Uri) {
        if ($script:ProbeMode -eq 'allow') { return [pscustomobject]@{Code=200;Location=''} }
        if ($Uri.Scheme -eq 'http') { return [pscustomobject]@{Code=301;Location=('https://'+$Uri.Authority+$Uri.PathAndQuery)} }
        return [pscustomobject]@{Code=403;Location=''}
    }
    Assert-LocalBackupDenied $mockSite $local
    Assert-True (@(Get-ChildItem -LiteralPath $local -Filter '*.zip' -File).Count -eq 0) 'Denied probes cleaned after HTTPS redirect'
    $script:ProbeMode = 'allow'
    Assert-Throws { Assert-LocalBackupDenied $mockSite $local } 'Accessible folder rejected by probe'
    Assert-True (@(Get-ChildItem -LiteralPath $local -Filter '*.zip*' -File).Count -eq 0) 'Failed probes cleaned'
    $copy = Join-Path $local (Split-Path $new -Leaf)
    Assert-True (Copy-LegacyArchive $new $copy $changed) 'Legacy archive verified and copied'
    Assert-True (Test-Path -LiteralPath $new) 'Migration preserves original'
    Assert-True (-not (Copy-LegacyArchive $new $copy $changed)) 'Repeat migration does not duplicate'
    Write-Host "`n$passed checks passed. Live Herd and MySQL are not part of these tests."
    exit 0
} catch { Write-Host $_.Exception.Message; exit 1 }
finally { if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force } }
