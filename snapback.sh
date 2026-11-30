#!/usr/bin/env bash
#
# snapback.sh - incremental snapshot backups with rsync --link-dest
#
# Each run creates BACKUP_ROOT/YYYY-MM-DD_HHMMSS/ containing all SOURCES
# (stored under their full paths). Files unchanged since the previous
# snapshot are hard links into it, so each snapshot is a full browsable
# copy but only changed files take new space.
#
# Retention keeps the newest snapshot of each of the most recent
# KEEP_DAILY days, KEEP_WEEKLY ISO weeks and KEEP_MONTHLY months that have
# snapshots. The newest snapshot is always kept. Pruning runs only after a
# successful backup.
#
# Usage: snapback.sh [-c CONFIG] [-n] [--check | --prune-only]
#   -c CONFIG     settings file (bash syntax); default /etc/snapback.conf
#   -n            dry run: show what would be transferred and pruned
#   --check       test whether the destination supports hard links,
#                 ownership, ACLs and xattrs, then exit
#   --prune-only  apply retention without taking a snapshot
#
# Requires bash >= 4.4, rsync >= 3.1, util-linux (flock), coreutils.

set -Eeuo pipefail

# ---------------------------------------------------------------------------
# Defaults - override in the config file rather than editing here.
# ---------------------------------------------------------------------------
SOURCES=( /home /etc /usr/local )      # absolute paths
MOUNT_POINT=/mnt/backup                # the NFS mount point
BACKUP_ROOT=/mnt/backup/snapshots      # snapshot directory (on the mount)
REQUIRED_FSTYPE=nfs                    # prefix match (nfs, nfs4); "" = skip
MARKER_FILE=.snapback-target           # must exist in BACKUP_ROOT; "" = skip
EXCLUDE_FILE=/etc/snapback.exclude     # rsync filter patterns; optional
KEEP_DAILY=7
KEEP_WEEKLY=4
KEEP_MONTHLY=12
LOG_FILE=/var/log/snapback.log         # "" = stderr only
LOCK_FILE=/run/lock/snapback.lock      # keep this on a local filesystem
MOUNT_TIMEOUT=15                       # seconds; guards against a hung server
RSYNC_OPTS=( -aH --numeric-ids --relative --delete --delete-excluded --stats )
                                       # add -A to also copy POSIX ACLs
                                       # add -X for extra attributes (if NFS supports it)
RSYNC_EXTRA=()                         # e.g. ( --one-file-system )

# ---------------------------------------------------------------------------
# Arguments and config
# ---------------------------------------------------------------------------
CONFIG=/etc/snapback.conf
CONFIG_GIVEN=0
DRY_RUN=0
MODE=backup

usage() { sed -n '3,/^$/{s/^# \{0,1\}//p}' "$0"; }

while (($#)); do
    case $1 in
        -c)           CONFIG=${2:?-c needs a file}; CONFIG_GIVEN=1; shift 2 ;;
        -n|--dry-run) DRY_RUN=1; shift ;;
        --check)      MODE=check; shift ;;
        --prune-only) MODE=prune; shift ;;
        -h|--help)    usage; exit 0 ;;
        *)            echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
done

if [[ -f $CONFIG ]]; then
    # shellcheck source=/dev/null
    source "$CONFIG"
elif ((CONFIG_GIVEN)); then
    echo "config file not found: $CONFIG" >&2; exit 2
fi
: "${LOG_FILE:=/dev/null}"

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
log() {
    local msg
    msg="$(date '+%F %T') [$$] $*"
    printf '%s\n' "$msg" >&2
    { printf '%s\n' "$msg" >>"$LOG_FILE"; } 2>/dev/null || true
}
die() { log "ERROR: $*"; exit 1; }
trap 'log "ERROR: command failed (line $LINENO): $BASH_COMMAND"' ERR

SNAP_RE='[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{6}'

list_snapshots() {   # completed snapshots, oldest first
    find "$BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d \
         -regextype posix-extended -regex ".*/$SNAP_RE" -printf '%f\n' | sort
}

