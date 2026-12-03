# Central drive-sync configuration. Every script dot-sources this file.
#
# Do NOT edit the defaults for a machine-specific setup: create a
# config.local.ps1 next to this file (gitignored, see config.local.ps1.example)
# and override individual entries there.

# rclone writes UTF-8. PowerShell decodes native output with the console code
# page, which is ibm850 in the hidden scheduled tasks: "Aufträge" came back as
# "AuftrÃ¤ge". On 2026-11-07 the resync guard therefore missed the live cloud
# copies of exactly the 5 candidates with ä or → in their names and recycled
# their local files (the resync downloaded them again). Every script that
# parses rclone output dot-sources this file, so set it once here.
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
$OutputEncoding = [System.Text.UTF8Encoding]::new($false)

$DriveSyncConfig = @{
    # local mirror root and the rclone remote it syncs with
    LocalRoot     = "D:\Meine Ablage"
    RemoteName    = "gdrive"        # must exist in the rclone config ("rclone listremotes")

    # runtime state: logs, locks, cursors, ledger, optional custom rclone build
    StateDir      = Join-Path $env:LOCALAPPDATA "drive-sync"

    # reactive delete cap per flush cycle, counted after verification (a
    # removed folder is one delete); larger storms are journalled and carried
    # out before the next bisync (safety against sync-amplified mass deletions)
    MaxDeletes    = 50

    # a cloud trash event never recycles a local folder holding more files
    # than this (recycle-bin.ps1); larger ones are left to the bisync, whose
    # own limit below applies
    RecycleFolderMaxFiles = 1000

    # bisync aborts when a run would delete more than this share of either
    # side (rclone --max-delete, percent; rclone's default is 50). On
    # 2026-11-23 a run deleted 405'325 cloud files - 34 % of the corpus -
    # after a local folder had been removed by mistake.
    BisyncMaxDeletePercent = 5

    # before a normal bisync, recycle local files that are not in the last
    # baseline but were deleted in the cloud meanwhile (resync-guard.ps1
    # -OnlyNew) - otherwise bisync reads them as new and uploads them again.
    # More stale copies than this at once are only reported. 0 = off.
    ReviveGuardMaxRecycle = 50

    # record the paths a MaxDeletes storm dropped and carry them out before the
    # next bisync (journal-replay.ps1). Without this the cap does not defer a
    # delete, it can invert it: a file created after the last baseline and
    # deleted before the next one is invisible to bisync as a deletion and
    # comes back as "new on the other side" (2026-09-05, eight files).
    # Off = the old behaviour.
    JournalDroppedDeletes = $true

    # Drive Changes API poll interval of the cloud watcher (seconds)
    PollSeconds   = 60

    # toast alerts (notify.ps1): the same alert repeats at most every N hours
    AlertRepeatHours = 12
    # a nightly run that fails without needing a resync (e.g. a transient
    # network error, retried next night) alerts only once the last success
    # is older than this
    AlertStaleSyncHours = 36
    # a normal nightly run refuses to start once the last success is older
    # than this; only a -Resync (through resync-guard.ps1) gets past it
    MaxBaselineAgeDays = 3
    # alert once a run's log names more paths with two objects ("Duplicate
    # object found") than this; 0 = any
    AlertDuplicateObjects = 0
    # the watchdog alerts once a watcher needed this many restarts within
    # an hour (it dies right after start - missing file, parse error, ...)
    AlertWatcherRestarts = 3
    # the upload watcher alerts once a file has failed to upload for this long
    # (locked by another program), or once no upload at all got through for
    # this long (network, sign-in, quota)
    AlertUploadStuckMinutes = 60
    # the watchdog restarts a watcher whose main loop has given no sign of
    # life for this long while it waits for no transfer (liveness.ps1)
    WatcherHungMinutes = 30

    # cross-machine bisync lease (remote-lease.ps1): while one machine runs a
    # bisync, the other one's upload watcher holds its flushes and its own
    # bisync waits. The folder must stay below an excluded path (.cache/ in
    # filters.txt). A lease lapses unless renewed within RemoteLeaseMinutes;
    # the watchers ask the cloud at most every RemoteLeaseCheckSeconds; a
    # bisync waits up to RemoteLeaseWaitHours for the other machine.
    RemoteLeaseDir          = ".cache/drive-sync"
    RemoteLeaseMinutes      = 30
    RemoteLeaseCheckSeconds = 60
    RemoteLeaseWaitHours    = 4

    # daily start time of the reconciliation bisync ("HH:mm"); a full run
    # lists both sides completely, so pick a quiet slot
    BisyncDailyAt = "04:00"

    # days between remote empty-dir cleanups (rclone rmdirs after a successful
    # nightly bisync). bisync only tracks files, so trees whose files were
    # deleted or filtered out leave folder skeletons behind on the cloud
    # (15'634 removed on the first cleanup, 2026-08-16). 0 disables.
    EmptyDirCleanupDays = 30

    # paths the cleanup must not touch: folders whose only content is an
    # unexportable google-native file (e.g. Earth projects, Forms) are
    # invisible in listings and would look empty. The Drive API refuses to
    # delete them anyway, but excluding known cases avoids noisy errors.
    # (2026-11-21: Champagner Reise refused, 3 attempts, 30 min)
    EmptyDirCleanupExcludes = @("/Google Earth/**", "/Champagner/Services/Verkauf/Events/Ideen/**")

    # logon start delay of both watcher tasks (ISO 8601 duration). The start-up
    # catch-up lists the full corpus (~2 min of metadata I/O); run concurrently
    # with logon it starved App Readiness' packaged COM servers past their 120 s
    # DCOM timeout and the shell waited ~3 min on that group (seen 2026-08-15).
    # The catch-up covers the delayed window, so nothing is lost.
    WatcherLogonDelay = "PT3M"

    # Google Drive pacer tuning - safe with an OWN OAuth client id, too
    # aggressive for the shared default rclone client id
    PacerMinSleep = "10ms"
    PacerBurst    = 200
}

