#!/bin/bash
# runner-cleanup.sh
#
# Frees disk space on a runner host. It removes only files in the runner
# directories (~/actions-runner-*) that nobody needs again or that come back
# by themselves:
#   - _work/_update, and the bin.<version> and externals.<version> directories
#     that are not the current version: a self-update of the runner leaves
#     them. Only if nothing in them changed for 3 days
#   - files in _diag (the runner logs) older than 7 days
#   - files in _work/_temp older than 2 days
#
# It skips a runner that executes a job, and checks this again before each
# step. It never deletes through a symlink or on another disk. It touches nothing outside the runner directories: other tools and the user of
# a dev Mac own the rest.
#
# Runs as the runner user from a LaunchAgent, at login and once a day (see
# setup-runner-mac.sh). The watchdog warns if the disk gets full.
#
# Usage: runner-cleanup.sh [--dry-run]
#   --dry-run  print what a run removes, and change nothing

set -u

DIAG_MAX_AGE_DAYS=7
TEMP_MAX_AGE_DAYS=2
# A self-update takes minutes, so an older leftover belongs to none that runs.
UPDATE_MAX_AGE_DAYS=3

LOG="$HOME/Library/Logs/runner-cleanup.log"
VERSION_RE='^(bin|externals)\.[0-9]+(\.[0-9]+)*$'
DRY_RUN=0
FREED_KB=0

log() {
  if [ "$DRY_RUN" = 1 ]; then echo "$*"; return 0; fi
  echo "$(date '+%F %T') $*" >> "$LOG"
  if [ -t 1 ]; then echo "$*"; fi
}

# Add $1 KB to the total, and log that $2 is gone, or would be in a dry run.
note() {
  FREED_KB=$((FREED_KB + $1))
  if [ "$DRY_RUN" = 1 ]; then
    log "would remove $2 ($(($1 / 1024)) MB)"
  else
    log "removed $2 ($(($1 / 1024)) MB)"
  fi
}

# Print the path of the directory $1 with no symlink in it.
real_dir() { (cd -P -- "$1" 2>/dev/null && pwd -P); }

