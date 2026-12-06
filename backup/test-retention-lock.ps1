# Exercises the "repository is locked, retention waits" decision in
# run-backup.ps1 without touching restic, the repository or the real state
# directory: Test-RetentionPostponable is lifted out of the script and driven
# against a scratch stamp file.
#
#   pwsh -File test-retention-lock.ps1

$ErrorActionPreference = "Stop"
$src = Get-Content (Join-Path $PSScriptRoot "run-backup.ps1") -Raw

$script:failures = 0
function Check([string]$name, [bool]$ok, [string]$detail) {
    if (-not $ok) { $script:failures++ }
    Write-Host ("{0}  {1}{2}" -f $(if ($ok) { "PASS" } else { "FAIL" }), $name, $(if ($detail) { "  ($detail)" } else { "" }))
}

$scratch = Join-Path ([IO.Path]::GetTempPath()) ("retention-test-" + [guid]::NewGuid().ToString("N").Substring(0, 8))
New-Item -ItemType Directory -Force $scratch | Out-Null
$retentionStamp = Join-Path $scratch "backup-retention.txt"
$cfg = @{ RetentionStaleHours = 72 }

# stand-ins for the script's own helpers, so a Fail is observable instead of
# ending this process
$script:logged = @()
$script:failedWith = $null
function Log([string]$m) { $script:logged += $m }
function Fail([string]$msg, [int]$code, [string]$title = "Backup FAILED") { $script:failedWith = $msg; throw "FAIL-CALLED" }

foreach ($name in 'Get-RetentionAgeHours', 'Test-RetentionPostponable') {
    $fn = [regex]::Match($src, "(?s)function $name.*?\r?\n    \}\r?\n").Value
    if (-not $fn) { Write-Host "FAIL  $name nicht in run-backup.ps1 gefunden"; exit 1 }
    Invoke-Expression $fn
}

function Invoke-Decision([string]$why = "repository locked by another machine", [switch]$OwnerVisible) {
    $script:logged = @(); $script:failedWith = $null
    try { $null = Test-RetentionPostponable "forget" $why -OwnerVisible:$OwnerVisible; return "postponed" }
    catch { if ($_.Exception.Message -eq "FAIL-CALLED") { return "failed" }; throw }
}
function Set-StampAge([double]$hours) {
    Set-Content -LiteralPath $retentionStamp -Value ((Get-Date).AddHours(-$hours).ToString("o"))
}

try {
    # no record yet: must not postpone silently for ever, so the clock starts
    Check "ohne Stempel: aufgeschoben" ((Invoke-Decision) -eq "postponed")
    Check "ohne Stempel: Uhr wird gestartet" (Test-Path $retentionStamp)
    Check "ohne Stempel: Protokoll sagt es" (($script:logged -join " ") -match "staleness clock starts now")

    Set-StampAge 2
    Check "frischer Erfolg: aufgeschoben" ((Invoke-Decision) -eq "postponed")
    Check "frischer Erfolg: Alter im Protokoll" (($script:logged -join " ") -match "last forget 2 h ago")

    # the real case of 06.12.2026: a 25 h initial ingest holds the lock
    Set-StampAge 25
    Check "25 h alt (E:-Erstlauf): weiter aufgeschoben, kein FAILED" ((Invoke-Decision) -eq "postponed")

    Set-StampAge 71.9
    Check "knapp unter der Grenze: aufgeschoben" ((Invoke-Decision) -eq "postponed")

    Set-StampAge 72
    Check "auf der Grenze: FAILED" ((Invoke-Decision) -eq "failed")
    Check "FAILED nennt restic unlock" ($script:failedWith -match "restic unlock") "$($script:failedWith)"
    Check "FAILED nennt die Dauer in Tagen" ($script:failedWith -match "for 3 days") "$($script:failedWith)"

    Set-StampAge 240
    Check "weit darueber: FAILED" ((Invoke-Decision) -eq "failed")

    # the stamp must survive a postponement untouched, otherwise waiting would
    # reset its own clock and never go stale
    Set-StampAge 50
    $before = (Get-Content $retentionStamp -Raw).Trim()
    $null = Invoke-Decision
    Check "Aufschieben verlaengert die Frist nicht" ((Get-Content $retentionStamp -Raw).Trim() -eq $before)

    # a damaged stamp is treated like no stamp, not like "infinitely old"
    Set-Content -LiteralPath $retentionStamp -Value "kaputt"
    Check "defekter Stempel: aufgeschoben, nicht FAILED" ((Invoke-Decision) -eq "postponed")
    Check "defekter Stempel wird ersetzt" ((Get-Content $retentionStamp -Raw).Trim() -ne "kaputt")

    # the reason is carried through to the log, so the cause is visible later
    Set-StampAge 1
    $null = Invoke-Decision "another restic is working in the repository (PID 87260, since 05.12. 10:45)"
    Check "Grund steht im Protokoll" (($script:logged -join " ") -match "PID 87260")

    # A visible owner means the wait is explained, so the staleness bound must
    # NOT apply: the E: ingest of 12/2026 runs far longer than three days and
    # "restic unlock" would be the wrong advice.
    Set-StampAge 240
    Check "sichtbarer Besitzer: nie FAILED, egal wie alt" ((Invoke-Decision -OwnerVisible) -eq "postponed")
    Check "sichtbarer Besitzer: Protokoll sagt warten" (($script:logged -join " ") -match "waiting for it to finish")
    Remove-Item -LiteralPath $retentionStamp -Force
    Check "sichtbarer Besitzer ohne Stempel: aufgeschoben" ((Invoke-Decision -OwnerVisible) -eq "postponed")
    Check "sichtbarer Besitzer startet keine Uhr" (-not (Test-Path $retentionStamp))
    Set-StampAge 240
    Check "unsichtbarer Besitzer bleibt streng" ((Invoke-Decision) -eq "failed")
}
finally {
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ""
if ($script:failures -eq 0) { Write-Host "ALLE TESTS BESTANDEN" } else { Write-Host "$($script:failures) TEST(S) FEHLGESCHLAGEN"; exit 1 }