# ---------------------------------------------------------------------------
# Safety: the NFS share must be mounted, responsive, and the right one.
# /proc/self/mounts is read first because touching a dead hard-mounted NFS
# path can block indefinitely.
# ---------------------------------------------------------------------------
check_mount() {
    local fstype
    fstype=$(awk -v mp="$MOUNT_POINT" '$2 == mp { t = $3 } END { print t }' /proc/self/mounts)
    [[ -n $fstype ]] || die "$MOUNT_POINT is not mounted; not running"
    if [[ -n $REQUIRED_FSTYPE && $fstype != "$REQUIRED_FSTYPE"* ]]; then
        die "$MOUNT_POINT is $fstype, expected $REQUIRED_FSTYPE; not running"
    fi
    timeout -k 5 "$MOUNT_TIMEOUT" stat -t "$BACKUP_ROOT" >/dev/null 2>&1 \
        || die "$BACKUP_ROOT missing or not responding within ${MOUNT_TIMEOUT}s"
    [[ -d $BACKUP_ROOT ]] || die "$BACKUP_ROOT is not a directory"
    if [[ -n $MARKER_FILE && ! -e $BACKUP_ROOT/$MARKER_FILE ]]; then
        die "marker $BACKUP_ROOT/$MARKER_FILE missing (wrong share mounted?)"
    fi
    [[ -w $BACKUP_ROOT ]] || die "$BACKUP_ROOT is not writable"
}