# Return 0 if $1 is a runner directory of this user: ~/actions-runner-<n> or
# ~/actions-runner-<group>-<n>, not a symlink, with a runner and its
# registration in it. <n> has at most 9 digits, as in runner-lib.sh. Another
# directory, for example a backup, is not ours.
is_runner_dir() {
  local re='^actions-runner-([a-z][a-z0-9-]*-)?[1-9][0-9]{0,8}$'
  [ "$1" = "$HOME/${1##*/}" ] && [[ ${1##*/} =~ $re ]] || return 1
  [ -d "$1" ] && [ ! -L "$1" ] && [ -f "$1/config.sh" ] || return 1
  [ -f "$1/.runner" ] || [ -f "$1/.runner_migrated" ]
}

# Return 0 if the runner in $1 executes a job, or if pgrep cannot tell. After
# a self-update, bin is a symlink to bin.<version>, and the process can show
# either path.
runner_busy() {
  local rc=0
  pgrep -u "$(id -u)" -f "/${1##*/}/bin[^/]*/Runner\.Worker" >/dev/null || rc=$?
  [ "$rc" -ne 1 ]
}

# Return 1 and log it if the runner in $1 executes a job. The caller then
# stops for this runner.
is_idle() {
  runner_busy "$1" || return 0
  log "${1##*/} executes a job; skipped"
  return 1
}

# Return 0 if $2 is a directory in the runner directory $1, with no symlink on
# the way and on the same disk. Else log it.
is_plain_dir() {
  local home
  if home=$(real_dir "$HOME") && [ "$(real_dir "$1/$2")" = "$home/${1##*/}/$2" ] \
    && [ "$(/usr/bin/stat -f %d "$1/$2")" = "$(/usr/bin/stat -f %d "$1")" ]; then
    return 0
  fi
  log "REFUSED: $1/$2 is not a plain directory in a runner directory"
  return 1
}

# Return 0 if nothing in $1 changed for UPDATE_MAX_AGE_DAYS. Else, or if find
# cannot read all of it, log that it stays. -cmin and not -mmin: an unpacked
# file can have an old modification time.
is_old() {
  local out
  if ! out=$(find "$1" -cmin -$((UPDATE_MAX_AGE_DAYS * 1440)) -print -quit 2>/dev/null); then
    log "could not check the age of $1; kept"
    return 1
  fi
  [ -n "$out" ] || return 0
  log "$1 changed in the last $UPDATE_MAX_AGE_DAYS days; kept"
  return 1
}

dir_kb() { du -skx "$1" 2>/dev/null | awk '{ n = $1 } END { print n + 0 }'; }

# Remove the old directory $2 of the runner directory $1: _work/_update or a
# version that is not the current one. Return 1 if a job runs.
remove_dir() {
  local path="$1/$2" before after=0
  is_plain_dir "$1" "$2" || return 0
  before=$(dir_kb "$path")
  is_idle "$1" || return 1
  is_old "$path" || return 0
  if [ "$DRY_RUN" = 0 ]; then
    # -x: do not go into another disk that is mounted in it.
    rm -rfx -- "$path" 2>/dev/null
    if [ -e "$path" ]; then
      after=$(dir_kb "$path")
      log "could not remove all of $path"
      [ "$after" -lt "$before" ] || return 0
    fi
  fi
  note $((before - after)) "$path"
}

prune_update() {
  if [ -e "$1/_work/_update" ]; then remove_dir "$1" _work/_update; fi
}

# Remove the versions that the symlinks bin and externals do not point to.
# With no symlink, the runner never updated itself, and there is no old
# version. An update that runs switches only to a version that it just wrote.
prune_versions() {
  local dir=$1 kind current name cand
  for kind in bin externals; do
    [ -L "$dir/$kind" ] || continue
    current=$(real_dir "$dir/$kind")
    name=${current##*/}
    if [ -z "$current" ] || [ "$current" != "$(real_dir "$dir")/$name" ] || [ "${name%%.*}" != "$kind" ] \
      || ! [[ $name =~ $VERSION_RE ]]; then
      log "$dir/$kind points to an unexpected place; kept all $kind.* directories"
      continue
    fi
    is_old "$dir/$kind" || continue
    for cand in "$dir/$kind".*; do
      if [ -d "$cand" ] && [[ ${cand##*/} =~ $VERSION_RE ]] && [ "${cand##*/}" != "$name" ]; then
        remove_dir "$dir" "${cand##*/}" || return 1
      fi
    done
  done
}

# Run find for the files in $1 that did not change for $2 minutes, with the
# action $3...
find_old_files() {
  local path=$1 minutes=$2
  shift 2
  find "$path" -xdev \( -type f -o -type l \) -cmin +"$minutes" "$@" 2>/dev/null
}

# Print the number of these files and their size in blocks.
count_old_files() {
  find_old_files "$1" "$2" -exec /usr/bin/stat -f %b {} + | awk '{ n++; b += $1 } END { print n + 0, b + 0 }'
}

# Remove the files in the directory $2 of the runner directory $1 that did
# not change for more than $3 days. Return 1 if a job runs. The age is the
# inode change time: a job that starts now can unpack files with an old
# modification time, but not with an old change time. find checks the age of
# each file just before it deletes it.
prune_files() {
  local path="$1/$2" minutes=$(($3 * 1440)) count blocks left=0 left_blocks=0
  [ -e "$path" ] || return 0
  is_plain_dir "$1" "$2" || return 0
  read -r count blocks < <(count_old_files "$path" "$minutes")
  is_idle "$1" || return 1
  if [ "$DRY_RUN" = 0 ]; then
    if ! find_old_files "$path" "$minutes" -delete; then log "could not check all files in $path"; fi
    # find reports no failed delete.
    read -r left left_blocks < <(count_old_files "$path" "$minutes")
    if [ "$left" -gt 0 ]; then log "could not remove $left old files in $path"; fi
  fi
  if [ "$count" -gt "$left" ]; then note $(((blocks - left_blocks) / 2)) "$((count - left)) old files in $path"; fi
}

# Each step returns 1 if a job runs; then leave this runner alone.
clean_runner() {
  is_idle "$1" \
    && prune_update "$1" \
    && prune_versions "$1" \
    && prune_files "$1" _diag "$DIAG_MAX_AGE_DAYS" \
    && prune_files "$1" _work/_temp "$TEMP_MAX_AGE_DAYS"
}

main() {
  local dir free
  case "$#:${1:-}" in
    0:) ;;
    1:--dry-run) DRY_RUN=1 ;;
    *) echo "Usage: $0 [--dry-run]" >&2; exit 2 ;;
  esac
  if [ "$DRY_RUN" = 0 ]; then mkdir -p "$(dirname "$LOG")"; fi
  for dir in "$HOME"/actions-runner-*; do
    if is_runner_dir "$dir"; then clean_runner "$dir"; fi
  done
  free=$(df -P -k "$HOME" 2>/dev/null | awk 'NR == 2 { print int($4 / 1048576) }')
  if [ "$DRY_RUN" = 1 ]; then
    log "dry run: would free $((FREED_KB / 1024)) MB; ${free:-?} GB free now"
  else
    log "done: removed $((FREED_KB / 1024)) MB; ${free:-?} GB free"
  fi
}

# Tests source this file to call the functions; launchd runs it.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
