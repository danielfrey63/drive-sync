# One-time first upload of the large trees in $BackupConfig.IngestSources
# (backup-config.ps1). Runs without the scheduled task's 20 h limit, in
# parallel to the normal runs (restic backup only takes a shared lock), and on
# success writes the marker that turns the tree into an ordinary entry of
# Sources - the next scheduled run then snapshots it incrementally.
#
# Idempotent: a finished source is skipped; an interrupted upload keeps its
# packs, so a re-run only re-reads the tree and uploads what is missing.
# Same snapshot shape as run-backup.ps1 (path, tag "auto", exclude file), so the
# scheduled runs find this snapshot as their parent.
#
# Start detached: pwsh -NoProfile -File initial-ingest.ps1  (log: logs\ingest-*.log)

param(
    [switch]$DryRun   # scan only, upload nothing, write no marker
)

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "..\config.ps1")
. (Join-Path $PSScriptRoot "backup-config.ps1")
. (Join-Path $PSScriptRoot "power-guard.ps1")

$cfg = $BackupConfig
$logDir = Join-Path $DriveSyncConfig.StateDir "logs"
New-Item -ItemType Directory -Force $logDir | Out-Null
$log = Join-Path $logDir ("ingest-{0}.log" -f (Get-Date -Format "yyyyMMdd-HHmmss"))
function Log($msg) {
    $line = "{0} {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $msg
    Write-Host $line
    Add-Content -Path $log -Value $line
}

$todo = @($cfg.IngestSources | Where-Object { $_ -and -not (Test-Path (Get-IngestMarker $_)) })
if (-not $todo) { Log "nothing to ingest (IngestSources empty or all done)"; exit 0 }

$env:RESTIC_REPOSITORY    = $cfg.Repository
$env:RESTIC_PASSWORD_FILE = $cfg.PasswordFile
$env:RESTIC_CACHE_DIR     = $cfg.CacheDir
$common = @("-o", "sftp.command=$($cfg.SshCommand)")
$null = Start-BackupPowerGuard   # no automatic standby while uploading
$rcAll = 0
try {
foreach ($source in $todo) {
    if (-not (Test-Path $source)) { Log "SKIP [$source]: not present"; $rcAll = 1; continue }
    $args = @("backup", $source
        "--exclude-file", $cfg.ExcludeFile
        "--exclude-caches"
        "--tag", "auto"
        "--compression", "auto"
        "--read-concurrency", $cfg.ReadConcurrency
    )
    if ($DryRun) { $args += "--dry-run" }
    # transport drops are retried with the same ladder as run-backup.ps1;
    # every retry resumes from the repository index
    $waits = @($cfg.RetryWaitsSec) + @(0)
    foreach ($wait in $waits) {
        Log "ingest start [$source] dryrun=$DryRun"
        & $cfg.Restic @args @common 2>&1 | Tee-Object -FilePath $log -Append | Out-Null
        $rc = $LASTEXITCODE
        if ($rc -in 0, 3) { break }
        if ($wait -gt 0) { Log "ingest [$source] rc=$rc, retry in $wait s"; Start-Sleep -Seconds $wait }
    }
    if ($rc -in 0, 3) {
        if (-not $DryRun) {
            Set-Content (Get-IngestMarker $source) (Get-Date -Format o)
            Log "ingest done [$source] rc=$rc - now part of Sources"
        } else { Log "dry run done [$source] rc=$rc" }
    } else {
        Log "ingest FAILED [$source] rc=$rc - re-run to resume"
        $rcAll = 1
    }
}
} finally {
    Stop-BackupPowerGuard
}
exit $rcAll
