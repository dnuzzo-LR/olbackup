# Known Issues — olbackup.sh

Analysis of `olbackup.sh` (v1.14), an on-line backup script for home directories
that runs out of cron and assumes every user's home directory is an NFS automount.

Line references are to `olbackup.sh` as committed alongside this file.

> **Status:** A rewrite, `olbackup-snapshot.sh` (v2.0), addresses most of these
> using rsync `--link-dest` hardlinked snapshots. The **Fixed in v2** column
> below tracks which items it resolves. `olbackup.sh` itself is left unchanged.

## Summary

| # | Issue | Fixed in v2? |
|---|-------|--------------|
| 1 | Incomplete empty-dir cleanup (`rmdir` without `-depth`) | Yes — retention `rm -rf`s whole snapshots; empty sweep uses `-depth` |
| 2 | Silent skip of unavailable automounts | Yes — unreachable home warns + errors; missing subdir is a normal skip |
| 3 | No alerting path (cron gets no output) | Yes — WARN/ERROR go to fd 4 (cron mail); non-zero exit on failure |
| 4 | `-mtime -1` has no catch-up window | Yes — full mirror every run, no mtime selection |
| 5 | `-follow` across automounts is risky | Yes — symlinks not followed by default (`FOLLOW_SYMLINKS=1` to opt in) |
| 6 | `sed "s#..#.#"` leaves absolute paths | Yes — removed; rsync `--exclude` replaces find\|grep\|sed |
| 7 | Unquoted expansions | Yes — all quoted, `set -u` |
| 8 | Hardcoded binary paths | Yes — located via PATH/`$RSYNC` with hard-fail check |
| 9 | Duplicate user in `olbackup.rc` | Yes — user list de-duplicated (`sort -u`) in-script |
| 10 | `before`/`after` "New File(s)" metric unreliable | Yes — count taken from rsync `--stats` |
| 11 | No run-lock | Yes — atomic `mkdir` lock + trap cleanup |
| 12 | Pointless `touch` | Yes — removed |
| Design | Daily full re-copy, no dedup | Yes — `--link-dest` hardlinks unchanged files |

New caveats introduced by the v2 snapshot model: rsync scans the full tree each
run (more NFS I/O than `-mtime -1`), and hardlink snapshots can exhaust inodes
before disk space (watch `df -i`).

## Correctness / behavioral bugs

### 1. Empty-directory cleanup is incomplete — `rmdir` without `-depth` (line 13)

```sh
find /export/home/ONLINE_BACKUP -type d -exec rmdir {} \; >/dev/null 2>&1
```

`find` visits directories top-down by default, so it tries to `rmdir` a parent
before its children. A directory whose only contents are (now-removable) empty
subdirectories is not removed in a single pass. With the daily dated-directory
scheme (`${today}`, line 102), empty `Mon-DD` dirs and their parents accumulate.

**Fix:** `find ... -depth -type d -exec rmdir {} \;` (bottom-up).

### 2. Silent skip of unavailable automounts (lines 88-90)

```sh
if [ ! -d /home/$user/online_backup ] ; then
    continue
fi
```

The `-d` test is what triggers the automounter to mount `/home/$user`. If that
mount fails or times out (home server briefly down, stale map entry, slow NFS),
the test returns false and the user is silently `continue`d — no backup, no
error, no log line. A user can go unbacked-up for weeks with nothing flagging
it, and this is indistinguishable from "user legitimately has no `online_backup`
directory."

**Fix:** log the skip, and distinguish "mount/stat failed" from "dir genuinely
absent."

### 3. No alerting path — cron gets no output (line 5)

```sh
exec 3>&1 4>&2 >>"/home/backup/var/logs/`date '+%Y-%b'`-olbackup.log" 2>&1
```

This saves the original stdout/stderr to fds 3 and 4, but nothing in the script
ever writes to fd 3 or 4. All output (including errors) goes to the log file, so
cron captures empty output and never emails anything, even on failure. Combined
with #2, failures are invisible. Either the fd 3/4 save is dead leftover code, or
the intent was to emit a summary/errors to cron via `>&3`/`>&4` and that was
never finished.

### 4. `-mtime -1` has no catch-up window (line 36)

`makefilelist` only selects files modified in the last 24 hours. If a cron run
is missed or delayed past 24h (host down, prior run still running, DST), files
modified in the gap are never backed up — there is no incremental state, so
missed windows are lost permanently.

## Robustness / automount-specific

### 5. `-follow` across automounts is risky (line 36)

```sh
find ${1} -follow -type f -mtime -1 -print 2>/dev/null
```

`-follow` dereferences symlinks. With every home an automount, a symlink inside
a user's `online_backup` pointing at another automounted/remote tree will
(a) trigger additional mounts and (b) make `find` descend into arbitrarily large
or remote trees — potentially hanging on a down server or backing up far more
than intended. The `2>/dev/null` also hides symlink-loop and NFS errors.

**Fix:** prefer not following symlinks (back up the link itself), or scope the
follow.

### 6. `sed "s#${1}#.#"` leaves absolute paths for out-of-tree results (line 47)

The sed only rewrites paths that begin with `${source}`. Any `find -follow`
result that resolves outside the source root is not rewritten to `./…`, so an
absolute path lands in `${filelist}`, and rsync `--files-from` (relative to
`${source}`) mishandles it. Also `${1}` is used as a `sed` regex, not a literal —
fine for these clean paths, but fragile.

### 7. Unquoted expansions throughout (lines 36, 88, 92-95, 102-106)

`${source}`, `${target}`, `${1}`, `/home/$user/...` are unquoted. Safe only
because usernames/paths have no spaces today. Quoting is cheap insurance.

### 8. Hardcoded binary paths (lines 26-27)

`GREP=/usr/bin/grep`, `R=/bin/rsync`. On RHEL 7+ `/bin` → `/usr/bin` so
`/bin/rsync` resolves, but if rsync is not installed at that path the loop fails
silently per-user (rsync errors go to the log only, see #3). A `command -v`
check at startup with a hard fail would be safer for a cron job.

## Config / minor

### 9. Duplicate user in `olbackup.rc`

`mfa` appears on both line 1 and line 3 of the rc file. That user is processed
twice (wasted work + double-counted in `total`).

### 10. `before`/`after` "New File(s)" metric is unreliable on re-runs (lines 58, 113-114)

Because each run writes into a fresh dated dir, `new = after - before` ≈ `total`
on the first daily run, but a second same-day run overwrites in place (file count
unchanged) so `new` ≈ 0 while `total` still counts everything. The two numbers
diverge; `new` is not a stable measure.

### 11. No run-lock

`filelist=/tmp/rsynclist.${$}` (line 54) correctly uses the PID so concurrent
runs do not clobber each other's list, but there is no lock preventing a slow run
from overlapping the next cron fire. Overlapping runs write into the same dated
target and muddle the `du`/`find` counts. A `flock`/lockfile would prevent it.

### 12. Pointless `touch` (line 106)

`touch ${target} ${target}/online_backup/${today}` updates directory mtimes, but
cleanup deletes by `-type f -mtime` and only `rmdir`s empty dirs — directory
mtime is never consulted, so this has no effect on retention.

## Design note (not a bug)

Each day creates a full new dated directory and rsync re-copies every changed
file into it with no deduplication. `rsync --link-dest=<yesterday>` would
hardlink unchanged files and cut storage dramatically while keeping the per-day
snapshot view.
