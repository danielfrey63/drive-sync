# Daily restic backup of C: (user data, no OS/program files) and
# "D:\Meine Ablage" to the Hetzner Storage Box, over SSH port 23.
#
# Why port 23 and a pinned ssh binary: port 22 is ProFTPD mod_sftp without
# any post-quantum key exchange, port 23 is OpenSSH offering
# sntrup761x25519 (verified 2026-08-30). The "storagebox" host alias in
# ~/.ssh/config enforces that KEX. The ssh in PATH is the MSYS build from
# git-with-openssh, which cannot talk to the Windows ssh-agent; the
# Microsoft build in scoop/apps/openssh can, so restic is told to use it.
#
# Pipeline: backup (VSS snapshot when elevated) -> tripwire -> forget
# (retention) -> prune (Sundays) -> check (Sundays, 2 % of the data read back).
# Idempotent: every step is safe to repeat; an interrupted upload keeps its
# packs and the next run continues from the repository index.
#
# The tripwire judges each fresh snapshot against its own chain and latches on
# an alarm: backups keep running (a snapshot too many costs nothing), but
# forget/prune/check stay disabled until "-ClearAnomaly" is run by hand, so no
# automation ages out the last clean snapshots while nobody is watching.

param(
    [switch]$NoVss,          # skip the VSS snapshot (implicit when not elevated)
    [switch]$DryRun,         # scan only, upload nothing
    [switch]$SkipMaintenance,# backup only, no forget/prune/check
    [switch]$ClearAnomaly    # release the tripwire latch and exit
)

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "..\config.ps1")
. (Join-Path $PSScriptRoot "backup-config.ps1")
. (Join-Path $PSScriptRoot "backup-metrics.ps1")
. (Join-Path $PSScriptRoot "power-guard.ps1")

$cfg = $BackupConfig
$runStart = Get-Date
$logDir = Join-Path $DriveSyncConfig.StateDir "logs"
New-Item -ItemType Directory -Force $logDir | Out-Null
$log = Join-Path $logDir ("backup-{0}.log" -f (Get-Date -Format "yyyyMMdd"))
$lock = Join-Path $DriveSyncConfig.StateDir "backup.lock"
$latchFile = Join-Path $DriveSyncConfig.StateDir "backup-anomaly.json"
$postponeStamp = Join-Path $DriveSyncConfig.StateDir "backup-postponed.txt"

# how many runs in a row were postponed; a damaged or missing file counts as 0
function Get-PostponeCount {
    if (-not (Test-Path $postponeStamp)) { return 0 }
    $raw = (Get-Content $postponeStamp -Raw -ErrorAction SilentlyContinue)
    $n = 0
    if ([int]::TryParse(("$raw").Trim(), [ref]$n)) { return $n }
    return 0
}

function Log($msg) {
    $line = "{0} {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $msg
    Write-Host $line
    Add-Content -Path $log -Value $line
}

# The scheduled run has no window; outcome and failures go to the Action Center
# as toasts (ai-toolbox/tools/notify, sibling checkout). A missing toolbox only
# silences the toasts, the backup does not depend on it.
$toastHelper = Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) "ai-toolbox\tools\notify\toast.ps1"
if (Test-Path $toastHelper) { . $toastHelper }
function Notify([string]$title, [string]$body) {
    if (-not (Get-Command Show-Toast -ErrorAction SilentlyContinue)) { return }
    try { Show-Toast -Title $title -Body $body -AppId "DriveSync.Backup" -AppName "DriveSync Backup" }
    catch { Log "notification failed: $($_.Exception.Message)" }
}
function Fail([string]$msg, [int]$code, [string]$title = "Backup FAILED") {
    Log $msg
    Notify $title "$msg`nLog: $log"
    exit $code
}

# releasing the latch is deliberately a separate, explicit invocation: it is
# the one place where a human confirms the anomaly was understood
if ($ClearAnomaly) {
    $held = Get-BackupAnomalyLatch $latchFile
    if ($held) {
        Remove-Item $latchFile -ErrorAction SilentlyContinue
        Log "anomaly latch released (was set $($held.time))"
    } else {
        Log "no anomaly latch set"
    }
    exit 0
}