check_sources() {
    local s
    ((${#SOURCES[@]})) || die "SOURCES is empty"
    for s in "${SOURCES[@]}"; do
        [[ $s == /* ]] || die "source must be an absolute path: $s"
        [[ -e $s ]]    || die "source does not exist: $s"
    done
}

# ---------------------------------------------------------------------------
# --check: probe what the destination filesystem supports
# ---------------------------------------------------------------------------

# True if the rsync options include short flag $1 (alone or bundled, e.g.
# -aHX) or long option --$2.
has_rsync_flag() {
    local o
    for o in "${RSYNC_OPTS[@]}" "${RSYNC_EXTRA[@]}"; do
        [[ $o == "--$2" ]] && return 0
        [[ $o == -[!-]* && $o == *"$1"* ]] && return 0
    done
    return 1
}

check_target() {
    local t f fails=0
    t=$(mktemp -d "$BACKUP_ROOT/.check.XXXXXX")
    f=$t/file
    echo test >"$f"
    report() { printf '  %-22s %s\n' "$1" "$2"; }

    echo "Destination: $BACKUP_ROOT"
    if ln "$f" "$t/link" 2>/dev/null; then
        report "hard links" "ok"
    else
        report "hard links" "FAILED - required for --link-dest"; fails=$((fails + 1))
    fi

    if ((EUID == 0)); then
        if chown 54321:54321 "$f" 2>/dev/null && [[ $(stat -c %u "$f") == 54321 ]]; then
            report "ownership" "ok"
        else
            report "ownership" "FAILED - export likely has root_squash"; fails=$((fails + 1))
        fi
    else
        report "ownership" "skipped (not root; run as root to preserve owners)"
    fi

    if ! has_rsync_flag A acls; then
        report "POSIX ACLs (-A)" "not used"
    elif command -v setfacl >/dev/null; then
        if setfacl -m u:54321:r "$f" 2>/dev/null; then
            report "POSIX ACLs (-A)" "ok"
        else
            report "POSIX ACLs (-A)" "FAILED - remove -A from RSYNC_OPTS"; fails=$((fails + 1))
        fi
    else
        report "POSIX ACLs (-A)" "skipped (install the 'acl' package)"
    fi

    if ! has_rsync_flag X xattrs; then
        report "user xattrs (-X)" "not used"
    elif command -v setfattr >/dev/null; then
        if setfattr -n user.snapback -v 1 "$f" 2>/dev/null; then
            report "user xattrs (-X)" "ok"
        else
            report "user xattrs (-X)" "FAILED - remove -X from RSYNC_OPTS"; fails=$((fails + 1))
        fi
    else
        report "user xattrs (-X)" "skipped (install the 'attr' package)"
    fi

    rm -rf -- "$t"
    return $((fails > 0))
}

# ---------------------------------------------------------------------------
# Backup. rsync writes into .in-progress; only a successful run is renamed
# to a timestamped snapshot. An interrupted run is resumed next time.
# ---------------------------------------------------------------------------
do_backup() {
    local stamp work dest latest rc
    local -a link=() excl=() dry=()

    stamp=$(date +%Y-%m-%d_%H%M%S)
    work=$BACKUP_ROOT/.in-progress
    dest=$BACKUP_ROOT/$stamp
    [[ ! -e $dest ]] || die "$dest already exists"

    latest=$(list_snapshots | tail -n 1)
    if [[ -n $latest ]]; then
        link=( --link-dest="$BACKUP_ROOT/$latest" )
        log "starting snapshot $stamp, linking against $latest"
    else
        log "starting snapshot $stamp (no previous snapshot: full copy)"
    fi
    [[ -d $work ]] && log "resuming interrupted snapshot in $work"
    mkdir -p "$work"

    if [[ -n $EXCLUDE_FILE ]]; then
        if [[ -f $EXCLUDE_FILE ]]; then
            excl=( --exclude-from="$EXCLUDE_FILE" )
        else
            log "warning: exclude file $EXCLUDE_FILE not found; nothing excluded"
        fi
    fi
    # Never back up the backup target, even if a source contains it.
    [[ $MOUNT_POINT != / ]] && excl+=( --exclude="$MOUNT_POINT" )
    ((DRY_RUN)) && dry=( --dry-run --itemize-changes )

    rc=0
    rsync "${RSYNC_OPTS[@]}" "${RSYNC_EXTRA[@]}" "${excl[@]}" "${link[@]}" \
          "${dry[@]}" "${SOURCES[@]}" "$work/" > >(tee -a "$LOG_FILE") 2>&1 \
        || rc=$?

    case $rc in
        0)  ;;
        24) log "warning: some files vanished during transfer (rsync rc 24)" ;;
        *)  die "rsync failed (rc $rc); partial snapshot kept in $work and resumed next run" ;;
    esac

    if ((DRY_RUN)); then
        rmdir "$work" 2>/dev/null || true
        log "dry run: snapshot not committed"
        return 0
    fi

    mv -- "$work" "$dest"
    ln -sfn -- "$stamp" "$BACKUP_ROOT/latest"
    log "snapshot $stamp committed"
}

# ---------------------------------------------------------------------------
# Retention
# ---------------------------------------------------------------------------
prune() {
    local -a snaps
    local -A keep=()
    local i n s day week month
    local nd=0 nw=0 nm=0 last_d="" last_w="" last_m=""

    mapfile -t snaps < <(list_snapshots)
    n=${#snaps[@]}
    ((n)) || return 0
    keep[${snaps[n-1]}]=1

    # Walk newest -> oldest; the first snapshot seen in a bucket is its newest.
    for ((i = n - 1; i >= 0; i--)); do
        s=${snaps[i]}
        day=${s:0:10}
        month=${s:0:7}
        week=$(date -d "$day" +%G-W%V)
        if ((nd < KEEP_DAILY)) && [[ $day != "$last_d" ]]; then
            keep[$s]=1; last_d=$day; nd=$((nd + 1))
        fi
        if ((nw < KEEP_WEEKLY)) && [[ $week != "$last_w" ]]; then
            keep[$s]=1; last_w=$week; nw=$((nw + 1))
        fi
        if ((nm < KEEP_MONTHLY)) && [[ $month != "$last_m" ]]; then
            keep[$s]=1; last_m=$month; nm=$((nm + 1))
        fi
    done

    for s in "${snaps[@]}"; do
        [[ -n ${keep[$s]:-} ]] && continue
        if ((DRY_RUN)); then
            log "would prune $s"
        else
            log "pruning $s"
            # Rename first so a half-deleted tree never looks like a snapshot.
            mv -- "$BACKUP_ROOT/$s" "$BACKUP_ROOT/.trash-$s"
            rm -rf -- "${BACKUP_ROOT:?}/.trash-$s"
        fi
    done
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
exec 9>"$LOCK_FILE" || die "cannot open lock file $LOCK_FILE"
flock -n 9 || die "another snapback run is in progress"

check_mount

if [[ $MODE == check ]]; then
    check_target && exit 0 || exit 1
fi

# Finish deletions interrupted by an earlier run.
if ((!DRY_RUN)); then
    find "$BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d -name '.trash-*' \
         -exec rm -rf -- {} +
fi

((EUID == 0)) || log "warning: not running as root; ownership will not be preserved"

if [[ $MODE == backup ]]; then
    check_sources
    do_backup
fi
prune
log "done"
