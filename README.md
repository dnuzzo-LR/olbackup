# olbackup

On-line backup of users' home directories for the netFLEX environment.

Each user keeps a directory of material they want protected at
`~/online_backup`. These scripts run periodically from cron, pull every user's
`~/online_backup` to a central backup tree, and retain dated copies so a file
can be recovered after an accidental change or deletion.

## Deployment

- **Host:** `unique4`
- **Runs as:** `root`, from `root`'s crontab
- **Installed at:** `/home/backup/bin/olbackup.sh` (and `/home/backup/bin/olbackup-snapshot.sh`)
- **Backup tree:** `/export/home/ONLINE_BACKUP/<user>/...` (local to `unique4`)
- **Config:** `/home/backup/etc/olbackup.rc`
- **Logs:** `/home/backup/var/logs/<YYYY-Mon>-olbackup.log` (one file per month)

> **Environment assumption:** every user's home directory under `/home` is an
> **NFS automount**. The scripts cannot glob `/home/*` to discover users (unmounted
> automounts are not visible until accessed by name), so the set of users to back
> up is listed explicitly in the rc file. Touching `/home/<user>` is what triggers
> the automounter to mount that home.

## Files

| File | Purpose |
|------|---------|
| `olbackup.sh` | Original production script (v1.14). Backs up files modified in the last 24h into per-day directories via rsync. |
| `olbackup-snapshot.sh` | Rewrite (v2.0) using rsync `--link-dest` hardlinked full snapshots. Fixes the issues documented in `KNOWN_ISSUES.md`. |
| `KNOWN_ISSUES.md` | Review of `olbackup.sh` with a table mapping each issue to its fix in the v2 script. |

`olbackup.rc` is **not** stored in this repo (it is site/host state under
`/home/backup/etc`). It defines a single shell variable:

```sh
users="fts massa jeff mfc bmead mfa dan ..."   # space-separated usernames
```

## Usage

Both scripts take an optional `clean` argument; with no argument they run a
backup pass.

```sh
olbackup.sh            # back up each user's ~/online_backup
olbackup.sh clean      # prune old backups / reclaim space
```

### Cron

Typical root crontab on `unique4` (adjust times to taste): a nightly backup and
a weekly cleanup.

```cron
# m  h  dom mon dow  command
  30 1  *   *   *    /home/backup/bin/olbackup.sh
  15 3  *   *   0    /home/backup/bin/olbackup.sh clean
```

Output is redirected by the script itself to the monthly log file. The v2 script
additionally emits WARNING/ERROR lines to its original stderr so cron will email
them; the original v1 script does not (see `KNOWN_ISSUES.md` #3).

## How it works

### `olbackup.sh` (v1.14, current production)

1. Redirects all output to the monthly log.
2. Sources `olbackup.rc` for `$users`.
3. For each user with a `~/online_backup` directory, builds a list of files
   modified in the last 24 hours (excluding build artifacts — `*.o`, `*.class`,
   `*.so`, editor temp files, certain build output dirs) and rsyncs them into
   `/export/home/ONLINE_BACKUP/<user>/online_backup/<Mon-DD>/`.
4. `clean` mode deletes backed-up files older than 200 days and removes empty
   directories.

Known limitations are catalogued in `KNOWN_ISSUES.md`.

### `olbackup-snapshot.sh` (v2.0)

A full-mirror, hardlinked-snapshot rewrite:

- Each run mirrors the **entire** `~/online_backup` into
  `/export/home/ONLINE_BACKUP/<user>/<YYYY-MM-DD>/`, hardlinked (`--link-dest`)
  against that user's newest previous snapshot — unchanged files cost ~0 bytes.
- Excludes are rsync filter rules; symlinks are not followed by default
  (`FOLLOW_SYMLINKS=1` to opt in).
- `clean` prunes whole snapshot directories older than `RETAIN_DAYS` (default
  200) with `rm -rf`.
- A `mkdir` lock prevents overlapping runs; failures are reported to cron and the
  script exits non-zero.

Key paths and tunables are environment-overridable at the top of the script
(`BACKUP_ROOT`, `HOME_BASE`, `SUBDIR`, `RC`, `LOGDIR`, `RUNDIR`, `RETAIN_DAYS`,
`FOLLOW_SYMLINKS`, `RSYNC`).

**Caveats of the snapshot model:** rsync scans the full tree each run (more NFS
I/O than the v1 `-mtime -1` selection), and many hardlinked snapshots can exhaust
**inodes** before disk space — monitor `df -i` on the backup filesystem.

## Restoring a file

Browse the dated snapshot directories under
`/export/home/ONLINE_BACKUP/<user>/` and copy the wanted file back. With the v2
script each dated directory is a complete point-in-time copy of the user's
`~/online_backup`; with v1 a dated directory contains only the files that changed
that day, so you may need to look across several dates.

## Related

- `KNOWN_ISSUES.md` — bugs and limitations in `olbackup.sh` and how v2 resolves them.
- Alternatives worth considering instead of maintaining this in-house:
  `rsnapshot` (closest drop-in), `BackupPC` (central multi-host, cross-user
  dedup, web UI), or `BorgBackup`/`restic` (deduplicating repositories).