# single instance: a stale lock (owner PID gone) is taken over
if (Test-Path $lock) {
    $ownerPid = Get-Content $lock -ErrorAction SilentlyContinue
    if ($ownerPid -and (Get-Process -Id $ownerPid -ErrorAction SilentlyContinue)) {
        Log "another backup is running (PID $ownerPid), exiting"
        exit 0
    }
    Log "stale lock from PID $ownerPid, taking over"
}
Set-Content -Path $lock -Value $PID
try {
    # no automatic standby during the run, and restic stopped at once when
    # the machine goes to sleep anyway (power-guard.ps1)
    $guard = Start-BackupPowerGuard
    if (-not $guard.Holding -or -not $guard.Listening) {
        Log "WARN power guard incomplete (standby blocked: $($guard.Holding), suspend watched: $($guard.Listening))"
    }
    $env:RESTIC_REPOSITORY    = $cfg.Repository
    $env:RESTIC_PASSWORD_FILE = $cfg.PasswordFile
    $env:RESTIC_CACHE_DIR     = $cfg.CacheDir
    New-Item -ItemType Directory -Force $cfg.CacheDir | Out-Null

    $common = @("-o", "sftp.command=$($cfg.SshCommand)", "--cleanup-cache")

    $elevated = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
    $useVss = -not $NoVss -and $elevated
    if (-not $NoVss -and -not $elevated) { Log "not elevated: VSS disabled, locked files will be skipped" }

    # crashes of earlier runs leave stale locks behind; plain unlock removes
    # only those, never the lock of a live process
    & $cfg.Restic unlock @common 2>&1 | Tee-Object -FilePath $log -Append | Out-Null

    # pre-backup hooks (PreBackupScripts): produce consistent artefacts inside the
    # backed-up trees, e.g. a pg_dump of a server database pulled onto C:.
    # Each runs in its own pwsh process; a failing hook is logged and toasted
    # but never blocks the backup - the previous artefact is still in place.
    if (-not $DryRun) {
        foreach ($hook in @($cfg.PreBackupScripts)) {
            if (-not $hook) { continue }
            Log "pre-backup hook: $hook"
            $hookOut = & (Get-Process -Id $PID).Path -NoProfile -File $hook 2>&1
            $hookRc = $LASTEXITCODE
            $hookOut | ForEach-Object { Log "  $_" }
            if ($hookRc -ne 0) {
                Log "pre-backup hook FAILED rc=${hookRc}: $hook (backup continues)"
                Notify "Backup pre-hook FAILED" "$(Split-Path $hook -Leaf) rc=$hookRc`nBackup continues with the previous artefact.`nLog: $log"
            }
        }
    }
    # one restic invocation PER source: each tree gets its own snapshot chain
    # and thus its own parent. Until a tree's first snapshot exists, every
    # restart re-reads the whole tree (index dedup prevents re-upload, but the
    # chunking takes hours) - completing the small tree first ends that phase
    # for it, instead of one giant snapshot that never completes.
    #
    # A shadow copy can be pulled out from under a running restic: Windows
    # deletes the OLDEST shadow copy of a volume when a new one (an MSI's
    # restore point, say) would push the volume over its shadow-storage limit,
    # and it does not care that restic is reading from that one. Every
    # directory restic has not visited yet then fails to open, its whole
    # subtree is silently dropped, and restic still SAVES the snapshot and
    # exits 3 - "some files could not be read". On 2026-11-05 that turned a
    # C:\ run into a snapshot holding 61'885 of 351'625 files, reported as
    # done. These errors name the shadow-copy device, which is what tells them
    # apart from an ordinary locked or denied file.
    function Test-VssLost([string[]]$lines, [int]$limit) {
        $hits = @($lines | Where-Object { "$_" -match '^error' -and "$_" -match 'HarddiskVolumeShadowCopy' })
        if ($hits.Count -ge $limit) { return $hits.Count }
        # the release failing with "object not found" is the same loss seen from
        # the other end, and it needs no threshold to be conclusive
        if ($lines | Where-Object { "$_" -match 'VSS_E_OBJECT_NOT_FOUND' }) { return [Math]::Max($hits.Count, 1) }
        return 0
    }
    # The truncated snapshot of an aborted attempt must not stay selectable:
    # restoring from it looks complete and silently misses most of the tree.
    function Remove-TruncatedSnapshot([string[]]$lines) {
        $ids = @($lines | ForEach-Object { if ("$_" -match '^snapshot ([0-9a-f]{8}) saved') { $Matches[1] } })
        foreach ($id in $ids) {
            & $cfg.Restic forget $id @common 2>&1 | Out-Null
            if ($LASTEXITCODE -eq 0) { Log "removed truncated snapshot $id (incomplete tree)" }
            else { Log "WARN could not remove truncated snapshot $id - do not restore from it" }
        }
    }

    $out = @(); $rc = 0
    $vssAborted = @()   # sources whose tree stayed incomplete even after a retry
    foreach ($source in $cfg.Sources) {
        $args = @("backup", $source
            "--exclude-file", $cfg.ExcludeFile
            "--exclude-caches"
            "--tag", "auto"
            "--compression", "auto"
            "--read-concurrency", $cfg.ReadConcurrency
        )
        if ($useVss) { $args += "--use-fs-snapshot" }
        if ($DryRun) { $args += "--dry-run"; $args += "--verbose" }

        Log "backup start [$source] (vss=$useVss dryrun=$DryRun) -> $($cfg.Repository)"
        $waits = @($cfg.RetryWaitsSec)
        $attempts = $waits.Count + 1
        $vssRetried = $false
        for ($attempt = 1; $attempt -le $attempts; $attempt++) {
            $srcOut = & $cfg.Restic @args @common 2>&1 | Tee-Object -FilePath $log -Append
            $rc = $LASTEXITCODE
            if (Test-BackupSuspended) { break }
            $vssLost = 0
            if ($rc -eq 3 -and $useVss -and -not $DryRun) { $vssLost = Test-VssLost @($srcOut) $cfg.VssLossErrorLimit }
            if ($vssLost -gt 0) {
                Log "backup [$source] ABORTED: the shadow copy was deleted mid-run ($vssLost error(s) on it) - the tree is incomplete"
                Remove-TruncatedSnapshot @($srcOut)
                # one retry, and it does not eat the transport ladder: a fresh
                # shadow copy is very likely to survive, because the restore
                # point that evicted ours has been written by now
                if (-not $vssRetried) {
                    $vssRetried = $true
                    Log "backup [$source] retrying once with a fresh shadow copy"
                    $attempt--
                    continue
                }
                $vssAborted += $source
                break
            }
            if ($rc -in 0, 3) { break }
            if ($attempt -eq $attempts) { break }

            # wait FOR THE BOX, not for the clock: a short nap costs one poll
            # interval, a long one uses the whole budget and then gives up
            $budget = $waits[$attempt - 1]
            Log "backup [$source] attempt $attempt/$attempts failed rc=$rc, waiting up to $budget s for the box"
            $state = Wait-BackupTransport -Config $cfg -TimeoutSec $budget -PollSec $cfg.RetryPollSec
            Log "backup [$source] transport is $state"
            # no amount of waiting puts a key back into the agent
            if ($state -eq "broken") { break }
            & $cfg.Restic unlock @common 2>&1 | Out-Null
        }
        $out += $srcOut
        if (Test-BackupSuspended) { break }
        if ($rc -notin 0, 3) { break }   # skip remaining sources, keep rc for the exit path
    }

    # The machine went to standby mid-run and restic was stopped for it. Not
    # a failure: nothing was saved, the next run starts from the last complete
    # snapshot. It counts towards the postponement streak, so a machine that
    # is always closed during its slot still raises the alarm in the end.
    if (Test-BackupSuspended) {
        $missed = (Get-PostponeCount) + 1
        Set-Content -Path $postponeStamp -Value $missed
        Log "backup POSTPONED: standby during [$source], restic stopped ($([BackupPowerGuard]::Stopped) process(es)) - $missed in a row, next run continues"
        if ($missed -ge $cfg.PostponeEscalateAfter) {
            Fail "backup FAILED: $missed runs in a row without a backup (last one stopped for standby)" 1
        }
        exit 0
    }
    $out | Select-Object -Last 8 | Out-Host

    # per-file errors flood the log (34k iCloud placeholders on the first
    # dry-run); summarise them by cause so the tail of the log is readable
    $errors = @($out | Where-Object { "$_" -match '^(error|scan):' } | ForEach-Object {
        switch -Regex ("$_") {
            'Clouddateianbieter|cloud file provider' { 'cloud placeholder (dehydrated file)' }
            'Zugriff verweigert|Access is denied'     { 'access denied (run elevated)' }
            'anderen Prozess|being used by another'   { 'locked file (VSS missing or skipped)' }
            'Virus|nicht erfolgreich abgeschlossen'   { 'blocked by Defender' }
            default                                   { 'other' }
        }
    })
    if ($errors.Count -gt 0) {
        Log "backup error summary ($($errors.Count) files):"
        $errors | Group-Object | Sort-Object Count -Descending | ForEach-Object { Log ("  {0,6}  {1}" -f $_.Count, $_.Name) }
    }
    # A tree we could not read whole is not a backup of that tree. Say so
    # instead of toasting "done": the tripwire would flag it afterwards, but as
    # a shrink alarm, which reads like ransomware rather than a lost snapshot.
    if ($vssAborted.Count -gt 0) {
        Fail ("backup FAILED: shadow copy lost twice for " + ($vssAborted -join ", ") +
            " - no usable snapshot for that source this run, the next run retries") 3
    }
    # 3 = some source files could not be read; the snapshot is still complete for the rest
    if ($rc -eq 3) { Log "backup finished with unreadable files (rc=3)" }
    elseif ($rc -ne 0) {
        # A dead transport is not a broken backup. Ask the box directly rather
        # than pattern-matching restic's error text, and only a missing NETWORK
        # counts as a postponement - "broken" (key gone, host key changed,
        # SSH-Support off) is a real failure and must say so. Maintenance is
        # skipped either way: an incomplete run never prunes.
        $state = Get-BackupTransportState -Config $cfg
        if ($state -eq "unreachable") {
            $missed = (Get-PostponeCount) + 1
            Set-Content -Path $postponeStamp -Value $missed
            $hours = $missed * $cfg.IntervalHours
            if ($missed -ge $cfg.PostponeEscalateAfter) {
                Fail "backup FAILED: box unreachable for $missed runs in a row (~$hours h without a backup)" $rc
            }
            Log "backup POSTPONED rc=${rc}: box unreachable ($missed in a row), next run continues where this one stopped"
            Notify "Backup postponed" "Storage box not reachable (rc=$rc, $missed in a row).`nThe next run continues automatically.`nLog: $log"
            exit 0
        }
        Fail "backup FAILED rc=$rc (transport $state)" $rc
    }
    else { Log "backup done" }
    # a completed run clears the postponement streak
    Remove-Item $postponeStamp -ErrorAction SilentlyContinue

    # post-backup hooks (PostBackupScripts): only reached after a completed
    # backup, e.g. to confirm that a pulled server dump is now in a snapshot.
    # Failures are logged, never fatal.
    if (-not $DryRun) {
        foreach ($hook in @($cfg.PostBackupScripts)) {
            if (-not $hook) { continue }
            # "script.ps1 -A -B": the path, then one argument per switch
            $hookArgs = @($hook -split '\s+(?=-)')
            Log "post-backup hook: $hook"
            $hookCmd = @("-NoProfile", "-File", $hookArgs[0])
            if ($hookArgs.Count -gt 1) { $hookCmd += $hookArgs[1..($hookArgs.Count - 1)] }
            $hookOut = & (Get-Process -Id $PID).Path @hookCmd 2>&1
            $hookRc = $LASTEXITCODE
            $hookOut | ForEach-Object { Log "  $_" }
            if ($hookRc -ne 0) { Log "post-backup hook FAILED rc=${hookRc}: $hook" }
        }
    }
    # restic's own summary lines (one "Added"/"processed" pair per source) make the toast body
    $summary = @($out | Where-Object { "$_" -match '^(Added to the repository|processed \d)' } | ForEach-Object { "$_".Trim() })
    if ($errors.Count -gt 0) { $summary += "$($errors.Count) unreadable file(s), see log" }

    # tripwire: every snapshot this run created is judged against its own chain.
    # A failure here must never fail the backup - the data is already on the
    # box; only the verdict would be missing.
    $latch = Get-BackupAnomalyLatch $latchFile
    $notes = @()
    if (-not $DryRun) {
        $reasons = @()
        try {
            $all = Get-BackupSnapshotStats -Config $cfg
            foreach ($source in $cfg.Sources) {
                # only this machine's snapshots: another machine may back up
                # the same path into the repository during this run
                $fresh = @($all | Where-Object { $_.Path -eq $source -and $_.Host -ieq $env:COMPUTERNAME -and $_.Time -ge $runStart } | Sort-Object Time)
                foreach ($snap in $fresh) {
                    $history = @($all | Where-Object { $_.Time -lt $snap.Time })
                    $verdict = Test-BackupAnomaly -Config $cfg -Stat $snap -History $history
                    $shrinkText = "n/a"
                    if ($null -ne $snap.ShrinkRate) { $shrinkText = "{0:P3}" -f $snap.ShrinkRate }
                    Log ("tripwire [{0}] {1}: changed {2:P3}, new {3:P3}, shrink {4}, ratio {5:N2} ({6:N0} files)" -f
                        $source, $verdict.Level, $snap.ChangedRate, $snap.NewRate, $shrinkText, $snap.Ratio, $snap.Total)
                    $reasons += $verdict.Reasons
                    $notes   += $verdict.Notes
                }
            }
        } catch { Log "tripwire skipped: $($_.Exception.Message)" }

        foreach ($n in $notes) { Log "tripwire note: $n" }
        if ($reasons.Count -gt 0) {
            foreach ($r in $reasons) { Log "TRIPWIRE ALARM: $r" }
            Set-BackupAnomalyLatch -Path $latchFile -Reasons $reasons
            $latch = Get-BackupAnomalyLatch $latchFile
        }
    }

    if (-not $DryRun) {
        $title = "Backup done"
        if ($rc -eq 3) { $title = "Backup done (unreadable files skipped)" }
        $summary += $notes
        if ($latch) {
            $title = "!! BACKUP ANOMALY - maintenance halted"
            $summary = @($latch.reasons) + @(
                "Latched $($latch.time)."
                "forget/prune/check stay off until reviewed."
                "Release: & '$PSCommandPath' -ClearAnomaly"
                "Log: $log"
            )
        }
        Notify $title ($summary -join "`n")
    }

    if ($DryRun -or $SkipMaintenance) { exit 0 }
    if ($latch) {
        Log "maintenance skipped: anomaly latch set $($latch.time) - release with: & '$PSCommandPath' -ClearAnomaly"
        exit 0
    }

    # group-by host,paths: the C: chain and the D: chain age independently -
    # grouped by host alone, C and D snapshots of the same day would compete
    # for the single keep-daily slot
    # forget takes an exclusive lock; with two machines in one repository the
    # other one's backup may hold a lock, so wait instead of failing at once
    # (30.11.2026: "repository is already locked by ... DESKTOP-ORT64TC", rc 11)
    #
    # Waiting is not always enough. A long source - E: was a 1.25 TB initial
    # ingest from 05.12.2026, running over 25 h - holds its lock the whole time,
    # so every slot burned the full 30 min and then reported "Backup FAILED"
    # although all snapshots had been written. Retention that waits a day is
    # not a failed backup. It becomes one when nobody is holding the lock any
    # more and we just keep postponing, hence the staleness bound below.
    $retentionStamp = Join-Path $DriveSyncConfig.StateDir "backup-retention.txt"
    function Get-RetentionAgeHours {
        if (-not (Test-Path $retentionStamp)) { return $null }
        $raw = (Get-Content $retentionStamp -Raw -ErrorAction SilentlyContinue).Trim()
        $t = [datetime]::MinValue
        if (-not [datetime]::TryParse($raw, [ref]$t)) { return $null }
        return ((Get-Date) - $t).TotalHours
    }
    # A foreign restic on THIS machine is visible, so skip the 30 min wait we
    # already know will time out. The other machine's restic is not visible -
    # that case still rides on --retry-lock.
    function Get-ForeignRestic {
        try { @(Get-Process -Name restic -ErrorAction SilentlyContinue | Where-Object { $_.Id -ne $PID }) }
        catch { @() }
    }
    # Reports whether retention may be postponed; says FAILED itself if the
    # repository has been out of reach for too long.
    # $OwnerVisible decides whether the staleness bound applies at all. The
    # bound exists for a lock NOBODY holds any more - a crashed run leaves one
    # behind, and without a bound retention would be silently off for ever.
    # When we can see the process holding the repository, there is no such
    # doubt: waiting is correct and "restic unlock" would be exactly the wrong
    # advice. E: ingested 1.25 TB over days in December 2026, which is long
    # past any sensible bound and still perfectly healthy.
    function Test-RetentionPostponable([string]$step, [string]$why, [switch]$OwnerVisible) {
        $age = Get-RetentionAgeHours
        if ($OwnerVisible) {
            $for = if ($null -eq $age) { "none on record" } else { "last $([math]::Round($age, 1)) h ago" }
            Log "$step postponed: $why ($for), waiting for it to finish"
            return $true
        }
        if ($null -eq $age) {
            # Nothing to measure against - a fresh repository, or the stamp was
            # lost. Start the clock here rather than postponing forever; the
            # stamp means "last forget, or when we first had to wait".
            Set-Content -Path $retentionStamp -Value ((Get-Date).ToString("o"))
            Log "$step postponed: $why (no forget on record, staleness clock starts now)"
            return $true
        }
        if ($age -ge $cfg.RetentionStaleHours) {
            Fail "$step FAILED: no retention for $([math]::Round($age / 24, 1)) days ($why) - if nothing is running, the lock is stale: restic unlock" 11
        }
        Log "$step postponed: $why (last forget $([math]::Round($age, 1)) h ago), the next run retries"
        return $true
    }

    # No second toast on either path: "Backup done" has already gone out and is
    # true. Postponed retention belongs in the log and in backup-status.ps1,
    # and turns into a toast only when it goes stale.
    $busy = @(Get-ForeignRestic)
    if ($busy.Count -gt 0) {
        $null = Test-RetentionPostponable "forget" "another restic is working in the repository (PID $($busy[0].Id), since $($busy[0].StartTime.ToString('dd.MM. HH:mm')))" -OwnerVisible
        exit 0
    }
    Log "forget: keep all within $($cfg.KeepWithin), then $($cfg.KeepDaily) daily / $($cfg.KeepMonthly) monthly"
    & $cfg.Restic forget --retry-lock 30m --keep-within $cfg.KeepWithin --keep-daily $cfg.KeepDaily `
        --keep-monthly $cfg.KeepMonthly --group-by host,paths @common 2>&1 | Tee-Object -FilePath $log -Append | Out-Host
    $forgetRc = $LASTEXITCODE
    if ($forgetRc -eq 11) {
        $null = Test-RetentionPostponable "forget" "repository locked by another machine"
        exit 0
    }
    if ($forgetRc -ne 0) { Fail "forget FAILED rc=$forgetRc" $forgetRc }
    Set-Content -Path $retentionStamp -Value ((Get-Date).ToString("o"))

    # maintenance once per maintenance day, not on every slot of it: a stamp
    # file carries the date of the last run, so the other three Sunday slots
    # skip prune and check instead of repeating them
    $stamp = Join-Path $DriveSyncConfig.StateDir "backup-maintenance.txt"
    $today = (Get-Date).ToString("yyyy-MM-dd")
    $lastMaintenance = if (Test-Path $stamp) { (Get-Content $stamp -Raw).Trim() } else { "" }
    $isMaintenanceDay = ((Get-Date).DayOfWeek -eq $cfg.MaintenanceDay -and $lastMaintenance -ne $today)

    # with several machines in one repository only one may prune: the lock is
    # exclusive, and the loser would report a failure for something that is not
    # one. Empty MaintenanceHost means "this machine".
    $owner = $cfg.MaintenanceHost
    if (-not $owner) { $owner = $env:COMPUTERNAME }

    if ($isMaintenanceDay -and $owner -ne $env:COMPUTERNAME) {
        Log "maintenance day, but $owner owns prune/check - skipped on $env:COMPUTERNAME"
    }
    elseif ($isMaintenanceDay) {
        # The stamp goes down BEFORE the work so a prune that fails for a real
        # reason is not retried on the three remaining slots of the day. A
        # locked repository is not a real reason, so that one path puts the
        # stamp back and a later slot tries again.
        Set-Content -Path $stamp -Value $today
        function Reset-MaintenanceStamp {
            if ($lastMaintenance) { Set-Content -Path $stamp -Value $lastMaintenance }
            else { Remove-Item $stamp -ErrorAction SilentlyContinue }
        }
        Log "prune"
        & $cfg.Restic prune --max-unused 5% @common 2>&1 | Tee-Object -FilePath $log -Append | Out-Host
        $pruneRc = $LASTEXITCODE
        if ($pruneRc -eq 11) {
            Reset-MaintenanceStamp
            Log "prune postponed: repository locked, a later slot today retries"
            exit 0
        }
        if ($pruneRc -ne 0) { Fail "prune FAILED rc=$pruneRc" $pruneRc "Maintenance FAILED" }

        # $($...) is required: "--flag=$cfg.CheckSubset" would expand $cfg alone
        # and append the literal ".CheckSubset" (silently broke check until 06.09.2026)
        Log "check --read-data-subset=$($cfg.CheckSubset)"
        & $cfg.Restic check "--read-data-subset=$($cfg.CheckSubset)" @common 2>&1 | Tee-Object -FilePath $log -Append | Out-Host
        $checkRc = $LASTEXITCODE
        if ($checkRc -eq 11) {
            Reset-MaintenanceStamp
            Log "check postponed: repository locked, a later slot today retries"
            exit 0
        }
        if ($checkRc -ne 0) { Fail "check FAILED rc=$checkRc" $checkRc "Maintenance FAILED" }
    }
    Log "all done"
}
finally {
    Stop-BackupPowerGuard
    Remove-Item $lock -ErrorAction SilentlyContinue
}
