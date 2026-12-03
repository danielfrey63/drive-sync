# Operational wrapper for the "D:\Meine Ablage" <-> gdrive: bisync.
# Replaces Google DriveFS (decommissioned 2026-08; see HANDOVER doc).
#
# - A named mutex prevents overlapping runs and tells the watchers to hold
#   their flushes (single-instance.ps1); sync.lock only names the PID.
# - Logs go to %LOCALAPPDATA%\drive-sync\logs, one file per run, last 30 kept.
# - status.json records the last run and the last SUCCESSFUL run for the
#   status check / monitoring.
# - Flag set battle-tested during the 2026-08-04 baseline: dangling shortcuts
#   skipped, gdocs stay cloud-only, 1s modtime window (Drive ms vs NTFS 100ns),
#   tuned pacer for the own client id.
# - Deletes the watchers only journalled (beyond MaxDeletes) are carried out
#   before bisync looks (journal-replay.ps1); exit 20 = that failed and the
#   bisync was not started.
# - Local files missing from the last baseline that another machine deleted
#   meanwhile are recycled before bisync can upload them (resync-guard.ps1
#   -OnlyNew, ReviveGuardMaxRecycle).
# - Every EmptyDirCleanupDays a successful run also prunes empty folder
#   skeletons on the remote (rclone rmdirs) - bisync itself only tracks files
#   and never sees directories without any.
#
# Usage:
#   pwsh -File sync-drive.ps1              # normal bisync run
#   pwsh -File sync-drive.ps1 -Resync      # re-baseline (after filter changes!)
#   pwsh -File sync-drive.ps1 -Resync -ResyncMode newer
#                                          # re-baseline, newest version wins on
#                                          # differing files (instead of local)
#   pwsh -File sync-drive.ps1 -DryRun      # show what would happen
#   pwsh -File sync-drive.ps1 -Resync -SkipResyncGuard
#                                          # resync without the revive guard
#                                          # (see resync-guard.ps1)
#   pwsh -File sync-drive.ps1 -AllowStaleBaseline
#                                          # normal run although the last success
#                                          # is older than MaxBaselineAgeDays

param(
    [switch]$Resync,
    [ValidateSet("", "path1", "path2", "newer", "older", "larger", "smaller")]
    [string]$ResyncMode = "",
    [switch]$SkipResyncGuard,
    [switch]$DryRun,
    # run normally although the last success is older than MaxBaselineAgeDays
    [switch]$AllowStaleBaseline
)

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "config.ps1")
$localPath = $DriveSyncConfig.LocalRoot
$remote = $DriveSyncConfig.Remote
$filters = Join-Path $PSScriptRoot "filters.txt"
$stateDir = $DriveSyncConfig.StateDir
$logDir = Join-Path $stateDir "logs"
$lockFile = Join-Path $stateDir "sync.lock"
$statusFile = Join-Path $stateDir "status.json"
New-Item -ItemType Directory -Force $logDir | Out-Null
. (Join-Path $PSScriptRoot "journal-replay.ps1")
. (Join-Path $PSScriptRoot "notify.ps1")
# own exit code, outside rclone's 0..10: the delete journal could not be
# replayed and the bisync was not started (see below)
$ExitReplayFailed = 20
# another machine held its bisync lease for RemoteLeaseWaitHours (remote-lease.ps1)
$ExitForeignLease = 21

