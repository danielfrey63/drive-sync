<div align="center">

# drive-sync

**Near-realtime, bidirectional Google Drive sync for Windows — built on [rclone](https://rclone.org).**

[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![Platform: Windows](https://img.shields.io/badge/platform-Windows%2010%2F11-0078D6?logo=windows)](https://github.com/danielfrey63/drive-sync)
[![PowerShell 7+](https://img.shields.io/badge/PowerShell-7%2B-5391FE?logo=powershell&logoColor=white)](https://github.com/PowerShell/PowerShell)
[![Built on rclone](https://img.shields.io/badge/built%20on-rclone-3F79AD)](https://github.com/rclone/rclone)

Local changes reach the cloud in **under a minute**, cloud changes land locally in **1–2 minutes**, and a nightly `rclone bisync` guarantees full reconciliation — battle-tested on a corpus of **1.6 million files (61 GiB)** that Google's own DriveFS client could no longer handle.

[How it works](#how-it-works) •
[Quick start](#quick-start) •
[Configuration](#configuration) •
[Operations](#operations-and-monitoring) •
[rclone upstream](#relation-to-rclone-upstream)

</div>

---

```text
$ pwsh -File sync-status.ps1
Last run:     2026-08-06 04:00  exit=0  27.9 min
Last success: 2026-08-06 04:28  (9.8 h ago)
Watcher up:   running (PID 38248), loop alive 0 min ago  lastFlush=2026-08-06 15:56  up=412 ren=17 del=9 parked=0
Watcher down: running (PID 28568), loop alive 0 min ago  lastFlush=2026-08-06 15:57  down=163 recycled=4

Checks
  ok    last successful bisync 9.8 h ago
  ok    upload watcher running, main loop alive
  ok    cloud watcher running, main loop alive
  ok    no open alerts
  ok    scheduled tasks: all 4 registered, enabled and running this copy
  ok    nightly bisync starts at 04:00, as configured
  ok    rclone remote gdrive: is configured
```

## Goals

drive-sync is a set of cooperating PowerShell scripts around rclone. In order of importance, it strives to be:

1. **Safe from data loss.** Nothing is ever hard-deleted: deletions go to the Drive trash (30 days) or the Windows recycle bin. Reactive deletes are capped per cycle, uploads never overwrite newer cloud versions (`--update`), and a delete storm beyond the cap is journalled and carried out before the next bisync, each entry re-checked against both sides.
2. **Self-healing.** A watchdog restarts watchers that died or whose loop stands still and raises an alert when the nightly run stays away, a start-up catch-up uploads everything modified while no watcher was alive, and the nightly full `bisync` reconciles whatever the reactive layer missed – the worst case is always bounded.
3. **Invisible.** Watchers run as windowless scheduled tasks (no console flashing), survive battery operation and reboots, and need zero interaction.
4. **Honest about its dependencies.** A stock rclone release works out of the box; pending rclone features are detected at runtime and used only when available.

## How it works

```mermaid
flowchart LR
    L[("Local root<br>D:\Meine Ablage")]
    C[("Google Drive<br>gdrive:")]
    W1["watch-drive.ps1<br>FileSystemWatcher<br>~20-40 s"]
    W2["watch-cloud.ps1<br>Changes API poll<br>~1-2 min"]
    B["sync-drive.ps1<br>nightly rclone bisync<br>full reconciliation"]
    L -- "new / update / rename / delete" --> W1 -- "copy · moveto · trash" --> C
    C -- "changes.list delta" --> W2 -- "copy · recycle bin" --> L
    L -. "04:00 safety net" .- B
    B -. "full reconciliation" .- C
```

Three tiers, each covering the blind spots of the one above:

1. **Upload watcher** (`watch-drive.ps1`): a `FileSystemWatcher` batches local events (debounce 15 s / 60 s), uploads via `rclone copy --files-from --no-traverse` (no tree listing; a file that fails on its own, typically because another program holds it open, is retried after 1, 2, 4 … 30 min instead of blocking the queue, a batch that fails as a whole pauses all uploads for up to 5 min), turns renames into server-side `rclone moveto` and verified deletes into Drive-trash moves. On start, a catch-up (`rclone copy --max-age` since the last liveness stamp) closes any coverage gap.
2. **Cloud watcher** (`watch-cloud.ps1`): polls the Drive Changes API with a persisted page token (cheap delta calls, no listing), downloads changed files and moves cloud-trashed files to the recycle bin. A ledger of recent own uploads suppresses echo downloads – an event is an echo only if it reports exactly the modtime and size that were uploaded, so a later change of the same path by a second machine still comes down (`upload-ledger.ps1`) –, and a record of local intent — the old name of a rename, a deleted path, written by the upload watcher the moment it reads the event — keeps the cloud watcher from downloading back what is gone locally on purpose while the cloud has not caught up yet.
3. **Nightly bisync** (`sync-drive.ps1`, default 04:00): full `rclone bisync` as the guarantee layer – conflicts, cloud-side folder renames, anything missed. Watchers defer their flushes while it runs. Before bisync starts, the wrapper carries out the deletes the watchers journalled beyond their cap (`journal-replay.ps1`): bisync only knows its last baseline, so a file created after it and deleted on one side looks new on the other and would be copied straight back. If the journal cannot be carried out, bisync does not start that night (exit 20, alert). Every `EmptyDirCleanupDays` a successful run also prunes empty folder skeletons on the remote (`rclone rmdirs` – bisync only tracks files and never sees directories without any).

### Known limitations

- Windows-only by design (FileSystemWatcher, Task Scheduler, recycle bin).
- Deletes/renames that happen while no watcher runs are only reconciled by the nightly bisync.
- Google-native files (Docs/Sheets/Slides) stay cloud-only (`--drive-skip-gdocs`).

## Quick start

**Requirements:** Windows 10/11, [PowerShell 7](https://github.com/PowerShell/PowerShell) (`scoop install pwsh`), [rclone](https://rclone.org) (`scoop install rclone`), and your own Google OAuth client id (see [howto-google-oauth.md](howto-google-oauth.md) — the shared rclone default id is heavily rate-limited).

```powershell
# 1. rclone remote (type drive, scope drive, your client id/secret)
rclone config              # create remote "gdrive"; then: rclone lsd gdrive:

# 2. add this machine to $DriveSyncMachines in config.ps1, adjust filters.txt

# 3. one-time baseline - reconciles both sides completely, can take hours
pwsh -File sync-drive.ps1 -Resync

# 4. register the scheduled tasks (nightly bisync + watchers + watchdog)
pwsh -File install-sync-task.ps1
pwsh -File install-watcher-task.ps1

# 5. check
pwsh -File sync-status.ps1
```

All installers are idempotent: re-running updates task definitions without disturbing running watchers.

## Configuration

Defaults live in [`config.ps1`](config.ps1). Values that differ per machine go into its table `$DriveSyncMachines`, keyed by `$env:COMPUTERNAME`; `sync-status.ps1` warns on a machine without an entry. A `config.local.ps1` (gitignored, see the [example](config.local.ps1.example)) is still read last, but only for what must not be in the repository: when this clone lies inside the synced corpus, Drive carries that file to every machine, so it is not machine-specific there.

| Key | Meaning | Default |
| --- | --- | --- |
| `LocalRoot` | local mirror root | `D:\Meine Ablage` |
| `RemoteName` | rclone remote name | `gdrive` |
| `StateDir` | runtime state (logs, locks, cursors) | `%LOCALAPPDATA%\drive-sync` |
| `MaxDeletes` | reactive delete cap per flush, counted after verification: a removed folder is one delete, a path that is back (upload side) or already gone locally (download side) is none; larger storms are journalled and carried out before the next bisync | `50` |
| `RecycleFolderMaxFiles` | a cloud trash event never recycles a local folder holding more files; such a folder is left to the bisync and its delete limit | `1000` |
| `BisyncMaxDeletePercent` | the nightly bisync aborts when it would delete more than this share of either side (`--max-delete`) | `5` |
| `ReviveGuardMaxRecycle` | before a normal bisync, local files missing from the last baseline that were deleted in the cloud meanwhile go to the recycle bin (`resync-guard.ps1 -OnlyNew`); more than this at once are only reported; `0` = off | `50` |
| `JournalDroppedDeletes` | record the paths a `MaxDeletes` storm dropped and carry those deletes out before every bisync; without it bisync copies back every dropped path that is younger than its baseline | `$true` |
| `PollSeconds` | Changes API poll interval | `60` |
| `AlertRepeatHours` | the same toast alert repeats at most this often | `12` |
| `AlertStaleSyncHours` | a failing nightly run that needs no resync alerts once the last success is older than this | `36` |
| `MaxBaselineAgeDays` | a normal run refuses to start on a baseline older than this; only `-Resync` gets past it | `3` |
| `AlertDuplicateObjects` | alert once a run names more paths with two Drive objects than this | `0` |
| `AlertWatcherRestarts` | watchdog alert once a watcher needed this many restarts within an hour | `3` |
| `AlertUploadStuckMinutes` | alert once a file could not be uploaded for this long, or no upload at all got through | `60` |
| `WatcherHungMinutes` | the watchdog restarts a watcher whose main loop gave no sign of life for this long while it waits for no transfer | `30` |
| `BisyncDailyAt` | daily start time of the reconciliation bisync (`HH:mm`) | `04:00` |
| `EmptyDirCleanupDays` | days between remote empty-dir cleanups (`rclone rmdirs` after a successful bisync); `0` disables | `30` |
| `EmptyDirCleanupExcludes` | paths the cleanup skips (folders whose only content is an unexportable google-native file would look empty) | `/Google Earth/**` |
| `WatcherLogonDelay` | logon start delay of both watcher tasks (ISO 8601 duration) | `PT3M` |
| `PacerMinSleep` / `PacerBurst` | Drive pacer tuning (safe with an own client id) | `10ms` / `200` |

Include/exclude rules live in [`filters.txt`](filters.txt) – changing them requires a one-time `sync-drive.ps1 -Resync`.

## Operations and monitoring

`pwsh -File sync-status.ps1` shows the last bisync, watcher liveness (instance lock and sign-of-life stamp) and transfer counters, then checks the installation against the configuration: tasks registered, enabled and pointing at this copy, the nightly start time against `BisyncDailyAt`, open alerts, a `filters.txt` that changed since the last resync, a `config.local.ps1` that is synced to the other machines. It changes nothing and names the script that would; exit code 1 if any check warns. All runtime state lives in the configured `StateDir`.

### Forcing a sync from the command line

- **Usually unnecessary:** the cloud watcher polls the Changes API every `PollSeconds`, so files uploaded straight to the cloud land locally within 1–2 minutes – not only at night. If they don't, check `sync-status.ps1` first – a dead watcher or a filtered path is more likely than a missing "force". Google-native docs and filtered paths never come down, by design.
- **Full reconciliation now** – same as the nightly run, locks, logs and `status.json` included (watchers defer automatically): `pwsh -File sync-drive.ps1`. A full run lists both sides completely; 15–35 min on the current corpus (November 2026).
- **Pull one remote folder down immediately** (never deletes locally, `--update` never overwrites newer local files; add `--dry-run` to preview):

  ```powershell
  rclone copy "gdrive:<subpath>" "D:\Meine Ablage\<subpath>" --update --filter-from "<repo>\filters.txt" --drive-skip-gdocs --modify-window 1s -P
  ```

  Keep `--drive-skip-gdocs` (otherwise google-native docs come down as `.docx`/`.xlsx` exports and get re-uploaded as new files) and the filters file (otherwise excluded paths materialise locally).
- **Avoid** `rclone sync gdrive: <local>`: it mirrors deletions and bypasses every safety net of this setup.

### Adding a second machine

Every machine keeps its own bisync listings, locks, ledger and Changes cursor, so two machines against one remote work — with four rules learned the hard way (2026-09-21 to 25, 2026-11-26):

1. **Nothing stale on the new machine before the first resync.** `--resync` merges and never deletes: any file that exists only locally is uploaded again, including everything that was deliberately deleted elsewhere since that copy was made (676 revived files on the first attempt). `sync-drive.ps1 -Resync` therefore runs `resync-guard.ps1` first: the Drive trash is the deletion log — every local file that matches a trashed cloud file by path, is not newer than that tombstone (equal modtime = the deleted copy itself, older = it never saw the last edit before the deletion) and is not live in the cloud again goes to the recycle bin before the resync starts (`-DryRun` reports only, `-SkipResyncGuard` bypasses). First, though, the guard carries out the local deletes the upload watcher only journalled beyond its delete cap (`dropped-deletes-path1.txt`) – the same step every normal run starts with (`journal-replay.ps1`): they never reached the cloud and are in no trash, so after a blocked nightly run the resync would download every one of them again (84 files on 2026-10-20). A journalled path is trashed in the cloud only if it is still gone locally and its cloud copy is not newer than the delete. The cloud-side journal (`dropped-deletes-path2.txt`) needs no step of its own here: those files are in the Drive trash, which is exactly what the tombstone rule reads. Reach is the trash retention of 30 days; for older stale copies start from an empty local root or run `rclone check "<local>" gdrive: --one-way --missing-on-dst stale.txt --filter-from filters.txt` and delete what it lists. If a resync did run unguarded, hunt the revived files on the *other* machine too: its cloud watcher downloads them within minutes, so they show up in the next nightly log as `File is new` on both paths — cross-check that set against the trash (path + modtime), not just what is missing locally (245 files were missed that way on 2026-09-25). A normal run has the same gap for files born after its last baseline: bisync reads them as new and uploads them, even when another machine deleted them meanwhile (four workshop decks came back from the P16 on 2026-12-03). Before every normal run `sync-drive.ps1` therefore calls the guard with `-OnlyNew`: the same tombstone rule, but only for local twins the last path1 listing does not know, at most `ReviveGuardMaxRecycle` at once (~4 min, mostly the trash listing).
2. **Resync with `-ResyncMode newer`.** The default (`path1`, local wins) would let an older local copy overwrite newer cloud versions.
3. **Offset the nightly runs** (`BisyncDailyAt` in the machine's entry of `$DriveSyncMachines`, e.g. `02:00` vs `04:00`), then run `install-sync-task.ps1` on that machine. Two bisyncs modifying the same remote at once are not safe; the final listing validation fails on the other machine's writes.
4. **A bisync holds back the other machine (`remote-lease.ps1`).** The bisync mutex is `Local\`: it pauses this machine's watchers only. On 2026-11-26 the P15's upload watcher pushed edits during the P16's two-hour resync, and its final listing check aborted ("path1 and path2 are out of sync"). Every run of `sync-drive.ps1` therefore also takes a lease in the cloud, `gdrive:.cache/drive-sync/lease-<COMPUTERNAME>.json` (below `.cache/`, which `filters.txt` already excludes; one file per machine, so two machines never write the same object). It is renewed every 10 min from a thread and lapses 30 min after the last renewal, so a killed run or a laptop that sleeps mid-run blocks nothing for long. While another machine's lease is live, the upload watcher defers its flushes and its start-up catch-up (a catch-up already running is watched every 15 s and stopped when a bisync starts, here or there), and `sync-drive.ps1` waits up to `RemoteLeaseWaitHours` (exit 21 and an alert after that). Two machines starting together: each writes, waits 5 s and reads again; the earlier start keeps the lease. A lease that cannot be read or written never blocks a run. Limit: it holds back drive-sync only - an edit in the Drive web UI, a Google Doc or the phone during a long resync still aborts it. Both machines need the new scripts and restarted watchers (`restart-watchers.ps1`) before it protects anything.

Also: unlock BitLocker data drives automatically (`Enable-BitLockerAutoUnlock -MountPoint D:`, drive must be unlocked to run it) — a scheduled run against a locked drive aborts critically after grinding through every file; the root guard in `sync-drive.ps1` now waits up to 4 h for the drive instead. And `.git` directories are excluded from the corpus, so repos on the second machine need `git init -b main` + remote + `git reset --hard <remote>/main` once.

And this repository itself lives inside the corpus: Drive delivers its files to the second machine, and a `git pull` there writes them a second time. `.gitattributes` pins the line endings so both copies are byte-identical (on 2026-10-09 an LF/CRLF mismatch let bisync park two watcher modules as `.conflictN`; both watchers crash-looped once restarted). Still prefer `git fetch` + `git reset --soft origin/main` over `git pull` on the second machine: it moves HEAD without touching files Drive has already delivered. Watchers load their code only at start, so run `restart-watchers.ps1` after either. It returns once the upload watcher has finished its start-up catch-up (2–3 min), not merely when its process is up. Once per clone, `install-git-hook.ps1` adds `githooks/check-text.sh` to the pre-commit hook: it rejects staged files whose working-tree line endings deviate from `.gitattributes` or that carry control characters (`.git/` is not synced, so the P16 needs this run too).

A machine that is away for days must not simply resume: with the lid closed, Windows Modern Standby keeps scheduled tasks running, and from 23.10. to 31.10.2026 the P16 ran its nightly job on a baseline that every run failed to renew – one finally pushed 70 conflict copies and the pre-restructure `Develop/sem` layout back into the cloud. `sync-drive.ps1` therefore refuses a normal run once the last success is older than `MaxBaselineAgeDays` (default 3) and raises the `bisync-stale` alert. Bring such a machine back with `sync-drive.ps1 -Resync -ResyncMode newer`, which runs `resync-guard.ps1` first; `-AllowStaleBaseline` overrides the check for a deliberate normal run. To park a machine, disable its four `DriveSync` tasks (`Disable-ScheduledTask`) and stop the watchers – closing the lid is not enough.

<details>
<summary><b>State files reference</b></summary>

| Path | Content |
| --- | --- |
| `status.json` | last and last successful bisync run |
| `logs\bisync-*.log` | one log per bisync run, newest 30 kept |
| `watcher.log`, `cloud-watcher.log` | watcher logs (rotated), incl. 10-min heartbeats |
| `watcher-flush.log` | rclone's log of the last upload batch (appended to `watcher.log` after each flush) |
| `watcher.lock`, `cloud-watcher.lock`, `sync.lock` | PID of the process holding the instance lock – the lock itself is a named mutex that Windows releases with the process (single instance / bisync precedence) |
| `watcher-status.json`, `cloud-watcher-status.json` | counters for `sync-status.ps1` |
| `cloud-watcher-pagetoken.txt` | persisted Changes API cursor; deleting it restarts from "now" (the gap is closed by the next bisync) |
| `upload-ledger.txt` | echo control: own uploads of the last 60 min (path, modtime, size) |
| `local-intent.txt` | local renames and deletes not yet carried to the cloud; the cloud watcher does not download these back. Entries expire 180 s after the cloud caught up, or after 60 min if it never did |
| `dropped-deletes-path1.txt`, `dropped-deletes-path2.txt` | paths whose delete a `MaxDeletes` storm dropped, per bisync side (path1 = deleted locally, path2 = deleted in the cloud); carried out and cleared before the next bisync. A `.consuming` twin is a batch a run has claimed and not finished – the next run picks it up |
| `rmdirs-last.txt` | timestamp of the last remote empty-dir cleanup |
| `watcher-lastseen.txt`, `watcher-catchup.log` | liveness stamp of the upload watcher ("everything up to here is uploaded or captured" — only advances while nothing is pending) and the log of the last start-up catch-up |
| `alerts.json`, `alerts.log` | last firing time per alert key (re-armed by recovery); every alert raised |
| `watcher.alive`, `cloud-watcher.alive` | sign of life of each watcher's main loop, touched once a minute; the watchdog reads the age |
| `watchdog-restarts.json` | restart times per watcher within the last hour (crash-loop detection), and since when the nightly run has looked missing |
| `watchdog.log`, `watchdog-pause` | watchdog log; the pause marker suppresses restarts during maintenance (auto-discarded after 6 h; a first line `pid:<n>` keeps it alive as long as that process runs) |
| `bin\rclone.exe` | optional custom rclone build; the watchers prefer it, deleting it falls back to the PATH rclone |

</details>

<details>
<summary><b>Manual task setup (without the installer scripts)</b></summary>

The four tasks can also be created by hand in Task Scheduler (`taskschd.msc`), as the logged-on user, "Run only when user is logged on":

| Task | Trigger | Action | Settings |
| --- | --- | --- | --- |
| `DriveSync watcher` | At log on | `wscript.exe` with arguments `//B //Nologo "<repo>\run-hidden.vbs" "<path>\pwsh.exe" -NoProfile -File "<repo>\watch-drive.ps1"` | no time limit; do not start a new instance if one is running |
| `DriveSync cloud watcher` | At log on | as above, with `watch-cloud.ps1` | as above |
| `DriveSync watchdog` | Once, then repeat every 15 min | as above, with `watchdog.ps1` | time limit 5 min; run as soon as possible after a missed start |
| `DriveSync rclone bisync` | Daily 04:00 | `pwsh.exe` with arguments `-NoProfile -WindowStyle Hidden -File "<repo>\sync-drive.ps1"` | time limit 6 h; only on network; run missed starts when available |

Two hard-won details:

- The `wscript.exe` + `run-hidden.vbs` detour exists because `pwsh -WindowStyle Hidden` still flashes a console window on start. The bisync task deliberately runs **without** the wrapper: only a directly launched process can be killed by its 6 h execution time limit. The backup task (`backup/install-backup-task.ps1`) uses the shared launcher from `ai-toolbox/tools/run-hidden` instead, which waits for pwsh and returns its exit code, so the time limit and the task result keep working there; the watcher tasks could move to it with its `--detach` flag.
- For all four tasks, disable **"Start the task only if the computer is on AC power"** and **"Stop if the computer switches to battery power"**. The PowerShell `New-ScheduledTaskSettingsSet` defaults are silently restrictive — with them, pulling the power cord kills the watchers and task starts on battery hang in the queue.

</details>

<details>
<summary><b>Uninstall</b></summary>

Scripted: `pwsh -File uninstall.ps1` stops both watcher processes and removes all four tasks; `-RemoveState` also deletes the state directory. Manually:

1. Stop the watcher processes: PIDs are in `watcher.lock` and `cloud-watcher.lock` inside the state dir (`Stop-Process -Id <pid>`). If a bisync is running (`uninstall.ps1` refuses to go on then and names its PID), let it finish first.
2. Delete the four tasks: `schtasks /Delete /F /TN "DriveSync watcher"` etc. (or in `taskschd.msc`).
3. Optionally delete the state: `Remove-Item -Recurse -Force "$env:LOCALAPPDATA\drive-sync"`.
4. Optionally remove the rclone remote (`rclone config delete gdrive`) and revoke the OAuth access in your Google account.

Uninstalling never touches your data: the local mirror and the cloud content stay untouched, only the synchronisation ends.

</details>

## Off-site backup (restic)

Full setup, restore and troubleshooting notes live in [backup/README.md](backup/README.md); recovery scenarios and the two drills (quarterly restore, and a secrets drill from a second Linux or Windows machine) are in [backup/RESTORE.md](backup/RESTORE.md). The sync is a mirror, not a backup: a deletion or an encrypting malware propagates to the cloud within seconds. `backup/` adds an independent, versioned, client-side encrypted copy of `C:` (user data, no OS/program files) and `D:\Meine Ablage` to a Hetzner Storage Box via [restic](https://restic.net) over SFTP.

- **Transport**: SSH port 23 of the box (OpenSSH), never port 22 (ProFTPD `mod_sftp`, no post-quantum key exchange). The `storagebox` alias in `~/.ssh/config` pins `KexAlgorithms sntrup761x25519-sha512@openssh.com`, so a downgrade to a classical exchange fails instead of silently connecting. restic is pointed at the Microsoft OpenSSH build under `scoop\apps\openssh` (`sftp.command`), because the MSYS `ssh` in `PATH` cannot reach the Windows `ssh-agent` that holds the passphrase-protected key.
- **Encryption at rest**: restic (AES-256, key derived from the repository password in `%LOCALAPPDATA%\restic\storagebox-password.txt`). Losing that password loses the backup — keep a copy in the password manager.
- **Schedule**: every 6 h from 05:00 (after the bisync), elevated for VSS snapshots of locked files. A snapshot is only a tree of pointers into deduplicated chunks, so frequent runs cost little; retention thins them out: every state for 7 days, then 30 daily, then 12 monthly. `prune` and a 2 % `check --read-data-subset` on Sundays.
- **Excludes**: `backup/restic-excludes.txt` — OS, installed programs, package/build caches, WSL/Docker disk images; `.git`, `.claude` and `.env` stay in, unlike the sync filters.

```powershell
# one-time: key in the Windows ssh-agent, repository initialised (see backup/backup-config.ps1)
.\backup\run-backup.ps1 -DryRun            # scan only, shows what would be added
.\backup\run-backup.ps1                    # manual run (VSS only when elevated)
.\backup\install-backup-task.ps1           # from an elevated console: registers the daily task
restic snapshots -o "sftp.command=C:/Users/<you>/scoop/apps/openssh/current/ssh.exe storagebox -s sftp"
```

## Relation to rclone upstream

Everything here rides on [rclone](https://github.com/rclone/rclone) (`bisync`, `copy`, `moveto`, the Drive backend). Building this produced three upstream contributions, currently in flight:

| Contribution | What it does | Used here for |
| --- | --- | --- |
| [PR #9598](https://github.com/rclone/rclone/pull/9598) — `--files-from-strict` (review + testing) | `copy --files-from` fails loudly on missing paths instead of skipping silently | upload batches fail and retry instead of dropping files |
| [Issue #9737](https://github.com/rclone/rclone/issues/9737) / [PR #9741](https://github.com/rclone/rclone/pull/9741) — `--local-use-trash` | local backend deletes to the Windows recycle bin (or freedesktop/macOS trash) | cloud-trash propagation, with a Win32 `SHFileOperation` fallback |
| [Issue #9738](https://github.com/rclone/rclone/issues/9738) — `rclone changes` | first-class change-polling command | would replace most of the custom Changes API code in `watch-cloud.ps1` |

Both watchers detect these flags at runtime and degrade gracefully, so a **stock rclone release works out of the box**. To use the pending features today, build rclone from a branch containing the backports and drop the binary at `<StateDir>\bin\rclone.exe` — the watchers prefer it automatically.

## Background

drive-sync replaced Google's official DriveFS client after it repeatedly failed on this corpus: runaway RAM (11+ GB), a wedged virtual drive that blocked every PowerShell start, and rebuild loops progressing at ~500 items/hour over 2.5 million cloud items. Two full state resets later the pattern was clear — DriveFS does not scale to this corpus. The migration notes live in [HANDOVER-2026-07-30-drivefs-rclone.md](HANDOVER-2026-07-30-drivefs-rclone.md); `analyze-corpus.ps1`, `move-ablage-repos.ps1` and `purge-cloud-moved.ps1` are one-off utilities from that migration, kept for reference.

## Components

| File | Purpose |
| --- | --- |
| `config.ps1` | central configuration: defaults, and per machine `$DriveSyncMachines` (by `$env:COMPUTERNAME`); `config.local.ps1` is read last |
| `sync-drive.ps1` | bisync wrapper (lock, logs, `status.json`); `-Resync` re-baselines, `-DryRun` previews |
| `watch-drive.ps1` | upload watcher local → cloud (new/update/rename/delete + start-up catch-up) |
| `watch-cloud.ps1` | download watcher cloud → local (new/update/trash); `-Once` runs a single cycle |
| `watchdog.ps1` | every 15 min: restarts watchers that died or whose main loop stands still (`WatcherHungMinutes`, never in the middle of a transfer), alerts when one keeps dying right after start, and alerts when the nightly bisync does not happen at all (task missing, disabled, not started for `AlertStaleSyncHours`, or dying before it writes a status) |
| `liveness.ps1` | the checks behind that dead man's switch: the watchers' stamp, the verdict on a silent watcher, the verdict on the nightly task |
| `notify.ps1` | toast alerts that stay in the Action Center and open their details with a click – usually the log of what went wrong, else `alerts.log` (via `ai-toolbox\tools\notify\toast.ps1`), one per condition every `AlertRepeatHours`: bisync needs a resync, bisync failing longer than `AlertStaleSyncHours`, local root unwritable, resync guard failed, a watcher crash-looping (`AlertWatcherRestarts` restarts within an hour, with the cause), uploads failing for `AlertUploadStuckMinutes`, a watcher silent for hours behind a transfer, the nightly run staying away |
| `drive-api.ps1` | direct Drive v3 API with the rclone remote's OAuth token: path resolution for the cloud watcher, flat trash listing for the resync guard (~75 s instead of ~90 min) |
| `filter-rules.ps1` | shared exclude logic for the watchers, derived from `filters.txt` |
| `delete-journal.ps1`, `journal-replay.ps1` | the journal of deletes a watcher dropped at `MaxDeletes`, and the step that carries them out before every bisync and before a resync: a locally deleted path goes to the Drive trash unless it is back on disk or its cloud copy changed after the delete; a cloud-deleted path goes to the recycle bin unless it is live in the cloud again or was written locally after the delete |
| `upload-ledger.ps1` | echo control between the watchers: own uploads with modtime and size |
| `upload-retry.ps1` | retry bookkeeping of the upload watcher: reads rclone's log of a batch for the paths that failed, parks them with a growing delay and names the ones that stay stuck |
| `conflict-names.ps1` | recognises bisync's `.conflictN` losers: the upload watcher never replays that rename, `sweep-conflicts.ps1` moves the losers out of the corpus, the cloud watcher alerts (`conflict-incoming`) when one arrives that our own sweep did not log – another machine made it |
| `sweep-conflicts.ps1` | after each run: moves this run's losers to `%LOCALAPPDATA%\drive-sync\conflicts\<stamp>`; then `-Scan` checks every `.conflictN` in the fresh baseline listing, moves the redundant ones (identical, prefix of the original, in git history) and alerts (`conflict-review`) for the rest; `-WhatIf` only reports |
| `test-conflict-chain.ps1` | tests for the two modules above (no cloud access) |
| `test-journal-replay.ps1` | the journal and its replay against a real `rclone bisync` between two scratch folders: the resurrection without the replay, both sides, foreign changes, dry run, an unreachable remote (local only) |
| `test-upload-retry.ps1` | the module above against real log lines and a real `rclone copy` with one file held open (local only) |
| `test-liveness.ps1` | tests for `liveness.ps1` (local only) |
| `single-instance.ps1` | instance lock for the watchers and the bisync wrapper (named mutex, PID file beside it), and the question "is a bisync running" for everyone else |
| `test-single-instance.ps1` | tests for the lock across processes, including a holder that is killed (local only) |
| `process-tree.ps1` | stops a watcher together with the rclone it started (restart-watchers, watchdog, uninstall), or only that rclone (the catch-up); a child must be younger than its parent, because a watcher's parent PID is dead and handed out again |
| `test-process-tree.ps1` | tests for it with a real `rclone serve` below a stand-in, plus the reused-PID case on a constructed snapshot (local only) |
| `remote-lease.ps1` | cross-machine bisync lease in the cloud: taken and renewed by `sync-drive.ps1`, honoured by the upload watcher of the other machine and by its bisync |
| `test-remote-lease.ps1` | tests for the lease against a scratch folder: take, see, renew, release, expiry, the same-moment race, an unreachable remote (local only) |
| `test-recycle-guard.ps1` | a cloud signal never recycles a local item that matches only in another letter case, nor a large folder (local only; re-enacts 2026-11-22) |
| `test-revive-guard.ps1` | the revive guard finds a candidate in the baseline listing despite rclone's escapes and NFD names (local only) |
| `test-power-guard.ps1` | the backup's power guard holds its request, registers for standby and stops only its own child processes (local only) |
| `run-tests.ps1` | runs all offline tests in parallel, one line per test, full output of a failing one; `-IfStaged` for the pre-commit hook |
| `test-pending-rename.ps1` | an upload pending when its file or folder is renamed follows the new name, and a copy a resync brought back under the old name is recycled; `-Live` runs it against the watcher and the cloud in `Temp\` |
| `test-filters.ps1` | the watchers' exclude logic (`filter-rules.ps1`) must give rclone's answer for a sample of every rule in `filters.txt` – run it after each filter change (local only) |
| `test-alerts.ps1` | tests for `notify.ps1`; `-Live` shows one real test toast |
| `run-hidden.vbs` | windowless task launcher (no console window flashing) |
| `install-sync-task.ps1`, `install-watcher-task.ps1` | register the scheduled tasks (idempotent) |
| `uninstall.ps1` | stops the watchers and removes all four tasks (`-RemoveState` also deletes the state dir) |
| `sync-status.ps1` | status overview (last bisync, watcher liveness and counters) and health check of the installation against the configuration; read-only, exit code 1 on a warning |
| `howto-google-oauth.md` | how to create your own Google OAuth client id |
| `backup/run-backup.ps1`, `backup/backup-config.ps1`, `backup/restic-excludes.txt` | restic off-site backup to the Hetzner Storage Box (backup → forget → prune/check) |
| `backup/install-backup-task.ps1` | registers the daily elevated backup task (idempotent) |

## Pitfalls when changing the scripts

- **Unicode names: compare ordinally.** The same accented letter can be stored composed (NFC, `é` = U+00E9) or decomposed (NFD, `e` + U+0301). NTFS keeps both spellings as two files, Drive and rclone treat them as one name. PowerShell's `-eq`, `-ceq` and `-ieq` call such strings equal, so a check built on them cannot see the difference – on 2026-11-07 it hid 98 NFC/NFD pairs. Use `[string]::CompareOrdinal`, or collections with `[StringComparer]::Ordinal`/`OrdinalIgnoreCase`, wherever two names must be told apart.
- **rclone output is UTF-8.** `config.ps1` sets the console encoding for every script; without it the hidden tasks decode rclone's output as ibm850 and names with umlauts or arrows no longer match (the guard recycled 5 live files that way on 2026-11-07).
- **Filter changes need a resync**, and `test-filters.ps1` afterwards: bisync tracks the filter file, and the watchers read the same file through their own parser.
- **Write files with CRLF.** `githooks/check-text.sh` rejects anything else; the Write tool and heredocs produce LF.
- **Run the tests.** `pwsh -File run-tests.ps1` runs every offline test side by side (about 30 s, no cloud access); `run-tests.ps1 liveness` only those with that word in the name. The pre-commit hook runs them whenever a script or `filters.txt` is part of the commit. `install-git-hook.ps1` installs the text check and the tests into the hook, once per clone and again after it changed; `.git/` is not synced.

## License

[MIT](LICENSE)
