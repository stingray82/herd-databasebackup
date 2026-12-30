param([switch]$Remove)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Core.ps1')
try {
    $name = Get-TaskName
    if ($Remove) {
        if (Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue) {
            Unregister-ScheduledTask -TaskName $name -Confirm:$false
            Write-Host 'Daily schedule removed. Backups and logs were not deleted.'
        } else { Write-Host 'No HerdBackup schedule is installed.' }
        exit 0
    }
    $c = Read-Settings
    $user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    $ps = Join-Path $PSHOME 'powershell.exe'
    $engine = Join-Path $PSScriptRoot 'Backup.ps1'
    $action = New-ScheduledTaskAction -Execute $ps -Argument ('-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy RemoteSigned -File "'+$engine+'" -Scheduled') -WorkingDirectory $PSScriptRoot
    $time = [datetime]::ParseExact($c.DailyTime,'HH:mm',[Globalization.CultureInfo]::InvariantCulture)
    $trigger = New-ScheduledTaskTrigger -Daily -At $time
    $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Hours 20) -RestartCount 2 -RestartInterval (New-TimeSpan -Minutes 15)
    Register-ScheduledTask -TaskName $name -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Description 'Daily change-aware backup of local Herd WordPress databases' -Force | Out-Null
    Write-Host "Daily backup installed at $($c.DailyTime), local time, for $user."
    Write-Host 'Runs while you are logged in; missed starts are eligible for catch-up.'
    Write-Host 'Run Backup Now first to verify your environment.'
    exit 0
} catch { Write-Host ('Schedule error: '+$_.Exception.Message); exit 1 }
