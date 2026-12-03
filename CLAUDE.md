# snapback

`snapback.sh` takes incremental snapshot backups with `rsync --link-dest`
to an NFS share. Each snapshot is a full, browsable tree. Files unchanged
since the previous snapshot are hard links, so only changed files use new
space. A single script runs on both **Linux and OpenBSD**.

## Working style

- **Discuss before coding.** For any new feature or refactor, first
  propose the design and list the open questions. Write code only after
  the user agrees.
- Keep answers direct and concise. Skip praise and filler.
- Never test against the real backup share with commands that write to
  it. Use `-n`, `list`, `diff` or a scratch directory.

## Environment

- **Clients:** one Linux machine (distribution not recorded) and one
  OpenBSD machine. Each has its own config and its own snapshot directory.
- **Server:** XigmaNAS 13.2 (based on FreeBSD), exporting an NFS share.
  - Root on each client is mapped to root on the share (maproot).
  - Ownership has been confirmed correct from the clients.
  - rsnapshot was used on the same share before.
- **Mounts:** NFSv3.
  - Linux: `rw,vers=3,hard,proto=tcp,nodev,nosuid,noexec,nofail,_netdev`
  - OpenBSD: `rw,tcp,intr,nodev,nosuid,noexec`
  - Don't automount the share: the mount table would show `autofs` and
    the script's mount check would fail.
- **Files on each client:**
  - config: `/etc/snapback.conf` (bash syntax, sourced by the script)
  - excludes: `/etc/snapback.exclude`
  - log: `/var/log/snapback.log`
  - lock: `/var/run/snapback.lock`
- **Snapshots:** `BACKUP_ROOT` is set per host in the config, for example
  `/mnt/backup/snapshots/<hostname>`. Two hosts must never share one
  `BACKUP_ROOT`.
- **Schedule:** runs daily as root, as `snapback.sh backup`.
  - Linux: a systemd timer.
  - OpenBSD: root's crontab, calling bash by its full path:
    `/usr/local/bin/bash /usr/local/sbin/snapback.sh backup`
- **Not backed up:**
  - Package lists: OpenBSD already keeps `/var/backups/pkglist`.
  - Container image storage on Linux:
    `/home/*/.local/share/containers/storage/overlay*/`. Podman's
    `volumes/` directory is still backed up.

## Interface

The command must be the first argument. There is no default action.

```
snapback.sh backup [-n] [-c CONFIG]     snapshot, then apply retention
snapback.sh prune  [-n] [-c CONFIG]     apply retention only
snapback.sh list        [-c CONFIG]     snapshots and why each is kept
snapback.sh diff [-p PATH] [--raw] [-c CONFIG] [OLD [NEW]]
snapback.sh check       [-c CONFIG]     probe destination capabilities
snapback.sh help
```

- **No command, or an unknown one:** logs `ERROR: ... nothing done` to the
  log file, prints a usage line and exits 2. This catches cron or systemd
  entries that weren't updated to `backup`.
- **Options must suit the command.** Any other option is an error
  (exit 2).
- **`diff` arguments:** a snapshot can be given as a full name, a path to
  it, a unique prefix such as `2026-11-29`, or `latest`. The defaults are
  the two newest snapshots, or OLD vs the newest when one is given.

## Design decisions (do not change without discussing)

### Backup

- rsync writes into `BACKUP_ROOT/.in-progress`.
  - On success, it's renamed to `YYYY-MM-DD_HHMMSS` and the `latest`
    symlink is updated.
  - On failure, `.in-progress` is kept and the next run resumes it.
- `--link-dest` points at the newest complete snapshot, found by listing
  the snapshots. The `latest` symlink is only a convenience and is never
  read.
- rsync exit codes: 0 means success. 24 (files vanished during transfer)
  is logged as a warning and treated as success. Anything else is a
  failure.
- `RSYNC_OPTS=( -aH --numeric-ids --relative --delete --delete-excluded --stats )`
  - No `-A` or `-X`. OpenBSD has neither, NFSv3 can't store them, and
    the only extended attributes on Linux were container-overlay
    bookkeeping (now excluded), Samba DOS flags and a download URL.
  - `--relative` stores files under their full paths. This makes exclude
    patterns that start with `/` match full paths, such as
    `/home/*/git/`.
- `MOUNT_POINT` is always excluded, so the backup can't copy itself.
- Exclude-file syntax is rsync's: `*`, `**`, `?`, `[...]`, a trailing `/`
  for directories only, `+ ` / `- ` prefixes, and `#` comments. Spaces are
  literal; never quote patterns.

### Retention (`plan_retention`, shared by `prune` and `list`)

- Keeps the newest snapshot of each of the most recent `KEEP_DAILY` (7)
  days, `KEEP_WEEKLY` (4) ISO weeks and `KEEP_MONTHLY` (12) months.
- It counts days, weeks and months that **have** a snapshot, not calendar
  periods. Missed runs therefore extend how far back history goes.
- The newest snapshot is always kept. Only one snapshot per day survives,
  and the user wants it that way: don't add `KEEP_HOURS`.
- The current month uses one of the monthly slots, so "12 months" reaches
  about 11 months back. With daily runs the count settles at 20–21
  snapshots.
- Prune runs only after a successful backup, so failed backups never eat
  into the history.
- Deleting a snapshot is `mv` to `.trash-NAME`, then `rm -rf`. A
  half-deleted tree is never mistaken for a snapshot. Leftover `.trash-*`
  directories are removed at the start of `backup` and `prune`.

### Safety checks (`check_mount`)

- Reads the `mount` output to find the filesystem type mounted exactly at
  `MOUNT_POINT`. That output has the same format on Linux and OpenBSD and
  doesn't touch the NFS server, so it can't hang.
