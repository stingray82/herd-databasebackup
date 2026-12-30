[CmdletBinding()]
param([switch]$ForceBackup,[switch]$Scheduled,[switch]$MigrateLegacy)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Core.ps1')

function Log([string]$Level,[string]$Message) {
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'),$Level,($Message -replace '[\r\n]',' ')
    Write-Host $line
    if ($script:LogPath) { Add-Content -LiteralPath $script:LogPath -Value $line -Encoding UTF8 }
}
$script:LogPath = $null
$lock = $null
$exitCode = 0
try {
    $settings = Read-Settings
    $root = $settings.BackupRoot
    # Discover before creating any directories, including when Herd is down.
    $allSites = @(Get-Sites $settings)
    foreach ($s in $allSites) {
        if ((Is-Within $root ([string]$s.path)) -or (Is-Within ([string]$s.path) $root)) {
            throw 'BackupRoot overlaps a Herd site. Choose a dedicated directory outside every web root.'
        }
    }
    Initialize-Root $root
    try {
        $lockPath = Join-Path $root '.run.lock'
        Assert-NoReparse $lockPath
        $lock = [IO.File]::Open($lockPath,[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
    } catch [IO.IOException] {
        Write-Host 'Another HerdBackup run is active (or lock is unavailable). Nothing changed.'
        exit 2
    }
    $sitesRoot = Join-Path $root 'Backups'
    $logs = Join-Path $root 'Logs'
    $work = Join-Path $root '.work'
    foreach ($dir in @($sitesRoot,$logs,$work)) { Protect-Directory $dir }
    $script:LogPath = Join-Path $logs ((Get-Date -Format 'yyyy-MM') + '.log')
    Assert-NoReparse $script:LogPath
    # Remove only our abandoned temporary files, after acquiring the exclusive lock.
    Get-ChildItem -LiteralPath $work -File -Force | Where-Object {
        $_.Name -match '^[0-9a-f]{32}\.(sql|cnf)$' -and -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint)
    } | ForEach-Object { Remove-Item -LiteralPath $_.FullName -Force }
    $sites = @($allSites | Where-Object { [string]$_.driver -match '(^|\\)WordPressValetDriver$' })
    Log INFO ("Starting run; {0} WordPress site(s), {1} Herd site(s), force={2}." -f $sites.Count,$allSites.Count,$ForceBackup.IsPresent)
    $seen = @{}
    $seenPaths = @{}
    foreach ($site in $sites) {
        $folderName = Get-SiteFolderName ([string]$site.site)
        if ($seen.ContainsKey($folderName)) { throw 'Duplicate Herd site name; refusing ambiguous backup mapping.' }
        $seen[$folderName] = $true
        $normalizedPath = [IO.Path]::GetFullPath([string]$site.path).TrimEnd('\')
        if ($seenPaths.ContainsKey($normalizedPath)) { throw 'Multiple Herd site names point to the same directory; refusing ambiguous per-site archive mapping.' }
        $seenPaths[$normalizedPath] = $true
    }
    $saved=0; $unchanged=0; $failed=0; $fallback=0; $migrated=0
    foreach ($site in $sites) {
        $sqlPath = $null; $cnfPath = $null
        $name = [string]$site.site
        try {
            $folderName = Get-SiteFolderName $name
            $sitePath = [string]$site.path
            $wpConfig = Join-Path $sitePath 'wp-config.php'
            if (-not (Test-Path -LiteralPath $wpConfig -PathType Leaf)) {
                $publicConfig = Join-Path $sitePath 'public\wp-config.php'
                if (Test-Path -LiteralPath $publicConfig -PathType Leaf) { $wpConfig = $publicConfig }
                elseif (Test-Path -LiteralPath (Join-Path $sitePath 'wp-load.php') -PathType Leaf) {
                    $wpConfig = Join-Path (Split-Path $sitePath -Parent) 'wp-config.php'
                }
            }
            if (-not (Test-Path -LiteralPath $wpConfig -PathType Leaf)) { throw 'wp-config.php not found.' }
            $db = Read-WpConfig $wpConfig
            $endpoint = Get-Endpoint $db.DB_HOST ([int]$settings.DefaultPort)
            $exe = Find-Dump $settings $endpoint.Port
            $legacyFolder = Join-Path $sitesRoot $folderName
            $siteFolder = Get-SiteBackupPath $sitePath
            $isLocal = $false
            try {
                foreach ($other in $allSites) {
                    if ([string]$other.site -ieq $name) { continue }
                    if ((Is-Within $siteFolder ([string]$other.path)) -or (Is-Within ([string]$other.path) $siteFolder)) {
                        throw 'The backup directory overlaps another Herd site; web protection cannot be established.'
                    }
                }
                Initialize-SiteBackup $siteFolder
                Get-ChildItem -LiteralPath $siteFolder -File -Filter '*.zip' | Where-Object {
                    $_.Name -cmatch '^\d{8}T\d{9}Z-[0-9a-f]{64}\.zip$' -and $_.Length -le 64 -and -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint)
                } | ForEach-Object {
                    if ([IO.File]::ReadAllText($_.FullName) -ceq 'HerdBackup web access probe; no database data.') { Remove-Item -LiteralPath $_.FullName -Force }
                }
                $isLocal = $true
                Log INFO "$name : archive location $siteFolder."
            } catch {
                $fallback++
                Log WARN ("{0}: site-folder storage refused: {1} Using private central fallback. If existing site ZIPs are present, check exposure immediately." -f $name,$_.Exception.Message)
                $siteFolder = $legacyFolder
                Protect-Directory $siteFolder
            }
            Get-ChildItem -LiteralPath $siteFolder -File -Filter '*.partial' | Where-Object {
                $_.Name -cmatch '^\d{8}T\d{9}Z-[0-9a-f]{64}\.zip\.partial$' -and -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint)
            } | ForEach-Object { Remove-Item -LiteralPath $_.FullName -Force }
            if ($MigrateLegacy -and $isLocal -and (Test-Path -LiteralPath $legacyFolder -PathType Container)) {
                Assert-NoReparse $legacyFolder
                foreach ($old in @(Get-Archives $legacyFolder)) {
                    try {
                        $oldHash = [regex]::Match($old.Name,'[0-9a-f]{64}(?=\.zip$)').Value
                        if (Copy-LegacyArchive $old.FullName (Join-Path $siteFolder $old.Name) $oldHash) {
                            $migrated++
                            Log OK "$name : copied and verified legacy archive $($old.Name); original retained."
                        }
                    } catch { Log WARN "$name : legacy archive could not be copied or verified; original retained."; $exitCode=1 }
                }
            }
            $id = [Guid]::NewGuid().ToString('N')
            $sqlPath = Join-Path $work "$id.sql"
            $cnfPath = Join-Path $work "$id.cnf"
            $cnf = @('[client]', ('host='+(Quote-Option $endpoint.Host)), ('port='+$endpoint.Port),
                'protocol=TCP', ('user='+(Quote-Option $db.DB_USER)), ('password='+(Quote-Option $db.DB_PASSWORD))) -join "`n"
            [IO.File]::WriteAllText($cnfPath,$cnf+"`n",[Text.UTF8Encoding]::new($false))
            $cnf = $null; $database = $db.DB_NAME; $db = $null
            Log INFO ("{0}: checking database on local port {1}." -f $name,$endpoint.Port)
            try { Invoke-Dump $exe $cnfPath $sqlPath $database ([int]$settings.DumpTimeoutMinutes) }
            finally { Remove-Item -LiteralPath $cnfPath -Force -ErrorAction Stop; $cnfPath = $null }
            $hash = (Get-FileHash -LiteralPath $sqlPath -Algorithm SHA256).Hash.ToLowerInvariant()
            $archives = @(Get-Archives $siteFolder)
            $keep = $null
            if (-not $ForceBackup -and $archives.Count -gt 0 -and $archives[0].Name.EndsWith("-$hash.zip",[StringComparison]::Ordinal)) {
                try {
                    if ((Get-ZipSqlHash $archives[0].FullName) -ceq $hash) { $keep = $archives[0].FullName }
                } catch { Log WARN "$name : existing ZIP could not be verified; creating a fresh backup." }
            }
            if ($keep) { $unchanged++; Log OK "$name : unchanged; verified latest ZIP." }
            else {
                $stamp = [DateTime]::UtcNow.ToString("yyyyMMdd'T'HHmmssfff'Z'",[Globalization.CultureInfo]::InvariantCulture)
                $keep = Join-Path $siteFolder "$stamp-$hash.zip"
                New-VerifiedZip $sqlPath $keep $hash
                $saved++
                Log OK "$name : saved $(Split-Path $keep -Leaf)."
            }
            # Prune only after successful dump AND verified current archive; never prune a failed site.
            if ($isLocal) { Invoke-Retention $siteFolder ([int]$settings.RetentionDays) $keep }
            else { Log WARN "$name : central fallback history left untouched; review site-folder protection." }
        } catch {
            $failed++
            Log ERROR ("{0}: {1}" -f $name,$_.Exception.Message)
        } finally {
            foreach ($tmp in @($cnfPath,$sqlPath)) {
                if ($tmp -and (Test-Path -LiteralPath $tmp)) {
                    try { Remove-Item -LiteralPath $tmp -Force } catch { Log WARN "$name : temporary file cleanup failed; next run will retry."; $exitCode=1 }
                }
            }
        }
    }
    if ($sites.Count -eq 0) { Log WARN 'No WordPressValetDriver sites found; no archives were removed.'; $exitCode=1 }
    Log INFO ("Completed: {0} saved, {1} unchanged, {2} failed." -f $saved,$unchanged,$failed)
    Log INFO ("Site-folder fallback: {0}; legacy archives copied: {1}." -f $fallback,$migrated)
    if ($failed -gt 0 -or $fallback -gt 0) { $exitCode=1 }
} catch {
    Log ERROR $_.Exception.Message
    $exitCode=1
} finally {
    if ($lock) { $lock.Dispose() }
}
exit $exitCode
