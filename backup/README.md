# backup — restic off-site backup to a Hetzner Storage Box

The sync in the parent directory is a mirror: a deletion or an encrypting malware reaches the cloud within seconds. This directory adds the thing a mirror is not — an independent, versioned, client-side encrypted copy of `C:` (user data, no OS or program files) and `D:\Meine Ablage` on a [Hetzner Storage Box](https://www.hetzner.com/storage/storage-box/), written by [restic](https://restic.net) over SFTP.

## How it works

```
C:\  +  D:\Meine Ablage
        │  restic backup (VSS snapshot, content-defined chunking, AES-256)
        ▼
  ssh.exe storagebox -s sftp        Microsoft OpenSSH build, key from the Windows ssh-agent
        │  port 23, KEX sntrup761x25519 (post-quantum hybrid, enforced)
        ▼
  uXXXXXX.your-storagebox.de:/home/restic
```

- **Snapshots are pointer trees.** Every file is cut into content-defined chunks; a chunk is stored once, no matter how many snapshots reference it. A snapshot is a tree of pointers into those chunks — like a git commit — so taking one costs a metadata scan plus the changed chunks, not a copy.
- **Schedule:** every 6 h from 05:00 (05:00, 11:00, 17:00, 23:00), after the 04:00 bisync. The task runs elevated so that restic can take a VSS snapshot and read locked files (Outlook, browser profiles, running databases).
- **Retention** (`forget` after every run): every state for 7 days, then one per day for 30 days, then one per month for 12 months. `prune` frees the chunks no snapshot references any more and `check --read-data-subset=2%` reads back a random 2 % of the data — both on Sundays only, because they rewrite the index over SFTP. With **several machines in one repository**, set `MaintenanceHost` to the `COMPUTERNAME` of the one that owns prune: the lock is exclusive, and the loser of that race would report a failure for something that is not one. `forget` stays on every machine, since `--group-by host,paths` gives each host its own chains.

  **`forget` is exclusive too, and a blocked one is not a failed backup.** It waits `--retry-lock 30m` for the other machine, but a long source outlasts any wait: E: ingested 1.25 TB from 05.12.2026 in a single run of over 25 h, and five slots in a row reported "Backup FAILED" although every snapshot had been written. Retention is therefore **postponed** instead: when the holder is a restic process on this machine it is visible, so the wait is skipped straight away and simply logged; when it is the other machine, `rc=11` after the wait does the same. `backup-status.ps1` shows the state (`Forget: last run …`, plus the blocking PID). It turns into a real failure only when the lock has **no visible owner** for longer than `RetentionStaleHours` (72 h) — that is the case the bound is for, a leftover lock from a crashed run, which `restic unlock` clears. On a maintenance day a locked repository leaves the day's stamp untouched, so a later slot the same day picks prune and check up again.
- **Suspend tolerance:** the laptop is put to sleep on purpose whenever it travels, and a suspend mid-run kills the ssh session. A failed source is retried on a widening ladder (1, 3, 7, 15, 30 min), and each step waits *for the box to answer* rather than for the clock, so a short nap costs one poll and a long one uses the budget. After that the run reports a **postponement**, not a failure: the next slot continues from the repository index. Only a missing network counts as that — a reachable box whose ssh refuses (key gone from the agent, host key changed, SSH-Support switched off) is a real failure and says so. Four postponements in a row, a full day without a backup, escalate to a failure as well.
- **Standby guard** (`power-guard.ps1`): while a run is active it holds a «system required» power request, so the machine does not fall asleep on its own (`powercfg /requests` lists it). A closed lid still sends it to sleep, which no program can refuse; Windows announces that about two seconds ahead, and the guard stops restic at once, so its shadow copy and ssh session are gone before the machine sleeps. The run then ends as a postponement. On 2026-12-03 (and 2026-11-05) closing the lid mid-backup left the laptop hanging on its way into standby for six hours, until a hard restart.
- **Encryption:** restic, AES-256-CTR + Poly1305-AES, key derived from the repository password. Hetzner sees blobs with random content and random names, no file names, no directory structure.
- **Transport:** port 23 of the box is OpenSSH and negotiates `sntrup761x25519-sha512`, a hybrid post-quantum key exchange; port 22 is ProFTPD `mod_sftp` and only offers classical ECDH/DH. The `storagebox` host alias pins the PQ KEX, so a downgrade fails instead of silently connecting. Since the data on the wire is already restic-encrypted, this protects mainly the login, not the payload — but it is free.

## Files

| File | Purpose |
| --- | --- |
| `run-backup.ps1` | the pipeline: backup → tripwire → forget → (Sundays) prune → check; lock, daily log, error summary. `-DryRun` scans without uploading, `-NoVss` skips the snapshot, `-SkipMaintenance` stops after the backup, `-ClearAnomaly` releases the tripwire latch |
| `backup-config.ps1` | repository, password file, retention, schedule, pinned ssh command, tripwire thresholds. Machine-specific overrides go into `backup-config.local.ps1` (gitignored) |
| `backup-metrics.ps1` | shared: turns the summaries restic stores inside each snapshot into per-chain rates, and judges a run against the thresholds |
| `initial-ingest.ps1` | first upload of a large new tree listed in `IngestSources` (days, beyond the task's 20 h limit), in parallel to the normal runs; on success a marker makes it an ordinary entry of `Sources`. Idempotent, resumes from the repository index |
| `power-guard.ps1` | keeps the machine awake during a run and stops restic when it goes to standby anyway (see *Standby guard* above) |
| `restic-excludes.txt` | what stays out (see *Decisions*) |
| `install-backup-task.ps1` | registers the elevated scheduled task (idempotent). Starts pwsh windowless through `ai-toolbox/tools/run-hidden` (sibling checkout, `-ToolboxPath` overrides) — `-WindowStyle Hidden` alone flashes a console window on every run |
| `backup-status.ps1` | task/process/log status, latch state, repository size and upload rate measured on the box (restic logs no progress when not on a terminal). `-Audit` replays the tripwire over the whole snapshot history |
| `test-vss-loss.ps1` | tests the "shadow copy deleted mid-run" guard against canned and real restic output; runs offline |
| `test-retention-lock.ps1` | tests the "repository locked, retention waits" decision, including the staleness bound; runs offline |

## Ransomware tripwire

A backup that faithfully mirrors an encryption attack is worth very little. After every run the pipeline judges each fresh snapshot against its own chain, using the summary restic stores inside the snapshot — no extra bookkeeping. Four independent legs, each of which alone raises the alarm:

| Leg | Catches | `C:\` | `D:\Meine Ablage` |
| --- | --- | --- | --- |
| changed / files | in-place encryption | 3 % | 1 % |
| new / files | rename encryption (`foo.docx` → `foo.docx.locked`) | 15 % | 10 % |
| shrink vs. previous snapshot | mass deletion, and the other half of rename encryption | 10 % | 2 % |
| changed summed over 24 h | slow burn that stays under the per-run limits | 8 % | 3 % |

**Changed and new are judged separately, and that separation is the design.** Ransomware *replaces* existing files; a bulk import *adds* files. A single combined rate throws the distinction away — measured, it turns a 60'000-photo import into a false alarm while an in-place encryption of 300'000 files lands on the same side of the threshold. Upload volume and compression ratio appear as hints in the message but never trigger on their own: the entirely legitimate first `D:` snapshot had a compression ratio of 1.05, exactly the value a naive "incompressible means encrypted" rule fires on.

Thresholds are static rather than a rolling baseline, because a rolling baseline can be poisoned — malware ramping up slowly over twenty snapshots trains its own normal. They are shares, not counts, because the two chains differ by a factor of ~500 in file count. The values above sit 3–300× above everything measured in the first 36 snapshots.

**On alarm the tripwire latches.** Backups keep running — a snapshot too many costs nothing — but `forget`, `prune` and `check` stay disabled, and the toast says so on every subsequent run. Without the latch the next run six hours later would see a perfectly normal rate (the files are encrypted by then, so they count as *unmodified*) and would resume aging out the last clean snapshots while nobody is watching. Release it deliberately, after you know what happened:

```powershell
.\backup\run-backup.ps1 -ClearAnomaly
```

**Changing `restic-excludes.txt` trips the shrink leg**, and that is correct rather than a bug: files leaving the backup look exactly like files being deleted. The first run after an exclude change will therefore alarm once. Check that the numbers match what you excluded, then release the latch. On 2026-09-12 the shape patterns dropped the C: chain from 763'402 to 574'309 files and the alarm read `corpus shrank 24.77%` — expected, and a useful confirmation that the detector works on real data.

**A lost shadow copy is not ransomware, and the pipeline now says which it is.** Windows deletes the oldest shadow copy of a volume when a new one would push that volume over its shadow-storage limit, and it does not care that restic is reading from that one. Every directory restic has not reached yet then fails to open, its whole subtree drops out silently, and restic still saves the snapshot and exits 3 — "some source files could not be read". On 2026-11-05 an MSI installing the Visual C++ 2022 redistributables created a restore point at 20:24:41, which evicted restic's snapshot taken at 20:19, and the C: run stored 61'885 of 351'625 files while the toast said done. The tripwire caught it as `corpus shrank 82.40%`, and the following run as `290'105 new files` — correct, but it reads like an attack. The per-source loop therefore checks the errors that name the shadow-copy device (`HarddiskVolumeShadowCopy`, threshold `VssLossErrorLimit`, or a conclusive `VSS_E_OBJECT_NOT_FOUND` when releasing it), **removes the truncated snapshot** so nobody restores from it, and retries the source once with a fresh shadow copy. Only if that attempt is lost too does the run report `backup FAILED: shadow copy lost twice`. The cause was the limit, and it was measurably tight: C: allowed 10 GB of shadow storage with 6.53 GB already in use, so restic's snapshot plus one restore point did not fit. **Raised to 60 GB on 2026-11-07** (3 % of the volume, against 646 GB free) — `volsnap` event 33, "oldest shadow copy deleted", had fired 13 times in the preceding 60 days, every two to three days, and hit a running restic exactly once. Reading the limit already needs an elevated console, so neither `vssadmin` nor `Win32_ShadowStorage` answers from the backup's own session:

```powershell
vssadmin list shadowstorage
vssadmin resize shadowstorage /for=C: /on=C: /maxsize=60GB
```

`test-vss-loss.ps1` covers the detector and the retry loop, including the real output of the 2026-11-05 run; it touches neither restic nor the repository.

After changing a threshold, run `.\backup\backup-status.ps1 -Audit`. It replays the detector over every snapshot in the repository and prints the four rates plus a verdict per snapshot. A calibrated detector is silent on the entire history — if it is not, the thresholds are wrong, and you find out before arming it rather than at 03:00 on a Sunday.

Logs: `%LOCALAPPDATA%\drive-sync\logs\backup-<yyyyMMdd>.log`. restic cache: `%LOCALAPPDATA%\drive-sync\restic-cache`. Each run ends with a Windows toast (sender "DriveSync Backup", via `ai-toolbox/tools/notify`): restic's "Added to the repository" / "processed" lines on success, the failing step on error; a missing toolbox checkout only silences the toasts.

## One-time setup

The order matters: the SSH key must exist before the box is created, because the Hetzner Console only accepts a key in the creation form.

1. **Key** — a dedicated ed25519 key with passphrase, nothing else uses it:

   ```powershell
   ssh-keygen -t ed25519 -a 100 -C "hetzner-storagebox" -f "$env:USERPROFILE\.ssh\openssh\hetzner_sb"
   icacls "$env:USERPROFILE\.ssh\openssh\hetzner_sb" /inheritance:r /grant:r "$($env:USERNAME):R"
   Get-Content "$env:USERPROFILE\.ssh\openssh\hetzner_sb.pub" | Set-Clipboard
   ```

2. **Box** — [console.hetzner.cloud](https://console.hetzner.cloud) → Storage Boxes → Create: location (rescale never changes it), type (BX21 = 5 TB), paste the public key, set a strong password anyway (a key does not disable password login), enable **SSH-Support** (port 23) and **External reachability**, leave SMB and WebDAV off.

3. **Host keys** — fetch, compare the ED25519 fingerprint with the one shown in the Console, then trust:

   ```powershell
   $ms = "$env:USERPROFILE\scoop\apps\openssh\current"
   & "$ms\ssh-keyscan.exe" -p 23 uXXXXXX.your-storagebox.de | Out-File "$env:TEMP\sb.txt" -Encoding ascii
   & "$ms\ssh-keygen.exe" -lf "$env:TEMP\sb.txt"
   Get-Content "$env:TEMP\sb.txt" | Where-Object { $_ -match 'ssh-ed25519' } | Add-Content "$env:USERPROFILE\.ssh\known_hosts"
   ```

4. **ssh config** — append to `~/.ssh/config`:

   ```
   Host storagebox
       HostName uXXXXXX.your-storagebox.de
       User uXXXXXX
       Port 23
       IdentityFile ~/.ssh/openssh/hetzner_sb
       IdentitiesOnly yes
       KexAlgorithms sntrup761x25519-sha512@openssh.com
       HostKeyAlgorithms ssh-ed25519
   ```

5. **Agent** — load the key into the Windows `ssh-agent` service (it persists across reboots). Use the Microsoft build of `ssh-add`; the MSYS one from `git-with-openssh` cannot reach the service:

   ```powershell
   Set-Service ssh-agent -StartupType Automatic; Start-Service ssh-agent
   & "$env:USERPROFILE\scoop\apps\openssh\current\ssh-add.exe" "$env:USERPROFILE\.ssh\openssh\hetzner_sb"
   ```

6. **Repository password** — 32 random bytes, readable only by you. Put it into the password manager **before** the first backup: a lost password means a lost backup, restic cannot recover it.

   ```powershell
   New-Item -ItemType Directory -Force "$env:LOCALAPPDATA\restic" | Out-Null
   $b = New-Object byte[] 32; [Security.Cryptography.RandomNumberGenerator]::Fill($b)
   [IO.File]::WriteAllText("$env:LOCALAPPDATA\restic\storagebox-password.txt", [Convert]::ToBase64String($b))
   icacls "$env:LOCALAPPDATA\restic\storagebox-password.txt" /inheritance:r /grant:r "$($env:USERNAME):R"
   ```

7. **Initialise and test**

   ```powershell
   scoop install restic
   $env:RESTIC_REPOSITORY = "sftp:storagebox:/home/restic"
   $env:RESTIC_PASSWORD_FILE = "$env:LOCALAPPDATA\restic\storagebox-password.txt"
   $o = "sftp.command=C:/Users/<you>/scoop/apps/openssh/current/ssh.exe storagebox -s sftp"
   restic init -o $o
   .\run-backup.ps1 -DryRun
   ```

8. **Task** — from an elevated PowerShell (the task needs *Run with highest privileges* for VSS):

   ```powershell
   .\install-backup-task.ps1
   ```

   The start boundary is today 05:00, which is already in the past when you register during the day, so the task starts immediately — that is the initial run. Expect it to take days over a home uplink; a run cut off by the 20 h limit resumes from the repository index at the next slot without re-uploading finished chunks.

## Daily use

All `restic` calls need the pinned ssh command. Define it once per shell:

```powershell
$env:RESTIC_REPOSITORY = "sftp:storagebox:/home/restic"
$env:RESTIC_PASSWORD_FILE = "$env:LOCALAPPDATA\restic\storagebox-password.txt"
$o = "sftp.command=C:/Users/<you>/scoop/apps/openssh/current/ssh.exe storagebox -s sftp"
```

| Task | Command |
| --- | --- |
| list snapshots | `restic snapshots -o $o --compact` |
| what changed between two | `restic diff <id1> <id2> -o $o` |
| browse a snapshot | `restic ls latest -o $o "/D/Meine Ablage/Develop"` |
| restore one folder | `restic restore latest -o $o --target "D:\restore" --include "/D/Meine Ablage/Develop/danielfrey63/drive-sync"` |
| restore a file as it was last Tuesday | pick the snapshot id from `restic snapshots -o $o --compact`, then `restic restore <id> -o $o --target "D:\restore" --include "/C/Users/<you>/Documents/x.docx"` |
| find a file across snapshots | `restic find -o $o "*.kdbx"` |
| space used / dedup ratio | `restic stats -o $o --mode raw-data` |
| manual run now | `.\run-backup.ps1` (elevated for VSS) |
| tripwire state and thresholds | `.\backup-status.ps1` / `.\backup-status.ps1 -Audit` |
| release the tripwire latch | `.\run-backup.ps1 -ClearAnomaly` |
| tail the log | `Get-Content "$env:LOCALAPPDATA\drive-sync\logs\backup-$(Get-Date -Format yyyyMMdd).log" -Tail 20` |

Paths inside the repository are written `/C/Users/...` and `/D/Meine Ablage/...` — drive letters become the first path component, backslashes become slashes. Restoring a full snapshot recreates that layout under `--target` (`D:\restore\C\Users\...`); the one harmless error you will see is a failed timestamp on the read-only `Users` directory. `restic mount` does not exist on Windows (no FUSE) — use `ls`, `find`, `dump` and `restore --include` instead.

Step-by-step recovery scenarios — lost file, dead disk, new machine, ransomware, and a **planned laptop handover** with two machines sharing one repository — are in [RESTORE.md](RESTORE.md), together with two drills worth running: the quarterly **restore drill** (fifteen minutes on this machine) and the **secrets drill**, which repeats the first steps of a total loss from a second machine with nothing but the password manager. The secrets drill has commands for both Linux and Windows; on Windows note that the bundled `System32` `ssh.exe` cannot negotiate the post-quantum key exchange this setup requires.

## Decisions

- **C: without OS and programs.** restic produces files, not a bootable image. Reinstall Windows, reinstall tools with scoop, restore the data — that is the realistic recovery path, so `C:\Windows`, `Program Files*`, `scoop\apps` and `scoop\cache` stay out; `scoop\persist` (application data) stays in.
- **D: only `Meine Ablage`.** `_trash-*`, `drive-sync-quarantine-*` and `tmp` are parking lots for discarded material.
- **`.git`, `.claude` and `.env` stay in**, unlike in the sync filters: unpushed commits are exactly what a backup is for, and the repository is encrypted and only readable locally. Package caches, build outputs, `node_modules`, `.venv`, `.metadata`, `CVS`, `.svn` stay out.
- **Docker/WSL images, browser caches, `Temp`, IDE caches** stay out — volatile, locked, reproducible.
- **iCloud Photos** stay out: 34'075 dehydrated placeholders whose content lives at Apple only (the provider is not running on this machine). Excluding them keeps the log readable; the error summary at the end of each log lists whatever else could not be read, grouped by cause.
- **No Hetzner API token on this machine.** An automatic Storage Box snapshot on alarm was considered and rejected: it needs a write-capable token on the very machine that is compromised in that scenario, and Hetzner tokens are project-wide, so the same token could delete snapshots. The daily auto-snapshots (20 retained, ~3 weeks) cover the same window without that attack surface; the alarm toast tells you to take a manual one.
- **Exclude-file syntax:** a literal `$` must be written `$$` (restic expands environment variables), comments only on their own line, `*` does not cross a path separator, `**` does.

## Why these tools

| Considered | Verdict |
| --- | --- |
| `rclone sync` + `crypt` | encrypted, but a mirror: no snapshots, no chunk deduplication, no VSS; `--backup-dir` versions whole files |
| Borg | the reference for this design, but no native Windows build and no NTFS/VSS support |
| Kopia | equivalent feature set with a GUI; restic chosen as the older, more conservative project |
| restic over `rclone serve restic` | not needed — the SFTP backend reaches the box directly, and rclone's Go SSH does not support the box's PQ key exchange (`sntrup761`) anyway |

## Troubleshooting

- **`Could not open a connection to your authentication agent`** — the `ssh`/`ssh-add` in `PATH` is the MSYS build from `git-with-openssh`; it talks to Cygwin sockets, not to the Windows service. Use `scoop\apps\openssh\current\*.exe`.
- **`exec: "C:": executable file not found`** — `sftp.command` was given with backslashes; restic splits it shell-style. Use forward slashes.
- **`Unable to negotiate ... no matching key exchange method`** — you are on port 22, or the box was moved to a host without `sntrup761`. Check with `ssh -vv storagebox 2>&1 | Select-String "kex: algorithm"`.
- **`Permission denied ()` on port 23** although the key is right — SSH-Support is disabled in the Console.
- **`backup finished with unreadable files (rc=3)`** — look at the error summary at the end of the log. *access denied* and *locked file* mean the run was not elevated; *cloud placeholder* means dehydrated OneDrive/iCloud files.
- **`Backup postponed`** — the box did not answer on TCP, so the machine was asleep or off the network. Nothing to do; the next slot continues. The log line carries the streak, and four in a row turn into a failure. In the log this looks like `ssh command exited: exit status 255` on the lock operations, often together with `failed to delete VSS snapshot: VSS error: async operation pending` — that orphan is released by Windows, `vssadmin list shadows` only shows the persistent `ClientAccessibleWriters` restore points.
- **`backup FAILED: shadow copy lost twice`** — Windows deleted restic's shadow copy mid-run, twice in a row, so that source has no usable snapshot from this run. The truncated ones were removed automatically. Nothing to do: the next slot retries. If it keeps happening, raise the volume's shadow-storage limit (see the tripwire section) and check what else is creating restore points at that hour (`Get-WinEvent -FilterHashtable @{LogName='Application'; ProviderName='System Restore'}`).
- **`forget postponed: …` in the log, no toast** — another restic holds the repository (the other machine, or a long initial ingest here). Nothing to do; the next slot retries, and `backup-status.ps1` names the blocking PID. Only `forget FAILED: no retention for N days` needs you: nothing is holding the lock, so it is a leftover from a crashed run — `restic unlock -o $o`, then the next run thins out normally.
- **`!! BACKUP ANOMALY - maintenance halted`** — the tripwire fired; the toast and the log name the leg and the numbers. If you know the cause (a large import, a bulk delete, a reorg), release with `.\run-backup.ps1 -ClearAnomaly`. If you do not, treat it as [scenario 5](RESTORE.md#5-ransomware) and cut the machine off the network first. Backups continue either way; only `forget`/`prune`/`check` are paused.
- **Repository locked after a crash** — `restic unlock -o $o` (only when no other restic is running; check the task).
- **`another backup is running`** in the log although none is — stale lock with a dead PID is taken over automatically; if the PID is alive, wait.
