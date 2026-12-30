param([switch]$Open)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Core.ps1')
try {
    $c = Read-Settings
    $root = $c.BackupRoot
    $rows = @()
    $discoveryError = $false
    try {
        $sites = @(Get-Sites $c | Where-Object { [string]$_.driver -match '(^|\\)WordPressValetDriver$' })
        foreach ($site in $sites) {
            $local = Get-SiteBackupPath ([string]$site.path)
            $central = Join-Path (Join-Path $root 'Backups') (Get-SiteFolderName ([string]$site.site))
            foreach ($entry in @(@{Path=$local;Type='Site'},@{Path=$central;Type='Legacy/fallback'})) {
                if (Test-Path -LiteralPath $entry.Path -PathType Container) {
                    Assert-NoReparse $entry.Path
                    $files = @(Get-Archives $entry.Path)
                    $rows += [pscustomobject]@{ Site=[string]$site.site; Location=$entry.Type; Archives=$files.Count; LatestWritten=if ($files.Count) {$files[0].LastWriteTime} else {'-'}; Path=$entry.Path }
                }
            }
        }
    } catch { Write-Host ('Site discovery failed: '+$_.Exception.Message); $discoveryError=$true }
    if ($Open) {
        if ($rows.Count -eq 0) { Write-Host 'No discovered backup folders. Run Backup Now first; legacy archives may still exist in the central Backups directory.'; exit 1 }
        for ($i=0; $i -lt $rows.Count; $i++) { Write-Host ("{0}. {1} ({2}) - {3}" -f ($i+1),$rows[$i].Site,$rows[$i].Location,$rows[$i].Path) }
        $selection = if ($rows.Count -eq 1) {'1'} else {Read-Host 'Type a folder number (or press Enter to cancel)'}
        if (-not $selection) { exit 0 }
        $n=0
        if (-not [int]::TryParse($selection,[ref]$n) -or $n -lt 1 -or $n -gt $rows.Count) { throw 'Invalid folder selection.' }
        Start-Process explorer.exe -ArgumentList ('"'+$rows[$n-1].Path+'"')
        exit 0
    }
    Write-Host "Central working/log root: $root"
    Write-Host "Daily time: $($c.DailyTime) | Site retention: $($c.RetentionDays) days"
    $task = Get-ScheduledTask -TaskName (Get-TaskName) -ErrorAction SilentlyContinue
    if ($task) {
        $info = Get-ScheduledTaskInfo -InputObject $task
        Write-Host "Task state: $($task.State) | Last result: $($info.LastTaskResult)"
        Write-Host "Last scheduled start: $($info.LastRunTime) | Next: $($info.NextRunTime)"
    } else { Write-Host 'Daily schedule not installed.' }
    if ($rows.Count) { $rows | Select-Object Site,Location,Archives,LatestWritten | Format-Table -AutoSize }
    $logs = Join-Path $root 'Logs'
    if (Test-Path -LiteralPath $logs) {
        $latest = Get-ChildItem -LiteralPath $logs -File -Filter '*.log' | Sort-Object Name -Descending | Select-Object -First 1
        if ($latest) { Write-Host "`nRecent activity:"; Get-Content -LiteralPath $latest.FullName -Tail 40 }
    }
    if ($discoveryError) { exit 1 }
    exit 0
} catch { Write-Host ('Status error: '+$_.Exception.Message); exit 1 }
