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
# Usage: snapback.sh COMMAND [OPTIONS]
#
# Commands (the command must come first):
#   backup [-n]     take a snapshot, then apply retention
#   prune [-n]      apply retention without taking a snapshot
#   list            show the snapshots and why retention keeps each one
#   diff [-p PATH] [--raw] [OLD [NEW]]
#                   list what changed between two snapshots: the two
#                   newest by default, or OLD vs the newest, or OLD vs
#                   NEW. A snapshot can be given by full name, a unique
#                   prefix (e.g. 2026-11-29) or "latest". Each line is
#                   marked A added, M modified, P permissions/owner only,
#                   D deleted.
#   check           test whether the destination supports hard links,
#                   ownership, ACLs and xattrs
#   help            show this text
#
# Options:
#   -c CONFIG       settings file (bash syntax); default /etc/snapback.conf
#   -n              dry run: show what would be transferred and pruned
#   -p PATH         diff only PATH, as stored in the snapshots
#                   (e.g. /home/alice/Documents)
#   --raw           diff: show rsync's itemized output instead
#
# Runs on Linux and OpenBSD. Requires bash >= 4.4, rsync >= 3.1 (the
# samba.org rsync, not openrsync), perl, and timeout(1).

set -Eeuo pipefail

# cron's default PATH may lack these (OpenBSD packages live in /usr/local).
PATH=$PATH:/usr/local/bin:/usr/local/sbin:/usr/bin:/usr/sbin:/bin:/sbin

# ---------------------------------------------------------------------------
# Defaults - override in the config file rather than editing here.
# ---------------------------------------------------------------------------
SOURCES=( /home /etc )                 # absolute paths
MOUNT_POINT=/mnt/backup                # the NFS mount point
BACKUP_ROOT=/mnt/backup/snapshots      # this host's snapshot directory
REQUIRED_FSTYPE=nfs                    # prefix match (nfs, nfs4); "" = skip
MARKER_FILE=.snapback-target           # must exist in BACKUP_ROOT; "" = skip
EXCLUDE_FILE=/etc/snapback.exclude     # rsync filter patterns; optional
KEEP_DAILY=7
KEEP_WEEKLY=4
KEEP_MONTHLY=12
LOG_FILE=/var/log/snapback.log         # "" = stderr only
LOCK_FILE=/var/run/snapback.lock       # keep this on a local filesystem
MOUNT_TIMEOUT=15                       # seconds; guards against a hung server
RSYNC=rsync                            # e.g. /usr/local/bin/rsync on OpenBSD
RSYNC_OPTS=( -aH --numeric-ids --relative --delete --delete-excluded --stats )
                                       # Linux only: add -A for POSIX ACLs,
                                       # -X for extended attributes
RSYNC_EXTRA=()                         # e.g. ( --one-file-system )

# ---------------------------------------------------------------------------
# Arguments and config
# ---------------------------------------------------------------------------
CONFIG=/etc/snapback.conf
CONFIG_GIVEN=0
DRY_RUN=0
DIFF_RAW=0
DIFF_PATH=""
DIFF_FILTERS=()
DIFF_TMP=""
ARGS=()
CMD_ERROR=""

usage() { sed -n '3,/^$/{s/^# \{0,1\}//p;}' "$0"; }
bad_arg() { echo "snapback.sh $CMD: $1" >&2; exit 2; }

# The command must be the first argument. A missing or unknown command is
# reported (and logged, once the config is loaded) and nothing is done, so
# a bare or mistyped invocation can never start a backup.
CMD=${1:-}
case $CMD in
    backup|prune|list|diff|check) shift ;;
    help|-h|--help)               usage; exit 0 ;;
    "")                           CMD_ERROR="no command given" ;;
    *)                            CMD_ERROR="unknown command '$CMD'" ;;
esac

