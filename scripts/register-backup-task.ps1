<#
.SYNOPSIS
  Register (or update) a Windows scheduled task that runs scripts\backup.ps1 every day.

.EXAMPLE
  pwsh -File scripts\register-backup-task.ps1              # daily at 21:00
  pwsh -File scripts\register-backup-task.ps1 -At 23:30 -Keep 30
  pwsh -File scripts\register-backup-task.ps1 -Remove      # delete the task

.NOTES
  The task runs as the current user, only while that user is signed in, so no
  password is stored. If the PC is off at the scheduled time, it runs at the
  next start-up.
#>
param(
  [string]$At = '21:00',
  [int]$Keep = 14,
  [string]$CopyTo,
  [string]$TaskName = 'Tracklane nightly backup',
  [switch]$Remove
)

$ErrorActionPreference = 'Stop'

if ($Remove) {
  Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
  Write-Host "Removed scheduled task '$TaskName'."
  return
}

$pwsh   = (Get-Process -Id $PID).Path
$script = Join-Path $PSScriptRoot 'backup.ps1'
$args_  = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$script`" -Keep $Keep"
if ($CopyTo) { $args_ += " -CopyTo `"$CopyTo`"" }

$action    = New-ScheduledTaskAction -Execute $pwsh -Argument $args_ -WorkingDirectory $PSScriptRoot
$trigger   = New-ScheduledTaskTrigger -Daily -At $At
$settings  = New-ScheduledTaskSettingsSet -StartWhenAvailable -DontStopIfGoingOnBatteries -AllowStartIfOnBatteries `
               -ExecutionTimeLimit (New-TimeSpan -Hours 1)
$principal = New-ScheduledTaskPrincipal -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Limited

Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings -Principal $principal `
  -Description 'Backs up the Tracklane SQL Server database (scripts\backup.ps1).' -Force | Out-Null

Write-Host "Scheduled '$TaskName' daily at $At (keeps $Keep backups)."
Write-Host "Run it now with:  Start-ScheduledTask -TaskName '$TaskName'"