# --- local root guard -------------------------------------------------------
# Never let bisync loose on a root that is not writable: on 2026-09-21 a run
# hit the BitLocker-locked D: of a freshly booted laptop (scheduled catch-up
# fired before the first logon unlocked the drive), ground through 1.5M copy
# errors for 36 hours and corrupted the listings (critical abort, resync
# required). The drive usually unlocks at logon, so wait for it instead of
# skipping the day's run; give up after 4 hours.
$guardDeadline = (Get-Date).AddHours(4)
while ($true) {
    try {
        $probe = Join-Path $localPath ".drive-sync-probe"
        [IO.File]::WriteAllText($probe, "probe")
        Remove-Item $probe -Force -Confirm:$false
        break
    } catch {
        if ((Get-Date) -gt $guardDeadline) {
            Write-Warning "local root '$localPath' stayed unwritable for 4h (BitLocker locked? not mounted?) - refusing to run: $_"
            Send-DriveSyncAlert -Key "bisync-root" -Title "Drive-Sync: Nachtlauf übersprungen" `
                -Body "$localPath war 4 Stunden lang nicht beschreibbar (BitLocker gesperrt, Laufwerk nicht eingehängt?)." | Out-Null
            exit 2
        }
        Start-Sleep -Seconds 60
    }
}

# --- stale baseline guard ---------------------------------------------------
# A baseline that old no longer describes the cloud. bisync then reads every
# file the other machine deleted or moved since, and that this machine still
# holds slightly changed, as "changed here, deleted there" - and the change
# wins. From 2026-10-23 to 2026-10-31 the second laptop ran its nightly job
# with the lid closed, every run failing on a baseline from 23.10. 02:01; on
# 31.10. one got through far enough to push 70 conflict copies and the
# pre-restructure sem layout back into the cloud. Its alerts fired on a
# screen nobody looked at, so the run has to refuse, not just warn: a -Resync
# goes through resync-guard.ps1, which checks the cloud trash first.
$maxAgeD = if ($DriveSyncConfig.MaxBaselineAgeDays) { [double]$DriveSyncConfig.MaxBaselineAgeDays } else { 3 }
if (-not $Resync -and -not $DryRun -and -not $AllowStaleBaseline -and (Test-Path $statusFile)) {
    $last = (Get-Content $statusFile -Raw | ConvertFrom-Json).lastSuccess
    if ($last -and ((Get-Date) - [datetime]$last.end).TotalDays -gt $maxAgeD) {
        $since = ([datetime]$last.end).ToString("dd.MM. HH:mm")
        Write-Warning "last successful run $since is older than $maxAgeD day(s) - refusing a normal run; use -Resync (with the guard) or -AllowStaleBaseline"
        Send-DriveSyncAlert -Key "bisync-stale" -Title "Drive-Sync: Nachtlauf gesperrt" `
            -Body "Letzter Erfolg $since, älter als $maxAgeD Tage. Ein normaler Lauf könnte veraltete Dateien zurück in die Cloud schieben. Nötig: sync-drive.ps1 -Resync -ResyncMode newer (mit Guard)." | Out-Null
        exit 3
    }
}

# --- lock handling ----------------------------------------------------------
# The mutex is the lock; the file only tells a human which PID holds it. A
# file left behind by a killed run means nothing and is overwritten.
. (Join-Path $PSScriptRoot "single-instance.ps1")
$script:instance = Enter-SingleInstance "bisync" $lockFile
if (-not $script:instance) {
    Write-Host "Another sync run (PID $(Get-Content $lockFile -TotalCount 1 -ErrorAction SilentlyContinue)) is active - exiting."
    exit 0
}

$lease = $null
$renewal = $null
try {
    $stamp = Get-Date -Format "yyyyMMdd-HHmmss"
    $logFile = Join-Path $logDir "bisync-$stamp.log"

    # --- cross-machine lease (remote-lease.ps1) -----------------------------
    # The mutex above holds back this machine's watchers only. The lease in the
    # cloud holds back the other machine's: its upload watcher defers flushes
    # and its bisync waits here. 2026-11-26: the P15's watcher pushed edits
    # during the P16's two-hour resync, and the final listing check aborted it.
    # Taken before the guard and the journal replay, which belong to the run.
    if (-not $DryRun) {
        . (Join-Path $PSScriptRoot "remote-lease.ps1")
        $leaseLog = {
            param($m)
            $line = "$(Get-Date -Format 'yyyy/MM/dd HH:mm:ss') LEASE : $m"
            Write-Host $line
            Add-Content $logFile $line -ErrorAction SilentlyContinue
        }
        $waitH = if ($DriveSyncConfig.RemoteLeaseWaitHours) { [double]$DriveSyncConfig.RemoteLeaseWaitHours } else { 4 }
        $waitUntil = (Get-Date).AddHours($waitH)
        while (-not ($lease = Enter-RemoteLease "rclone")) {
            $other = Get-ForeignLease "rclone"
            $holder = if ($other) { "$($other.host) ($($other.kind), until $([DateTimeOffset]::FromUnixTimeSeconds([long]$other.expires).LocalDateTime.ToString('HH:mm')))" } else { "another machine" }
            if ((Get-Date) -gt $waitUntil) {
                & $leaseLog "still held by $holder after $waitH h - not starting"
                Send-DriveSyncAlert -Key "bisync-lease" -Title "Drive-Sync: Abgleich nicht gestartet" `
                    -Body "Ein Abgleich auf $holder läuft seit über $waitH Stunden. Dieser Lauf wurde übersprungen." -Details $logFile | Out-Null
                exit $ExitForeignLease
            }
            & $leaseLog "a bisync of $holder is running - waiting"
            Start-Sleep -Seconds 300
        }
        if ($lease.Written) { & $leaseLog "taken, renewed every $([math]::Max(1, [int]($DriveSyncConfig.RemoteLeaseMinutes / 3))) min" }
        else { & $leaseLog "WARN could not be written - running without cross-machine protection" }
        $renewal = Start-LeaseRenewal "rclone" $lease
        Clear-DriveSyncAlert "bisync-lease"
    }

    # --- deletes the watchers dropped at the cap ----------------------------
    # Carried out here, before bisync looks: a file born and deleted between
    # two baselines is in no listing, so bisync would read its deletion as
    # "new on the other side" and copy it back (journal-replay.ps1). If the
    # replay cannot finish, the bisync must not run either - it would bring
    # exactly those files back, and the journal entries would then count as
    # "back on disk" and lapse. A -Resync does the same through its guard.
    # Under -DryRun the replay only reports and leaves the journal alone.
    $replayFailed = $false
    if (-not $Resync -and $DriveSyncConfig.JournalDroppedDeletes) {
        $replayLog = {
            param($m)
            $line = "$(Get-Date -Format 'yyyy/MM/dd HH:mm:ss') JOURNAL: $m"
            Write-Host $line
            Add-Content $logFile $line -ErrorAction SilentlyContinue
        }
        $rules = Get-ExcludeRules $filters
        foreach ($side in "path1", "path2") {
            $replay = Invoke-JournalledDeletes -Side $side -LocalRoot $localPath -Remote $remote `
                -StateDir $stateDir -Rules $rules -DryRun:$DryRun -Log $replayLog
            if (-not $replay.Ok) { $replayFailed = $true; break }
        }
    }

    # --- revive guard ---------------------------------------------------------
    # --resync merges and never deletes: a stale local copy would re-upload
    # everything deleted elsewhere since (676 revived files, 2026-09-25). The
    # guard recycles local twins of trashed cloud files first; a failed guard
    # must not fall through to a blind resync.
    # A normal run has the same gap for files born after the last baseline:
    # bisync reads them as new and uploads them, even when another machine
    # deleted them meanwhile (2026-12-03: four decks back from the P16). The
    # guard with -OnlyNew recycles those; a failure here only costs the old
    # behaviour, so the run goes on.
    if (-not $Resync -and -not $replayFailed -and $DriveSyncConfig.ReviveGuardMaxRecycle -gt 0) {
        & pwsh -NoProfile -File (Join-Path $PSScriptRoot "resync-guard.ps1") -OnlyNew `
            -MaxRecycle $DriveSyncConfig.ReviveGuardMaxRecycle -DryRun:$DryRun -LogFile $logFile
        if ($LASTEXITCODE -ne 0) { Write-Warning "revive guard failed (exit $LASTEXITCODE) - running bisync without it; see $logFile" }
    }
    if ($Resync -and -not $SkipResyncGuard) {
        & pwsh -NoProfile -File (Join-Path $PSScriptRoot "resync-guard.ps1") -DryRun:$DryRun -LogFile $logFile
        if ($LASTEXITCODE -ne 0) {
            Write-Warning "resync guard failed (exit $LASTEXITCODE) - refusing to resync blind; see $logFile or use -SkipResyncGuard"
            Send-DriveSyncAlert -Key "resync-guard" -Force -Title "Drive-Sync: Resync abgebrochen" `
                -Body "Der Resync-Guard konnte den Drive-Papierkorb nicht prüfen. Klick öffnet das Log." -Details $logFile | Out-Null
            exit 2
        }
    }

    $rcArgs = @(
        "bisync", $localPath, $remote
        "--filters-file", $filters
        "--drive-skip-gdocs"
        "--drive-skip-dangling-shortcuts"
        # Drive refuses to serve files its heuristics flag as malware/spam
        # (403 cannotDownloadAbusiveFile) - a shellshock test script, a Delphi
        # HelloWorld.exe, two PDFs. Never noticed on the original machine (the
        # files were local), but the first resync of a second machine aborted
        # on them critically (2026-09-24). The flag only acknowledges the
        # warning; the files are our own corpus.
        "--drive-acknowledge-abuse"
        "--modify-window", "1s"
        "--fast-list"
        # keep the newer version under the ORIGINAL name on a two-sided change;
        # only the loser gets a .conflictN suffix. The default (none) renamed
        # BOTH copies, so the original path vanished from every consumer (git
        # status noise, broken references) - seen 2026-08-26 after a missed
        # nightly plus an unflushed watcher backlog diverged 8 files.
        "--conflict-resolve", "newer"
    ) + $DriveSyncConfig.Pacer + @(
        "--checkers", "16"
        "--transfers", "8"
        "--drive-chunk-size", "64M"
        "--log-level", "INFO"
        "--log-file", $logFile
        "--stats", "60s", "--stats-one-line"
    )
    # --max-lock on every run: without it a killed bisync leaves a lock file
    # that never expires and blocks all future runs until removed by hand
    $rcArgs += @("--max-lock", "2h")
    if ($Resync) {
        $rcArgs += "--resync"
        if ($ResyncMode) { $rcArgs += @("--resync-mode", $ResyncMode) }
    }
    else {
        $rcArgs += @("--resilient", "--recover")
        $rcArgs += @("--max-delete", "$($DriveSyncConfig.BisyncMaxDeletePercent)")
    }
    if ($DryRun) { $rcArgs += "--dry-run" }

    $start = Get-Date
    if ($replayFailed) { $exit = $ExitReplayFailed }
    else {
        & rclone @rcArgs
        $exit = $LASTEXITCODE
    }
    $end = Get-Date

    $status = if (Test-Path $statusFile) { Get-Content $statusFile -Raw | ConvertFrom-Json } else { [pscustomobject]@{} }
    $run = [ordered]@{
        start = $start.ToString("s"); end = $end.ToString("s")
        minutes = [math]::Round(($end - $start).TotalMinutes, 1)
        exitCode = $exit; resync = [bool]$Resync; dryRun = [bool]$DryRun; log = $logFile
    }
    $newStatus = [ordered]@{ lastRun = $run }
    if ($exit -eq 0 -and -not $DryRun) { $newStatus.lastSuccess = $run }
    elseif ($status.lastSuccess) { $newStatus.lastSuccess = $status.lastSuccess }
    # retry: a concurrent reader (status check while the run ends) makes
    # Set-Content throw and the whole run would end without a status record
    $json = ConvertTo-Json $newStatus -Depth 4
    foreach ($attempt in 1..5) {
        try { Set-Content $statusFile $json -ErrorAction Stop; break }
        catch { if ($attempt -eq 5) { Write-Warning "status.json not written: $_" } else { Start-Sleep -Milliseconds 200 } }
    }

    # --- conflict-loser sweep ----------------------------------------------
    # a .conflictN loser copy inside a git worktree is a trap, not a backup:
    # auto-staging swept 54 of them into the pmo index on 2026-09-02 and
    # blocked every merge there. Move them out of the corpus, keep them
    # findable (see sweep-conflicts.ps1). Never let the sweep fail the run.
    if (-not $DryRun) {
        try { & pwsh -NoProfile -File (Join-Path $PSScriptRoot "sweep-conflicts.ps1") -LogFile $logFile }
        catch { Write-Warning "conflict sweep failed: $_" }
        # then every conflict copy the fresh baseline still lists - including
        # those another machine made (2026-10-31: 70 from the P16)
        if ($exit -eq 0) {
            try { & pwsh -NoProfile -File (Join-Path $PSScriptRoot "sweep-conflicts.ps1") -Scan }
            catch { Write-Warning "conflict scan failed: $_" }
        }
    }

    # --- periodic empty-dir cleanup on the remote --------------------------
    # rmdirs only ever deletes empty directories; a folder holding just an
    # unexportable google doc looks empty in listings but the Drive API
    # refuses to remove it, so a non-zero exit here is expected and non-fatal.
    $cleanupDays = $DriveSyncConfig.EmptyDirCleanupDays
    if ($exit -eq 0 -and -not $DryRun -and -not $Resync -and $cleanupDays -gt 0) {
        $stampFile = Join-Path $stateDir "rmdirs-last.txt"
        $lastCleanup = [datetime]::MinValue
        if (Test-Path $stampFile) {
            try { $lastCleanup = [datetime](Get-Content $stampFile -TotalCount 1) } catch {}
        }
        if (((Get-Date) - $lastCleanup).TotalDays -ge $cleanupDays) {
            Write-Host "Empty-dir cleanup due - running rclone rmdirs (log: $logFile)"
            # one attempt: a refused folder stays refused, and each retry lists
            # the whole remote again (15 min per attempt on 2026-11-21)
            $rmArgs = @("rmdirs", $remote, "--leave-root", "--fast-list", "--retries", "1") +
                $DriveSyncConfig.Pacer +
                @("--log-level", "INFO", "--log-file", $logFile)
            foreach ($ex in $DriveSyncConfig.EmptyDirCleanupExcludes) { $rmArgs += @("--exclude", $ex) }
            & rclone @rmArgs
            if ($LASTEXITCODE -ne 0) { Write-Warning "rmdirs exit $LASTEXITCODE (expected when a folder holds only unexportable gdocs) - see $logFile" }
            # stamp regardless of the exit code: the leftovers above would
            # otherwise retrigger the full-tree listing every night
            Set-Content $stampFile (Get-Date -Format "s")
        }
    }

    # log rotation: keep the newest 30
    Get-ChildItem $logDir -Filter "bisync-*.log" | Sort-Object Name -Descending |
        Select-Object -Skip 30 | Remove-Item -Force -Confirm:$false

    # --- alerts --------------------------------------------------------------
    # 2026-10-09..20: eleven nights of "Must run --resync", nobody noticed.
    # A run that needs a resync alerts at once; any other failure (retryable
    # under --resilient, e.g. a DNS hiccup) only once the last success is
    # older than AlertStaleSyncHours. A success re-arms both - and ends every
    # other condition that had kept a run from succeeding.
    if (-not $DryRun) {
        if ($exit -eq 0) {
            Clear-DriveSyncAlert "bisync-resync"
            Clear-DriveSyncAlert "bisync-failed"
            Clear-DriveSyncAlert "bisync-root"
            Clear-DriveSyncAlert "bisync-stale"
            Clear-DriveSyncAlert "resync-guard"
        }
        else {
            $since = if ($newStatus.lastSuccess) { ([datetime]$newStatus.lastSuccess.end).ToString("dd.MM. HH:mm") } else { "nie" }
            $needsResync = Select-String -LiteralPath $logFile -Pattern 'Must run --resync' -Quiet -ErrorAction SilentlyContinue
            if ($needsResync) {
                $cause = Select-String -LiteralPath $logFile -Pattern 'Bisync critical error: (.+)$' -ErrorAction SilentlyContinue |
                    Select-Object -First 1 | ForEach-Object { $_.Matches[0].Groups[1].Value }
                if ($cause.Length -gt 160) { $cause = $cause.Substring(0, 160) + "…" }
                Send-DriveSyncAlert -Key "bisync-resync" -Title "Drive-Sync: Resync nötig" `
                    -Body "Letzter erfolgreicher Abgleich: $since. Ursache: $cause. Beheben: sync-drive.ps1 -Resync -ResyncMode newer" -Details $logFile | Out-Null
            }
            else {
                $staleH = if ($DriveSyncConfig.AlertStaleSyncHours) { [double]$DriveSyncConfig.AlertStaleSyncHours } else { 36 }
                $lastOk = if ($newStatus.lastSuccess) { [datetime]$newStatus.lastSuccess.end } else { [datetime]::MinValue }
                if (((Get-Date) - $lastOk).TotalHours -ge $staleH) {
                    $what = if ($exit -eq $ExitReplayFailed) { "Das Lösch-Journal liess sich nicht ausführen, der Abgleich wurde nicht gestartet" } else { "Exit $exit" }
                    Send-DriveSyncAlert -Key "bisync-failed" -Title "Drive-Sync: Nachtlauf scheitert" `
                        -Body "$what, letzter erfolgreicher Abgleich: $since. Klick öffnet das Log." -Details $logFile | Out-Null
                }
            }
        }

        # Two objects under one path - in Drive (duplicate uploads) or locally
        # (the same name in NFC and NFD form, which NTFS keeps apart). bisync
        # only notes them and moves on, until a rename hits one and the run
        # aborts for a resync. From 05.11. the count grew every night
        # (101, 391, 534) and nobody saw it before the abort on 06.11.
        $dupes = @(Select-String -LiteralPath $logFile -Pattern ': Duplicate object found' -ErrorAction SilentlyContinue |
            ForEach-Object { if ($_.Line -match 'NOTICE: (.+?): Duplicate object found') { $Matches[1] } } | Sort-Object -Unique)
        $dupeMax = if ($null -ne $DriveSyncConfig.AlertDuplicateObjects) { [int]$DriveSyncConfig.AlertDuplicateObjects } else { 0 }
        if ($dupes.Count -gt $dupeMax) {
            $where = ($dupes | ForEach-Object { ($_ -split '/')[0..2] -join '/' } | Group-Object | Sort-Object Count -Descending |
                Select-Object -First 3 | ForEach-Object { "$($_.Name) ($($_.Count))" }) -join ', '
            Send-DriveSyncAlert -Key "drive-duplicates" -Title "Drive-Sync: doppelte Objekte" `
                -Body "$($dupes.Count) Pfad(e) mit zwei Objekten, v.a. $where. Ein Umbenennen dort bricht den Nachtlauf ab. Klick öffnet das Log." -Details $logFile | Out-Null
        }
        elseif ($exit -eq 0) { Clear-DriveSyncAlert "drive-duplicates" }
    }

    if ($exit -eq $ExitReplayFailed) { Write-Warning "delete journal replay failed, bisync not started - see $logFile" }
    elseif ($exit -ne 0) { Write-Warning "bisync failed with exit code $exit - see $logFile" }
    else { Write-Host "bisync ok ($($run.minutes) min) - log: $logFile" }
    exit $exit
}
finally {
    if ($lease) { Stop-LeaseRenewal $renewal; Exit-RemoteLease "rclone" $lease }
    Exit-SingleInstance $script:instance $lockFile
}