if [[ -z $CMD_ERROR ]]; then
    while (($#)); do
        case $1 in
            -c) CONFIG=${2:?-c needs a file}; CONFIG_GIVEN=1; shift 2 ;;
            -n|--dry-run)
                [[ $CMD == backup || $CMD == prune ]] || bad_arg "-n is not valid here"
                DRY_RUN=1; shift ;;
            -p|--path)
                [[ $CMD == diff ]] || bad_arg "-p is only valid with diff"
                DIFF_PATH=${2:?-p needs a path}; shift 2 ;;
            --raw)
                [[ $CMD == diff ]] || bad_arg "--raw is only valid with diff"
                DIFF_RAW=1; shift ;;
            -h|--help) usage; exit 0 ;;
            -*) bad_arg "unknown option '$1'" ;;
            *)
                [[ $CMD == diff ]] || bad_arg "unexpected argument '$1'"
                ARGS+=( "$1" ); shift ;;
        esac
    done
    ((${#ARGS[@]} <= 2)) || bad_arg "takes at most two snapshots"
fi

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

if [[ -n $CMD_ERROR ]]; then
    log "ERROR: $CMD_ERROR; nothing done"
    echo "usage: snapback.sh {backup|prune|list|diff|check|help} [OPTIONS]" >&2
    exit 2
fi

# ISO week and weekday of a YYYY-MM-DD date, e.g. "2026-W48 Sun".
# date(1) is the one command whose syntax differs between GNU and BSD.
case $(uname -s) in
    Linux) day_info() { date -d "$1" '+%G-W%V %a'; } ;;
    *)     day_info() { date -j -f %Y-%m-%d '+%G-W%V %a' "$1"; } ;;   # BSD
esac

# Filesystem type mounted exactly at $1, or "" if nothing is. Parses the
# output of mount(8), whose "SRC on DIR type FSTYPE (...)" format is the
# same on Linux and OpenBSD and which does not touch the NFS server.
mount_fstype() {
    mount | awk -v key=" on $1 type " '
        { i = index($0, key)
          if (i) { split(substr($0, i + length(key)), a, " "); t = a[1] } }
        END { print t }'
}

# Completed snapshots, oldest first.
list_snapshots() {
    local d
    for d in "$BACKUP_ROOT"/[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]_[0-9][0-9][0-9][0-9][0-9][0-9]; do
        if [[ -d $d && ! -L $d ]]; then
            printf '%s\n' "${d##*/}"
        fi
    done | LC_ALL=C sort
}

# ---------------------------------------------------------------------------
# Safety: the NFS share must be mounted, responsive, and the right one.
# ---------------------------------------------------------------------------
check_mount() {
    local fstype
    fstype=$(mount_fstype "$MOUNT_POINT")
    [[ -n $fstype ]] || die "$MOUNT_POINT is not mounted; not running"
    if [[ -n $REQUIRED_FSTYPE && $fstype != "$REQUIRED_FSTYPE"* ]]; then
        die "$MOUNT_POINT is $fstype, expected $REQUIRED_FSTYPE; not running"
    fi
    timeout -k 5 "$MOUNT_TIMEOUT" ls -d "$BACKUP_ROOT" >/dev/null 2>&1 \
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
    command -v "$RSYNC" >/dev/null || die "rsync not found: $RSYNC"
}

# ---------------------------------------------------------------------------
# check: probe what the destination filesystem supports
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
        if chown 54321:54321 "$f" 2>/dev/null \
           && [[ $(ls -ln "$f" | awk '{ print $3 }') == 54321 ]]; then
            report "ownership" "ok"
        else
            report "ownership" "FAILED - export likely maps root to nobody"; fails=$((fails + 1))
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
    "$RSYNC" "${RSYNC_OPTS[@]}" "${RSYNC_EXTRA[@]}" "${excl[@]}" "${link[@]}" \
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
SNAPS=()             # completed snapshots, oldest first
declare -A KEEP_WHY  # snapshot -> reasons it is kept ("daily weekly ...")
declare -A WEEKDAY   # snapshot -> abbreviated weekday

# Decide which snapshots retention keeps, and why. Used by prune and list.
plan_retention() {
    local i n s day week month info
    local nd=0 nw=0 nm=0 last_d="" last_w="" last_m=""

    KEEP_WHY=(); WEEKDAY=()
    mapfile -t SNAPS < <(list_snapshots)
    n=${#SNAPS[@]}
    ((n)) || return 0

    # Walk newest -> oldest; the first snapshot seen in a bucket is its newest.
    for ((i = n - 1; i >= 0; i--)); do
        s=${SNAPS[i]}
        day=${s:0:10}
        month=${s:0:7}
        info=$(day_info "$day")
        week=${info% *}
        WEEKDAY[$s]=${info#* }
        if ((nd < KEEP_DAILY)) && [[ $day != "$last_d" ]]; then
            KEEP_WHY[$s]+=" daily"; last_d=$day; nd=$((nd + 1))
        fi
        if ((nw < KEEP_WEEKLY)) && [[ $week != "$last_w" ]]; then
            KEEP_WHY[$s]+=" weekly"; last_w=$week; nw=$((nw + 1))
        fi
        if ((nm < KEEP_MONTHLY)) && [[ $month != "$last_m" ]]; then
            KEEP_WHY[$s]+=" monthly"; last_m=$month; nm=$((nm + 1))
        fi
    done
    KEEP_WHY[${SNAPS[n-1]}]+=" latest"    # the newest is always kept
}

list() {
    local s why
    plan_retention
    echo "Snapshots in $BACKUP_ROOT:"
    for s in "${SNAPS[@]}"; do
        why=${KEEP_WHY[$s]:-}
        why=${why# }
        printf '  %s  %s  %s\n' "$s" "${WEEKDAY[$s]}" "${why:-(pruned at the next run)}"
    done
    echo "${#SNAPS[@]} snapshots"
    if [[ -d $BACKUP_ROOT/.in-progress ]]; then
        echo "An interrupted backup in .in-progress will be resumed at the next run."
    fi
}

prune() {
    local s
    plan_retention
    for s in "${SNAPS[@]}"; do
        [[ -n ${KEEP_WHY[$s]:-} ]] && continue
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
# diff: compare two snapshots with an rsync dry run (newer -> older), so
# nothing is ever written. Without --dry-run, rsync would modify the older
# snapshot, and attribute changes would reach every snapshot sharing the
# hard-linked files - hence a built-in mode instead of a hand-typed command.
# ---------------------------------------------------------------------------

# Snapshot name from a full name, a path to it, a unique prefix, or "latest".
resolve_snapshot() {
    local name=${1%/} s
    local -a all match=()
    name=${name##*/}
    mapfile -t all < <(list_snapshots)
    if [[ $name == latest ]]; then
        if ((${#all[@]})); then match=( "${all[-1]}" ); fi
    else
        for s in "${all[@]}"; do
            if [[ $s == "$name"* ]]; then match+=( "$s" ); fi
        done
    fi
    case ${#match[@]} in
        1) printf '%s\n' "${match[0]}" ;;
        0) die "no snapshot matches '$1'" ;;
        *) die "'$1' matches several snapshots: ${match[*]}" ;;
    esac
}

# Make rsync wildcard characters in a path component literal.
glob_escape() {
    local s=$1
    s=${s//\*/\\*}; s=${s//\?/\\?}; s=${s//\[/\\[}
    printf '%s' "$s"
}

# rsync filters that limit the comparison to one path: include each parent
# directory, the path itself and everything below it, and exclude the rest.
# Excluded files are also protected from --delete, so they never show as D.
path_filters() {
    local comp acc="" i n
    local -a raw parts=()
    IFS=/ read -ra raw <<<"$1"
    for comp in "${raw[@]}"; do
        if [[ -n $comp ]]; then parts+=( "$comp" ); fi
    done
    n=${#parts[@]}
    ((n)) || return 0                     # "/" means everything
    for ((i = 0; i < n - 1; i++)); do
        acc+=/$(glob_escape "${parts[i]}")
        DIFF_FILTERS+=( "--include=$acc/" )
    done
    acc+=/$(glob_escape "${parts[n-1]}")
    DIFF_FILTERS+=( "--include=$acc" "--include=$acc/***" "--exclude=*" )
}

do_diff() {
    local old new label rc=0
    local -a snaps

    mapfile -t snaps < <(list_snapshots)
    case ${#ARGS[@]} in
        0)  ((${#snaps[@]} >= 2)) || die "need at least two snapshots to compare"
            old=${snaps[-2]}; new=${snaps[-1]} ;;
        1)  old=$(resolve_snapshot "${ARGS[0]}") || exit 1
            new=${snaps[-1]} ;;
        2)  old=$(resolve_snapshot "${ARGS[0]}") || exit 1
            new=$(resolve_snapshot "${ARGS[1]}") || exit 1 ;;
    esac
    [[ $old != "$new" ]] || die "nothing to compare: both are $old"

    label="$old -> $new"
    if [[ -n $DIFF_PATH ]]; then
        [[ $DIFF_PATH == /* ]] || die "-p needs an absolute path as stored in the snapshots"
        if [[ ! -e $BACKUP_ROOT/$old$DIFF_PATH && ! -L $BACKUP_ROOT/$old$DIFF_PATH &&
              ! -e $BACKUP_ROOT/$new$DIFF_PATH && ! -L $BACKUP_ROOT/$new$DIFF_PATH ]]; then
            die "$DIFF_PATH is in neither snapshot"
        fi
        path_filters "$DIFF_PATH"
        label+=" ($DIFF_PATH)"
    fi

    DIFF_TMP=$(mktemp "${TMPDIR:-/tmp}/snapback-diff.XXXXXXXXXX")
    trap 'rm -f -- "$DIFF_TMP"' EXIT
    "$RSYNC" --dry-run --itemize-changes -a --delete --numeric-ids \
             "${DIFF_FILTERS[@]}" "$BACKUP_ROOT/$new/" "$BACKUP_ROOT/$old/" \
             >"$DIFF_TMP" || rc=$?
    ((rc == 0 || rc == 24)) || die "rsync failed (rc $rc)"

    # Output only from here on. If the reader closes the pipe early
    # (| head, quitting less), that is not an error worth logging.
    trap - ERR
    set +e

    echo "Changes $label"
    if ((DIFF_RAW)); then
        cat -- "$DIFF_TMP"
        return 0
    fi

    # Itemized lines are an 11-character code, a space, then the path:
    # YXcstpoguax, Y = update type, X = file type, then one column per
    # attribute ('.' unchanged, '+' new item). Directory time-only changes
    # are skipped: they happen whenever a directory's contents change.
    awk '
        function out(k, p) { print k " /" p; n[k]++ }
        /^\*deleting / { out("D", substr($0, 13)); next }
        substr($0, 12, 1) == " " && $0 ~ /^[<>ch.][fdLDS]/ {
            u = substr($0, 1, 1); t = substr($0, 2, 1)
            a = substr($0, 3, 9); p = substr($0, 13)
            if (p == "./") next
            if (index(a, "+"))                           { out("A", p); next }
            if (t == "d") { if (substr(a, 4) ~ /[^. ]/) out("P", p); next }
            if (u != "." || substr(a, 1, 3) ~ /[^. ]/)  { out("M", p); next }
            if (substr(a, 4) ~ /[^. ]/) out("P", p)
        }
        END {
            printf "%d added, %d modified, %d permissions/owner only, %d deleted\n",
                   n["A"], n["M"], n["P"], n["D"]
        }' "$DIFF_TMP"
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

# list and diff only read snapshots, so they need no lock.
case $CMD in
    list)
        check_mount
        list
        exit 0 ;;
    diff)
        check_mount
        command -v "$RSYNC" >/dev/null || die "rsync not found: $RSYNC"
        do_diff
        exit 0 ;;
esac

# Hold an flock(2) lock on fd 9 for the life of the script (and of rsync,
# which inherits it). perl takes the lock on the shell's open file; the lock
# stays after perl exits because the shell still has the file open, and the
# kernel releases it when the script and its children have all exited.
exec 9>>"$LOCK_FILE" || die "cannot open lock file $LOCK_FILE"
perl -MFcntl=:flock -e 'open(my $fh, ">&=", 9) or exit 2;
                        flock($fh, LOCK_EX | LOCK_NB) or exit 1' || {
    [[ $? == 1 ]] && die "another snapback run is in progress"
    die "cannot lock $LOCK_FILE"
}

check_mount

if [[ $CMD == check ]]; then
    check_target && exit 0 || exit 1
fi

# Finish deletions interrupted by an earlier run.
if ((!DRY_RUN)); then
    for d in "$BACKUP_ROOT"/.trash-*; do
        if [[ -d $d && ! -L $d ]]; then
            rm -rf -- "$d"
        fi
    done
fi

((EUID == 0)) || log "warning: not running as root; ownership will not be preserved"

if [[ $CMD == backup ]]; then
    check_sources
    do_backup
fi
prune
log "done"