# Values that differ per machine, chosen by $env:COMPUTERNAME. This file is
# synced to every machine through Drive, and so is a config.local.ps1 next to
# it: on 2026-11-10 the "machine-specific" 02:00 of the P16 was found in
# effect on the devbox as well. One table that names every machine cannot be
# mixed up that way. sync-status.ps1 warns on a machine without an entry.
$DriveSyncMachines = @{
    # Windows devbox
    "DESKTOP-ORT64TC" = @{ BisyncDailyAt = "04:00" }
    # ThinkPad P16 Gen 3
    "DANILENOVOP16G3" = @{ BisyncDailyAt = "02:00" }
}

# snapshots for sync-status.ps1, to name where a value comes from: the
# defaults above, then after the machine entry
$DriveSyncConfigDefaults = $DriveSyncConfig.Clone()
$DriveSyncMachine = $DriveSyncMachines[$env:COMPUTERNAME]
if ($DriveSyncMachine) { foreach ($k in @($DriveSyncMachine.Keys)) { $DriveSyncConfig[$k] = $DriveSyncMachine[$k] } }
$DriveSyncConfigMachine = $DriveSyncConfig.Clone()

# still honoured, for a value that must not be in the repository at all
$__localConfig = Join-Path $PSScriptRoot "config.local.ps1"
if (Test-Path $__localConfig) { . $__localConfig }

# derived values used by all scripts
$DriveSyncConfig.Remote = "$($DriveSyncConfig.RemoteName):"
$DriveSyncConfig.Pacer = @(
    "--drive-pacer-min-sleep", $DriveSyncConfig.PacerMinSleep
    "--drive-pacer-burst", "$($DriveSyncConfig.PacerBurst)"
)
