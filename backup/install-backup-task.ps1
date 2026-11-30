# Registers (or updates) the scheduled task that runs run-backup.ps1 every
# IntervalHours (default 6 h). Idempotent: re-running replaces the existing
# definition. A run that is still going when the next slot fires is left
# alone (IgnoreNew); the run-backup lock covers manual starts.
# Runs elevated (RunLevel Highest) because VSS snapshots require it; the
# Windows ssh-agent service is per user, so the elevated task still sees
# the storage box key loaded in the interactive session.
# Missed runs (machine asleep at night) start as soon as possible after
# wake-up. The 20 h limit only ends a run that is stuck; an interrupted
# upload resumes from the repository index on the next run.

param(
    [string]$TaskName = "DriveSync restic backup",
    [string]$FirstRunAt = "",   # empty = FirstRunAt from backup-config.ps1
    [int]$IntervalHours = 0,    # 0 = IntervalHours from backup-config.ps1
    [string]$ToolboxPath = ""   # empty = sibling checkout ..\ai-toolbox (windowless launcher)
)

$ErrorActionPreference = "Stop"
# RunLevel Highest needs an elevated shell; without it Register-ScheduledTask
# fails with "access denied" as a non-terminating CIM error.
$id = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
if (-not $id.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw "Run this from an elevated shell (Run as administrator)."
}
. (Join-Path $PSScriptRoot "..\config.ps1")
. (Join-Path $PSScriptRoot "backup-config.ps1")
if (-not $FirstRunAt) { $FirstRunAt = $BackupConfig.FirstRunAt }
if (-not $IntervalHours) { $IntervalHours = $BackupConfig.IntervalHours }
if (-not $ToolboxPath) { $ToolboxPath = Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) "ai-toolbox" }
$script = Join-Path $PSScriptRoot "run-backup.ps1"
$pwshExe = (Get-Command pwsh).Source

# Windowless start through wscript + run-hidden.vbs from ai-toolbox: "-WindowStyle
# Hidden" alone flashes a console window every 6 h. The toolbox launcher waits for
# pwsh and returns its exit code, so the 20 h limit and the task result still work.
$hiddenTask = Join-Path $ToolboxPath "tools\run-hidden\HiddenTask.ps1"
if (-not (Test-Path $hiddenTask)) { throw "ai-toolbox checkout missing: $hiddenTask" }
. $hiddenTask
$action = New-HiddenTaskAction -FilePath $pwshExe -ArgumentList @("-NoProfile", "-File", $script)
# One daily trigger per slot (05:00, 11:00, 17:00, 23:00), each without a UTC
# offset. The cmdlet writes the start as an instant ("...T04:00:00+01:00"), and
# the scheduler keeps the instant, not the hour: on the P15 the backup ran at
# 04:00/10:00/16:00/22:00 from the end of October 2026 on. Wall-clock daily
# triggers follow daylight saving, like the bisync (install-sync-task.ps1).
if (24 % $IntervalHours) { throw "IntervalHours must divide 24 (is $IntervalHours)" }
$first = [datetime]::Today.Add([timespan]::Parse($FirstRunAt))
$trigger = foreach ($k in 0..(24 / $IntervalHours - 1)) {
    $t = New-ScheduledTaskTrigger -Daily -At $first.AddHours($k * $IntervalHours)
    $t.StartBoundary = ([datetime]$t.StartBoundary).ToString("yyyy-MM-dd'T'HH:mm:ss")
    $t
}
$settings = New-ScheduledTaskSettingsSet -RunOnlyIfNetworkAvailable -StartWhenAvailable `
    -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Hours 20) `
    -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
$principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Highest

Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal `
    -Settings $settings -Description "restic backup of C: and D:\Meine Ablage to the Hetzner Storage Box (drive-sync)" -Force -ErrorAction Stop | Out-Null
Write-Host "Scheduled task '$TaskName' registered (daily at $(($trigger | ForEach-Object { ([datetime]$_.StartBoundary).ToString('HH:mm') }) -join ', '), local time, elevated, missed runs start when available)."
