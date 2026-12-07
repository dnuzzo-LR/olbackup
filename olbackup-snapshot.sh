#!/bin/ksh
# On-line backup for home directories - snapshot/link-dest rewrite
# @(#)olbackup-snapshot.sh	2.0
#
# Rewrite of olbackup.sh (1.14) using rsync --link-dest hardlinked snapshots.
#
# DESIGN DECISIONS (vs. the original olbackup.sh):
#
#   * FULL MIRROR, not "files touched in the last 24h".
#     Each run makes dest/<user>/<YYYY-MM-DD>/ a COMPLETE mirror of the user's
#     ~/online_backup, hardlinked (--link-dest) against the most recent previous
#     snapshot. Unchanged files cost ~0 bytes. This fixes the catch-up gap
#     (old issue #4): a delayed/missed run no longer loses files, and every
#     dated dir is a complete, restore-from-one-place snapshot rather than a
#     sparse set of recently-changed files. Cost: rsync stats the whole tree
#     each run (more I/O than find -mtime -1); acceptable for the dedup win.
#
#   * EXCLUDES are rsync filter rules (was a find | grep -v | sed pipeline).
#     This also removes the fragile `sed "s#src#.#"` path rewrite (issue #6).
#
#   * SYMLINKS are backed up as symlinks (NOT followed) by default. Following
#     links across NFS automounts (original -follow) risks mounting/descending
#     remote trees and hangs (issue #5). Set FOLLOW_SYMLINKS=1 to restore -L.
#
#   * RETENTION prunes whole snapshot directories older than $RETAIN_DAYS with
#     `rm -rf` (hardlink content is freed when the last link goes). Replaces the
#     per-file -mtime +200 delete and the top-down rmdir that never cleaned
#     nested empties (issue #1).
#
#   * ALERTING: stdout/stderr go to the monthly log, but WARNING/ERROR lines are
#     ALSO written to the original stderr (fd 4) so cron emails them. The script
#     exits non-zero if any user failed. The original saved fd 3/4 and never used
#     them, so cron got nothing even on failure (issue #3).
#
#   * A LOCK (atomic mkdir) prevents overlapping cron runs (issue #11).
#
#   * AUTOMOUNT handling distinguishes "home unreachable" (WARN + error, likely a
#     failed mount) from "user has no online_backup dir" (normal skip), instead
#     of silently continue-ing in both cases (issue #2). Note: a hard automount
#     failure can still make /home/<user> itself look absent -- we cannot fully
#     disambiguate, but such a user is now WARNed, not silently dropped.
#
#   * The user list is de-duplicated (the rc file lists "mfa" twice, issue #9).
#
#   * All expansions are quoted (issue #7); rsync is located via PATH/$RSYNC with
#     a hard-fail check instead of a hardcoded /bin/rsync (issue #8).

set -u

# -------- configuration ----------------------------------------------------
BACKUP_ROOT=${BACKUP_ROOT:-/export/home/ONLINE_BACKUP}
HOME_BASE=${HOME_BASE:-/home}                 # where automounted homes live
SUBDIR=${SUBDIR:-online_backup}               # per-user dir to back up
RC=${RC:-/home/backup/etc/olbackup.rc}        # provides $users
LOGDIR=${LOGDIR:-/home/backup/var/logs}
RUNDIR=${RUNDIR:-/home/backup/var/run}
LOCKDIR="${RUNDIR}/olbackup.lock"
RETAIN_DAYS=${RETAIN_DAYS:-200}
FOLLOW_SYMLINKS=${FOLLOW_SYMLINKS:-0}         # 1 = add rsync -L (follow links)
RSYNC=${RSYNC:-rsync}

# File patterns to skip (mirror of the original grep -v list).
set -A EXCLUDES \
	--exclude '*.o'  --exclude '*.a' \
	--exclude '*.class' \
	--exclude '*.mo' --exclude '*.ms' --exclude '*.ml' \
	--exclude '*~' \
	--exclude '*.so' --exclude '*.sl' \
	--exclude '.#*' \
	--exclude '**/3b2/bin/' \
	--exclude '**/snmp/obj/' \
	--exclude '**/3b2/mpas_bin/' \
	--exclude '**/gui/web/bin/'

# -------- helpers ----------------------------------------------------------
stamp()  { date '+%Y-%m-%d'; }
now()    { date '+%D %T'; }
log()    { print -r -- "$(now): $*"; }                 # -> log file only
warn()   { m="$(now): WARNING: $*"; print -r -- "$m"; print -r -- "$m" >&4; }
err()    { m="$(now): ERROR: $*";   print -r -- "$m"; print -r -- "$m" >&4; errors=$((errors + 1)); }