- `REQUIRED_FSTYPE` is a prefix match (`nfs`).
- `timeout -k 5 $MOUNT_TIMEOUT ls -d $BACKUP_ROOT` checks the server
  responds.
- A marker file (`.snapback-target`) must exist in `BACKUP_ROOT`, and the
  directory must be writable.

### Locking

- `exec 9>>$LOCK_FILE`, then perl calls `flock(LOCK_EX|LOCK_NB)` on file
  descriptor 9.
- The lock lasts until the script **and rsync** (which inherits the
  descriptor) have exited. It never goes stale.
- The lock file must be on a local filesystem.
- `list` and `diff` take no lock.

### diff

- Always `rsync --dry-run --itemize-changes -a --delete --numeric-ids NEW/ OLD/`.
- **Never drop `--dry-run`.** rsync would modify the older snapshot, and a
  permission or owner change on a hard-linked file would change every
  snapshot that shares it.
- `-p PATH` adds include rules for each parent directory and `PATH/***`,
  then `--exclude=*`. Wildcard characters in the path are escaped.
- awk classifies each itemized line:
  - `*deleting` → D
  - a `+` among the attributes → A
  - directories: permission, owner or group changes → P; changes to the
    timestamp alone are ignored
  - other entries: a transfer, or a change in content, size or time → M;
    otherwise permission or owner changes → P
- From the output stage on, the ERR trap and `set -e` are switched off,
  so a closed pipe (`| head`) isn't logged as an error.

## Portability rules (Linux + OpenBSD)

- **bash 4.4 or newer.** On OpenBSD it comes from packages
  (`/usr/local/bin/bash`). Associative arrays, `mapfile` and `>(…)` are
  fine.
- **rsync** must be the samba.org version (`pkg_add rsync` on OpenBSD,
  set `RSYNC=/usr/local/bin/rsync`). OpenBSD's built-in `openrsync` lacks
  `-H` and other options the script uses.
- The script appends `/usr/local/bin`, `/usr/local/sbin`, `/usr/sbin` and
  `/sbin` to `PATH`, because cron's default `PATH` may lack them.
- **Avoid GNU-only tools and flags.** The replacements already in use:

| Instead of | Use |
|---|---|
| `date -d` | `day_info()`, the only check of `uname -s`: GNU `date -d`, BSD `date -j -f %Y-%m-%d '+…' DATE` (format before the date) |
| `stat -c` | `ls -ln` + awk |
| `find -regex/-printf` | bash glob patterns |
| `/proc/self/mounts` | `mount` output |
| `flock(1)` | perl |
| `sed '…{s///p}'` | `sed '…{s///p;}'` (BSD sed needs the `;`) |

- `timeout(1)` (including `-k`) is in the OpenBSD base system since 7.0.

## Bash pitfalls already hit (keep avoiding them)

- `((n++))` returns failure when n is 0 and kills the script under
  `set -e`. Use `n=$((n + 1))`.
- `[[ … ]] && cmd` as the last command of a function or loop can make it
  return failure. Use `if`.
- The ERR trap fires on failing commands even inside `set +e`. Capture
  exit codes with `cmd || rc=$?`.
- `die` inside `$(…)` only exits the subshell. Write
  `x=$(resolve_snapshot …) || exit 1`.
- In Perl, a `my $fh` declared inside an expression isn't visible later in
  the same statement.
- `usage()` prints the header comment from line 3 up to the first
  **blank** line. Keep the header free of blank lines; use `#` instead.

## Testing

- **The previous environment had no rsync.** Everything was tested with a
  stand-in rsync script, so verify with real rsync whenever possible.
- **Test setup** in a scratch `t/` directory:
  - A stand-in rsync placed first on `PATH`:
    - normally it records its arguments and copies the sources with
      `cp -a --parents`;
    - with `--dry-run` it prints `$STUB_OUT` and copies nothing;
    - `STUB_RC` sets its exit code.
  - A test config with `MOUNT_POINT=/`, `REQUIRED_FSTYPE` set to the
    filesystem type of `/`, `BACKUP_ROOT`, `LOG_FILE` and `LOCK_FILE` all
    inside `t/`, and a marker file.
  - Retention tests: create empty snapshot directories, for example 400
    days of them, then run `prune -n` and `prune`. The expected result
    for 400 daily snapshots ending 2026-11-29: 21 kept.
- **Not yet verified:**
  - `diff` classification against real rsync `-i` output. Compare
    `diff --raw` with `diff`.
  - The weekday from BSD `date` in `list` on OpenBSD.
- `bash -n` for syntax. Run `shellcheck` if it's available.

## Ideas discussed and declined (for now)

- Pre- and post-backup hooks.
- Keeping same-day snapshots (`KEEP_HOURS`).
- Recording each backup's changes, which `diff` covers.
- ACLs and extended attributes.
- Old option forms (`--check`, `--prune-only`, `--diff`), which were
  replaced by commands.

## Possible Perl port (discuss first)

The user may convert the script to Perl.

**What it would simplify:**
- ISO weeks and weekdays through `POSIX::strftime`, with no checks for
  the operating system.
- Locking with Perl's built-in `flock`.
- `File::Path` for deleting trees.
- Retention logic that can be unit-tested.

**Open questions for that discussion:**
- **Config format.** The current config is bash code that the script
  sources, including arrays. A Perl version needs a new format or a
  parser. This is the main decision.
- **Keep the behaviour identical:** command-line interface, exit codes,
  log format, retention results, `.in-progress`/`.trash-` handling,
  safety checks and the lock semantics.
- Perl is in the OpenBSD base system and on practically every Linux
  system, so it adds no new dependency. The script already depends on
  it.
