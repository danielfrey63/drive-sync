# Tests for backup/power-guard.ps1: the run holds a "system required" power
# request, listens for standby, and stops only the processes below itself.
# A real standby is not triggered here; the suspend callback calls the same
# StopDescendants that is tested directly.
#
#   pwsh -File test-power-guard.ps1

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "backup\power-guard.ps1")

$failed = 0
function Check([string]$name, [bool]$ok) {
    if ($ok) { Write-Host "ok    $name" } else { Write-Host "FAIL  $name"; $script:failed++ }
}

$own = $null; $foreign = $null
try {
    $g = Start-BackupPowerGuard
    Check "power request held" $g.Holding
    Check "suspend notification registered" $g.Listening
    Check "not suspended at start" (-not (Test-BackupSuspended))

    # a child of this process, and one whose parent (cmd) is already gone
    $own = Start-Process -FilePath "ping.exe" -ArgumentList "-n", "60", "127.0.0.1" -WindowStyle Hidden -PassThru
    $before = @(Get-Process -Name ping -ErrorAction SilentlyContinue | ForEach-Object Id)
    & cmd.exe /c "start /b ping.exe -n 60 127.0.0.1 >nul"
    $deadline = (Get-Date).AddSeconds(5)
    while (-not $foreign -and (Get-Date) -lt $deadline) {
        $foreign = Get-Process -Name ping -ErrorAction SilentlyContinue | Where-Object { $_.Id -ne $own.Id -and $_.Id -notin $before } | Select-Object -First 1
        if (-not $foreign) { Start-Sleep -Milliseconds 200 }
    }
    Check "foreign stand-in started" ($null -ne $foreign)

    $n = [BackupPowerGuard]::StopDescendants("PING.EXE")
    Start-Sleep -Milliseconds 500
    Check "one process stopped" ($n -eq 1)
    Check "own child is gone" ($null -eq (Get-Process -Id $own.Id -ErrorAction SilentlyContinue))
    Check "foreign process still runs" ($foreign -and $null -ne (Get-Process -Id $foreign.Id -ErrorAction SilentlyContinue))

    Stop-BackupPowerGuard
    Check "power request released" (-not [BackupPowerGuard]::Holding)
    Check "notification unregistered" (-not [BackupPowerGuard]::Listening)
}
finally {
    Stop-BackupPowerGuard
    foreach ($p in @($own, $foreign)) { if ($p) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue } }
}

if ($failed) { Write-Host "$failed check(s) failed"; exit 1 }
Write-Host "all checks passed"