errors=0

# -------- preflight (before log redirect, so failures reach cron) ----------
if ! command -v "$RSYNC" >/dev/null 2>&1; then
	print -r -- "olbackup: rsync not found (RSYNC=$RSYNC)" >&2
	exit 1
fi

mkdir -p "$LOGDIR" "$RUNDIR" 2>/dev/null || {
	print -r -- "olbackup: cannot create $LOGDIR / $RUNDIR" >&2
	exit 1
}

# Single-run lock (atomic mkdir). Message goes to cron's stderr.
if ! mkdir "$LOCKDIR" 2>/dev/null; then
	print -r -- "olbackup: another run is active ($LOCKDIR); exiting" >&2
	exit 0
fi
trap 'rmdir "$LOCKDIR" 2>/dev/null' EXIT INT TERM
print -r -- "$$" > "${LOCKDIR}/pid" 2>/dev/null

# Redirect everything to the monthly log; keep originals on fd 3/4 for alerts.
LOGFILE="${LOGDIR}/$(date '+%Y-%b')-olbackup.log"
exec 3>&1 4>&2 >>"$LOGFILE" 2>&1

# -------- clean / retention mode -------------------------------------------
if [ $# -gt 0 ] && [ "$1" = "clean" ]; then
	log "Start clean (prune snapshots older than ${RETAIN_DAYS} days)"

	# Remove whole snapshot dirs (BACKUP_ROOT/<user>/<date>) past retention.
	find "$BACKUP_ROOT" -mindepth 2 -maxdepth 2 -type d -mtime +"$RETAIN_DAYS" \
		-print -exec rm -rf {} + 2>/dev/null

	# Tidy any now-empty per-user dirs (bottom-up).
	find "$BACKUP_ROOT" -mindepth 1 -depth -type d -empty \
		-exec rmdir {} \; 2>/dev/null

	du -sh "$BACKUP_ROOT" 2>/dev/null | sed "s#^#$(now):  #"
	log "All Cleaned Up"
	exit 0
fi

# -------- backup mode ------------------------------------------------------
log "Start"

if [ ! -r "$RC" ]; then
	err "config $RC not readable; nothing to do"
	exit 1
fi
# shellcheck disable=SC1090
. "$RC"

: "${users:?no \$users defined in $RC}"

# De-duplicate the user list (rc lists some users more than once).
users=$(print -r -- $users | tr ' \t' '\n\n' | grep -v '^$' | sort -u)

today=$(stamp)
total=0

for user in $users; do
	home="${HOME_BASE}/${user}"
	source="${home}/${SUBDIR}"
	user_root="${BACKUP_ROOT}/${user}"
	dest="${user_root}/${today}"

	# Distinguish an unreachable home (likely a failed automount) from a user
	# who simply has no online_backup directory.
	if [ ! -d "$home" ]; then
		warn "home ${home} unavailable (automount failure?); skipping ${user}"
		continue
	fi
	if [ ! -d "$source" ]; then
		log "no ${SUBDIR} for ${user}; skipping"
		continue
	fi

	# Newest existing snapshot for this user (excluding today's) = link-dest.
	link_dest=""
	for d in $(ls -1d "${user_root}"/*/ 2>/dev/null | sort -r); do
		b=${d%/}; b=${b##*/}
		[ "$b" = "$today" ] && continue
		link_dest=${d%/}
		break
	done

	mkdir -p "$dest"

	set -A rs -a --delete --numeric-ids --stats "${EXCLUDES[@]}"
	[ "$FOLLOW_SYMLINKS" = "1" ] && set -A rs "${rs[@]}" -L
	[ -n "$link_dest" ] && set -A rs "${rs[@]}" --link-dest="$link_dest"

	out=$("$RSYNC" "${rs[@]}" "${source}/" "${dest}/" 2>&1)
	rc=$?

	if [ $rc -ne 0 ]; then
		err "rsync for ${user} exited ${rc}: $(print -r -- "$out" | tail -3)"
		continue
	fi

	# Pull the transferred-file count out of --stats for the summary.
	cnt=$(print -r -- "$out" | grep -i 'files transferred' | grep -o '[0-9][0-9]*' | tail -1)
	[ -z "$cnt" ] && cnt=0
	total=$((total + cnt))
done

printf "%s:%5d file(s) transferred across %d user(s)\n" \
	"$(now)" "$total" "$(print -r -- "$users" | grep -c .)"

if [ "$errors" -gt 0 ]; then
	warn "completed with ${errors} error(s) -- see ${LOGFILE}"
	exit 1
fi

log "Done"
exit 0
