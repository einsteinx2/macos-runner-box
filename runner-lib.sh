#!/bin/bash
# runner-lib.sh
# Shared code of setup-runner-mac.sh and runners-manage.sh. Source this file;
# do not run it. It only sets constants and defines functions. The caller sets
# "set -euo pipefail".
#
# The code runs under the /bin/bash 3.2 of macOS: no associative arrays, no
# ${x,,}, no mapfile. Under "set -u", bash 3.2 treats an empty array as unset,
# so expand an array that can be empty as ${a[@]+"${a[@]}"}.
#
# Runner layout:
#   - A group with no name (allowed only as the only group) keeps the layout of
#     the older scripts: directory ~/actions-runner-<n>, runner name <prefix><n>.
#   - A group G: directory ~/actions-runner-G-<n>, runner name <prefix>G-<n>.
#   The runner "id" is the suffix of the directory: "3" or "build-3".

# The functions set global variables for the caller, so shellcheck sees them
# as unused here.
# shellcheck disable=SC2034

STATE_DIR="$HOME/.runner-watchdog"
# One runner name per line. runners-manage.sh writes it; it is the source of
# truth for the runners that are off.
OFF_FILE="$STATE_DIR/off"
# The power settings before keep_awake_on changed them.
PMSET_SNAPSHOT="$STATE_DIR/pmset-before"
CAFFEINATE_LABEL=com.ben.caffeinate
CAFFEINATE_PLIST="/Library/LaunchDaemons/$CAFFEINATE_LABEL.plist"
# The pmset keys that keep_awake_on changes. keep_awake_off restores them.
AWAKE_KEYS="sleep disksleep displaysleep standby autopoweroff hibernatemode powernap womp tcpkeepalive"
# The local registration files of a runner. config.sh refuses to configure a
# runner while one of them exists.
REG_FILES=".runner .runner_migrated .credentials .credentials_migrated .credentials_rsaparams"
# The labels that setup registered the runner with, written next to .runner.
LABELS_FILE=".runner-box-labels"
# The settings of the watchdog that the setup script copies from runner.conf.
WATCHDOG_CONF="$STATE_DIR/watchdog.conf"
# The re-registration daemon (runner-reregister.sh has the same paths). Only
# root can read the directory of its token and its inventory, and the
# directory of its state. install-daemon.sh installs it from the root-owned
# clone REREGISTER_SRC; setup-runner-mac.sh only prints the commands.
REREGISTER_SRC=/usr/local/src/macos-runner-box
REREGISTER_LABEL=com.ben.runner-reregister
REREGISTER_PLIST="/Library/LaunchDaemons/$REREGISTER_LABEL.plist"
REREGISTER_DIR=/usr/local/etc/macos-runner-box
REREGISTER_TOKEN_FILE="$REREGISTER_DIR/register-token"
REREGISTER_INVENTORY="$REREGISTER_DIR/runners.conf"
REREGISTER_STATE_DIR=/usr/local/var/macos-runner-box
REREGISTER_BIN_DIR=/usr/local/libexec/macos-runner-box
REREGISTER_BIN="$REREGISTER_BIN_DIR/runner-reregister.sh"
REREGISTER_PKG_DIR="$REREGISTER_BIN_DIR/runner-pkg"
REREGISTER_LOG_DIR=/Library/Logs/macos-runner-box
REREGISTER_LOCK=/var/run/macos-runner-box-reregister.pid

# The Python code that reads the pages of the GitHub runner list on stdin,
# separated by the character 0x1e, and prints one line per runner: the ID and
# the name, separated by a tab. It fails on a list that is not complete and
# consistent: a partial list would make every runner look deleted.
RUNNER_LIST_PY='
import json, sys
seen, total = {}, None
for p in sys.stdin.read().split("\x1e"):
    if not p.strip():
        continue
    d = json.loads(p)
    if not isinstance(d, dict) or type(d.get("total_count")) is not int \
            or not isinstance(d.get("runners"), list):
        sys.exit("unexpected runner list")
    if total is not None and d["total_count"] != total:
        sys.exit("the runner count changed while reading the list")
    total = d["total_count"]
    for r in d["runners"]:
        if not isinstance(r, dict) or type(r.get("id")) is not int \
                or not isinstance(r.get("name"), str) or "\t" in r["name"] or "\n" in r["name"]:
            sys.exit("unexpected runner entry")
        if r["id"] in seen:
            sys.exit("runner %d is twice in the list" % r["id"])
        seen[r["id"]] = r["name"]
if total is None or total != len(seen):
    sys.exit("incomplete runner list")
for i, n in seen.items():
    print("%d\t%s" % (i, n))
'

# ---------------------------------------------------------------------------
# Text helpers and checks

# Print $1 without whitespace at its start and end (a CR of a CRLF line too).
trim() {
  printf '%s' "$1" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'
}

# Print $1 in lower case.
lower() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

# Each check function tests the value $1. If the value is good, the function
# sets VALID to the value in its normal form and returns 0. Else it returns 1.

# A GitHub org or repo URL. The normal form is https://github.com/ORG[/REPO].
check_url() {
  local u=${1%/} re='^https://github\.com/[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)?$'
  u=${u%.git}
  case "$u" in https://*) ;; *) u="https://$u" ;; esac
  [[ $u =~ $re ]] || return 1
  VALID=$u
}

# A whole number, 1 or more.
check_count() {
  local digits
  case "$1" in ''|*[!0-9]*) return 1 ;; esac
  # Bash arithmetic overflows past 18 digits, and a huge number can wrap to a
  # small one. Count the digits without the leading zeros, and refuse more than 9.
  digits=${1#"${1%%[!0]*}"}
  [ "${#digits}" -le 9 ] || return 1
  # Read the count as a decimal number. This rejects "00" and removes leading
  # zeros, so "seq 1 00" cannot count down to 0.
  VALID=$((10#$1))
  [ "$VALID" -ge 1 ]
}

# The runner name prefix. A runner name or a label that starts with "-"
# reads as an option of config.sh, and the daemon refuses a name that starts
# with "." or "-", so the first character is a letter, a digit or "_".
check_prefix() {
  local re='^[A-Za-z0-9_][A-Za-z0-9._-]*$'
  [[ $1 =~ $re ]] || return 1
  VALID=$1
}

# A list of one or more labels, separated by commas. "a, b" becomes "a,b".
check_labels() {
  local v re='^[A-Za-z0-9_][A-Za-z0-9._-]*(,[A-Za-z0-9_][A-Za-z0-9._-]*)*$'
  v=$(printf '%s' "$1" | sed 's/[[:space:]]*,[[:space:]]*/,/g')
  [[ $v =~ $re ]] || return 1
  VALID=$v
}

# The labels of one group: a label list, or empty or "-" for no labels.
check_group_labels() {
  case "$1" in
    ''|-) VALID="" ;;
    *) check_labels "$1" ;;
  esac
}

# The name of a group: a lower-case letter, then lower-case letters, digits and '-'.
check_group_name() {
  local re='^[a-z][a-z0-9-]*$'
  [[ $1 =~ $re ]] || return 1
  VALID=$1
}

# A list of runner name prefixes, separated by commas, or empty.
check_prefixes() {
  local v re='^[A-Za-z0-9._-]+(,[A-Za-z0-9._-]+)*$'
  v=$(printf '%s' "$1" | sed 's/[[:space:]]*,[[:space:]]*/,/g')
  if [ -n "$v" ] && ! [[ $v =~ $re ]]; then return 1; fi
  VALID=$v
}

# The low disk limit in GB: a whole number (0 = no check), or empty.
check_disk_limit() {
  case "$1" in
    ''|0) VALID=$1 ;;
    *) check_count "$1" ;;
  esac
}

# yes or no, in any case, or y or n. The normal form is "yes" or "no".
check_yes_no() {
  case "$(lower "$1")" in
    y|yes) VALID=yes ;;
    n|no)  VALID=no ;;
    *) return 1 ;;
  esac
}

# Ask the question $3 until the answer passes the check function $5. $2 names
# the value in the message at end of input, $4 is the hint for a bad answer,
# and $6 is the default (can be empty). Store the answer in its normal form
# (VALID) in the variable $1.
ask() {
  local var=$1 what=$2 text=$3 hint=$4 check=$5 default=${6:-} value
  # A default that fails the check is no default.
  if [ -n "$default" ] && ! "$check" "$default"; then default=""; fi
  if [ -n "$default" ]; then text+=" [$default]"; fi
  while :; do
    # At end of input, stop: without this, the loop never ends.
    if ! read -rp "$text: " value; then
      echo; echo "No input for: $what" >&2; exit 1
    fi
    value=$(trim "$value")
    [ -n "$value" ] || value=$default
    if [ -z "$value" ]; then
      echo "The answer is empty." >&2
    elif "$check" "$value"; then
      break
    else
      echo "$hint" >&2
    fi
  done
  printf -v "$var" '%s' "$VALID"
}

# Print URL $1 in its normal form, in lower case.
norm_url() {
  if check_url "$1"; then printf '%s' "$VALID"; else printf '%s' "$1"; fi \
    | tr '[:upper:]' '[:lower:]'
}

# Return 0 if the URLs $1 and $2 name the same org or repo. GitHub ignores
# the case of the names, so compare them in lower case.
same_url() { [ "$(norm_url "$1")" = "$(norm_url "$2")" ]; }

# Print, in lower case, the name that GitHub gives to the runner with the ID
# $1. GITHUB_LIST holds the runner list (ID, tab, name). Print nothing if
# GitHub has no runner with that ID, or if $1 is not an ID.
github_name_of() {
  case "$1" in ''|*[!0-9]*) return 0 ;; esac
  awk -F'\t' -v id="$1" '$1 == id { print tolower($2); exit }' <<< "$GITHUB_LIST"
}

# Print the label lists $1 and $2 as one list, without duplicates. Compare
# the labels without case, as GitHub does. Each list can be empty.
merge_labels() {
  local out="" seen="," l low
  # The checks allow no space and no glob character in a label, so word
  # splitting at the commas is safe.
  for l in ${1//,/ } ${2//,/ }; do
    low=$(lower "$l")
    case "$seen" in *",$low,"*) continue ;; esac
    seen+="$low,"
    out+="${out:+,}$l"
  done
  printf '%s' "$out"
}

# ---------------------------------------------------------------------------
# Settings in runner.conf

# Split the value $1 of a GROUP line (<name>:<count>:<labels>). Set SG_NAME,
# SG_COUNT and SG_LABELS to the trimmed fields, without checks. Return 1 if
# the value has fewer than two colons.
split_group() {
  local rest
  case "$1" in *:*:*) ;; *) return 1 ;; esac
  SG_NAME=$(trim "${1%%:*}")
  rest=${1#*:}
  SG_COUNT=$(trim "${rest%%:*}")
  SG_LABELS=$(trim "${rest#*:}")
}

# Read the settings file $1 as data (KEY=value lines; never source it). Set
# RUNNER_URL, RUNNER_PREFIX, LABELS, KEEP_AWAKE, AUTO_REREGISTER,
# ALLOWED_PREFIXES, ALERT_CMD and DISK_LOW_FREE_GB (empty if missing), and
# GROUP_LINES to the values of the GROUP lines, without checks. An old file
# with RUNNER_COUNT=N and no GROUP line reads as one group with no name,
# ":N:". Set CONF_OLD to 1 if the file has RUNNER_COUNT, so the caller
# saves the file in the new form.
load_config() {
  local line key value count=""
  RUNNER_URL="" RUNNER_PREFIX="" LABELS="" KEEP_AWAKE=""
  AUTO_REREGISTER="" ALLOWED_PREFIXES="" ALERT_CMD="" DISK_LOW_FREE_GB=""
  GROUP_LINES=()
  CONF_OLD=0
  [ -f "$1" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    # Split at the first "=". read with IFS='=' drops a "=" at the end of the value.
    case "$line" in *=*) ;; *) continue ;; esac
    key=$(trim "${line%%=*}")
    value=${line#*=}
    # Accept a value in quotes, as in KEY="value". ALERT_CMD is a shell
    # command, so its quotes stay.
    value=$(trim "$value")
    if [ "$key" != ALERT_CMD ]; then
      value=${value#[\"\']}
      value=${value%[\"\']}
    fi
    case "$key" in
      RUNNER_URL|RUNNER_PREFIX|LABELS|KEEP_AWAKE|AUTO_REREGISTER|ALLOWED_PREFIXES|ALERT_CMD|DISK_LOW_FREE_GB)
        printf -v "$key" '%s' "$value" ;;
      RUNNER_COUNT) count=$value; CONF_OLD=1 ;;
      GROUP) GROUP_LINES+=("$value") ;;
    esac
  done < "$1"
  if [ "${#GROUP_LINES[@]}" -eq 0 ] && [ -n "$count" ]; then
    GROUP_LINES=(":$count:")
  fi
}

# Check the groups in GROUP_LINES. If they are good, set GROUP_NAMES,
# GROUP_COUNTS and GROUP_LABELS (one entry per group, in normal form) and
# return 0. Else set GROUP_ERROR to the reason and return 1.
check_groups() {
  local line n=${#GROUP_LINES[@]} names=" "
  GROUP_NAMES=() GROUP_COUNTS=() GROUP_LABELS=() GROUP_ERROR=""
  if [ "$n" -eq 0 ]; then
    GROUP_ERROR="no GROUP line"
    return 1
  fi
  for line in "${GROUP_LINES[@]}"; do
    if ! split_group "$line"; then
      GROUP_ERROR="GROUP=$line (use GROUP=<name>:<count>:<labels>)"
      return 1
    fi
    if [ -z "$SG_NAME" ]; then
      if [ "$n" -gt 1 ]; then
        GROUP_ERROR="GROUP=$line (a group with no name must be the only group)"
        return 1
      fi
    elif ! check_group_name "$SG_NAME"; then
      GROUP_ERROR="GROUP=$line (bad group name)"
      return 1
    else
      case "$names" in
        *" $SG_NAME "*) GROUP_ERROR="GROUP=$line (the name is used twice)"; return 1 ;;
      esac
      names+="$SG_NAME "
    fi
    if ! check_count "$SG_COUNT"; then
      GROUP_ERROR="GROUP=$line (bad count)"
      return 1
    fi
    GROUP_COUNTS+=("$VALID")
    if ! check_group_labels "$SG_LABELS"; then
      GROUP_ERROR="GROUP=$line (bad labels)"
      return 1
    fi
    GROUP_LABELS+=("$VALID")
    GROUP_NAMES+=("$SG_NAME")
  done
}

# Write the settings to the file $1. Write a temporary file first and then
# rename it, so that an interrupted write never leaves a half file.
save_config() {
  local i
  {
    echo "# Settings of setup-runner-mac.sh. git ignores this file."
    echo "# Edit it, or run ./setup-runner-mac.sh --reconfigure to change it."
    echo "# LABELS go to all the runners. Each GROUP=<name>:<count>:<labels> line"
    echo "# is one group of runners; its labels go only to the runners of that group."
    echo "RUNNER_URL=$RUNNER_URL"
    echo "RUNNER_PREFIX=$RUNNER_PREFIX"
    echo "LABELS=$LABELS"
    echo "KEEP_AWAKE=$KEEP_AWAKE"
    for i in "${!GROUP_NAMES[@]}"; do
      echo "GROUP=${GROUP_NAMES[i]}:${GROUP_COUNTS[i]}:${GROUP_LABELS[i]}"
    done
    if [ -n "$AUTO_REREGISTER" ]; then echo "AUTO_REREGISTER=$AUTO_REREGISTER"; fi
    echo "# The watchdog alerts on a runner on GitHub whose name starts with none of"
    echo "# ALLOWED_PREFIXES (separated by commas). It runs ALERT_CMD with the message"
    echo "# as its last argument. Empty: no check, or no command."
    echo "ALLOWED_PREFIXES=$ALLOWED_PREFIXES"
    echo "ALERT_CMD=$ALERT_CMD"
    echo "# The watchdog also alerts if the disk has less free space than this, in GB."
    echo "# Empty: 20. 0: no check."
    echo "DISK_LOW_FREE_GB=$DISK_LOW_FREE_GB"
  } > "$1.tmp"
  mv "$1.tmp" "$1"
}

# ---------------------------------------------------------------------------
# Runner ids, directories and names

# Print the id of runner $2 of group $1 (the group name can be empty).
runner_id() {
  if [ -z "$1" ]; then printf '%s' "$2"; else printf '%s' "$1-$2"; fi
}

# Print the directory of runner id $1.
runner_dir() { printf '%s' "$HOME/actions-runner-$1"; }

# Print the name of runner id $1. Uses RUNNER_PREFIX.
runner_name() { printf '%s' "$RUNNER_PREFIX$1"; }

# Split the runner id $1. Set RID_GROUP (empty for the group with no name)
# and RID_N. Return 1 if $1 is not a runner id: the number must be 1 to 9
# digits with no leading zero, and the group name must pass check_group_name.
parse_runner_id() {
  local n group
  case "$1" in
    *[!0-9]*) group=${1%-*}; n=${1##*-}
              [ "$group" != "$1" ] || return 1
              check_group_name "$group" || return 1 ;;
    *) group=""; n=$1 ;;
  esac
  case "$n" in ''|0*|*[!0-9]*|??????????*) return 1 ;; esac
  RID_GROUP=$group
  RID_N=$n
}

# Print the ids of the runner directories on this host, one per line. Skip a
# directory whose suffix is not a runner id.
host_runner_ids() {
  local dir id
  for dir in "$HOME"/actions-runner-*; do
    [ -d "$dir" ] || continue
    id=${dir##*/actions-runner-}
    parse_runner_id "$id" || continue
    printf '%s\n' "$id"
  done
}

# Set WANTED_IDS to the ids of the runners that the groups want, in group
# order, and WANTED_GROUPS to the group index of each. Uses GROUP_NAMES and
# GROUP_COUNTS.
build_wanted() {
  local g n
  WANTED_IDS=() WANTED_GROUPS=()
  for g in "${!GROUP_NAMES[@]}"; do
    for ((n = 1; n <= GROUP_COUNTS[g]; n++)); do
      WANTED_IDS+=("$(runner_id "${GROUP_NAMES[g]}" "$n")")
      WANTED_GROUPS+=("$g")
    done
  done
}

# Return 0 if runner id $1 is in WANTED_IDS.
is_wanted() {
  local id
  for id in ${WANTED_IDS[@]+"${WANTED_IDS[@]}"}; do
    [ "$id" = "$1" ] && return 0
  done
  return 1
}

# Print the labels of the runners of group index $1: LABELS and the labels
# of the group, without duplicates.
group_runner_labels() {
  merge_labels "$LABELS" "${GROUP_LABELS[$1]}"
}

# ---------------------------------------------------------------------------
# Runner state on this host

# Newer runners also write .runner_migrated. config.sh refuses to configure a
# runner while .runner or .runner_migrated exists, so check both.
# Print the config file of runner id $1, or return 1 if the runner has none.
runner_config() {
  local f
  for f in .runner .runner_migrated; do
    if [ -f "$HOME/actions-runner-$1/$f" ]; then
      echo "$HOME/actions-runner-$1/$f"
      return 0
    fi
  done
  return 1
}

# Return 0 if runner id $1 is registered on this host.
is_configured() { runner_config "$1" >/dev/null; }

# Return 0 if the directory of runner id $1 holds a runner install (config.sh)
# or a runner registration. A directory such as ~/actions-runner-backup-1 has
# a runner id as its suffix, but it can hold other files.
has_runner() {
  [ -f "$(runner_dir "$1")/config.sh" ] || is_configured "$1"
}

# Return 0 if runner id $1 executes a job. Runner.Worker only exists while a
# runner executes a job. The pattern has no $HOME prefix, because the process
# path differs from $HOME if $HOME holds a symlink. After a self-update of the
# runner, bin is a symlink to bin.<version>, and the process can show either.
# If pgrep fails, print a warning and return 0: a job can run.
runner_busy() {
  local rc=0
  pgrep -u "$(id -u)" -f "/actions-runner-$1/bin[^/]*/Runner\.Worker" >/dev/null || rc=$?
  if [ "$rc" -gt 1 ]; then echo "pgrep failed (status $rc), so actions-runner-$1 counts as busy." >&2; fi
  [ "$rc" -ne 1 ]
}

# Print the LaunchAgent plist of runner id $1. svc.sh install writes the
# plist path to .service. Return 1 if the runner has no service.
runner_plist() {
  [ -f "$HOME/actions-runner-$1/.service" ] || return 1
  cat "$HOME/actions-runner-$1/.service"
}

# Print the LaunchAgent label of runner id $1. Return 1 if the runner has no
# service.
runner_agent_label() {
  local p
  p=$(runner_plist "$1") || return 1
  p=${p##*/}
  printf '%s' "${p%.plist}"
}

# Return 0 if the LaunchAgent with the label $1 is loaded.
agent_loaded() {
  launchctl print "gui/$(id -u)/$1" >/dev/null 2>&1
}

# ---------------------------------------------------------------------------
# The off file

# Return 0 if the runner name $1 is in the off file.
is_off() {
  [ -f "$OFF_FILE" ] && grep -qxF -- "$1" "$OFF_FILE"
}

# Add the runner name $1 to the off file.
off_add() {
  is_off "$1" && return 0
  mkdir -p "$STATE_DIR"
  printf '%s\n' "$1" >> "$OFF_FILE"
}

# Remove the runner name $1 from the off file.
off_remove() {
  local rc=0
  # Do not test with is_off first: it reads a grep error as "not in the file",
  # and the error then passes with no message.
  [ -f "$OFF_FILE" ] || return 0
  # grep -v returns 1 when no line is left; that is not an error here. A real
  # error (2) must not replace the off file with an empty one.
  grep -vxF -- "$1" "$OFF_FILE" > "$OFF_FILE.tmp" || rc=$?
  if [ "$rc" -gt 1 ]; then
    rm -f "$OFF_FILE.tmp"
    echo "Could not update $OFF_FILE" >&2
    return 1
  fi
  mv "$OFF_FILE.tmp" "$OFF_FILE"
}

# ---------------------------------------------------------------------------
# Keep-awake: no sleep, also with the lid closed

# Return 0 if launchd has the caffeinate daemon loaded. launchctl print of a
# system service needs no root.
caffeinate_loaded() {
  launchctl print "system/$CAFFEINATE_LABEL" >/dev/null 2>&1
}

# Return 0 if keep-awake is on: the caffeinate LaunchDaemon exists and launchd
# has it loaded.
keep_awake_active() {
  [ -f "$CAFFEINATE_PLIST" ] && caffeinate_loaded
}

# Return 0 if keep-awake is partly on: a power snapshot or the caffeinate
# daemon plist exists, or launchd has the daemon loaded, but keep_awake_active
# is false. An interrupted "on" or "off" leaves this state.
keep_awake_mixed() {
  ! keep_awake_active && { [ -f "$PMSET_SNAPSHOT" ] || [ -f "$CAFFEINATE_PLIST" ] || caffeinate_loaded; }
}

# Turn keep-awake on. Save the power settings first, unless a snapshot or
# the caffeinate daemon plist exists. Safe to run again. Uses sudo.
keep_awake_on() {
  local sd
  mkdir -p "$STATE_DIR"
  chmod 700 "$STATE_DIR"
  # If the caffeinate daemon exists with no snapshot, an older version of the
  # setup script changed the power settings already. A snapshot now holds the
  # keep-awake values, and keep_awake_off would restore them. Save no snapshot,
  # so that keep_awake_off runs "pmset restoredefaults".
  if [ ! -f "$PMSET_SNAPSHOT" ] && [ ! -f "$CAFFEINATE_PLIST" ]; then
    # pmset -g shows SleepDisabled (the disablesleep setting) only if it is set.
    sd=$(pmset -g | awk '$1 == "SleepDisabled" { print $2 }')
    case "$sd" in ''|*[!0-9]*) sd=0 ;; esac
    {
      echo "SleepDisabled $sd"
      pmset -g custom
    } > "$PMSET_SNAPSHOT.tmp"
    mv "$PMSET_SNAPSHOT.tmp" "$PMSET_SNAPSHOT"
    echo "Saved the power settings in $PMSET_SNAPSHOT"
  fi
  # disablesleep 1 is what lets a laptop stay awake with the lid closed and no
  # external display. Everything else is belt-and-suspenders.
  sudo pmset -a sleep 0 disksleep 0 displaysleep 2 disablesleep 1 \
    standby 0 autopoweroff 0 hibernatemode 0 powernap 0 womp 1 tcpkeepalive 1
  pmset -g | grep -E 'sleep|disablesleep|standby' || true

  # The caffeinate LaunchDaemon runs as root, before any login.
  sudo tee "$CAFFEINATE_PLIST" >/dev/null <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$CAFFEINATE_LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>/usr/bin/caffeinate</string>
    <string>-s</string>
    <string>-i</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
</dict>
</plist>
EOF
  sudo chown root:wheel "$CAFFEINATE_PLIST"
  sudo chmod 644 "$CAFFEINATE_PLIST"
  sudo launchctl bootout "system/$CAFFEINATE_LABEL" 2>/dev/null || true
  sudo launchctl bootstrap system "$CAFFEINATE_PLIST"
  echo "Keep-awake is on: the caffeinate LaunchDaemon runs."
}

# Set the AWAKE_KEYS and disablesleep back to the values in PMSET_SNAPSHOT.
# Set only the keys that the snapshot has, for each power source.
restore_power_settings() {
  local line key value src="" sd=0
  local -a bat=() ac=() ups=()
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      "Battery Power:"*) src=bat; continue ;;
      "AC Power:"*)      src=ac; continue ;;
      "UPS Power:"*)     src=ups; continue ;;
    esac
    read -r key value _ <<< "$line"
    # The file is data: use only whole numbers as values.
    case "$value" in ''|*[!0-9]*) continue ;; esac
    if [ -z "$src" ]; then
      [ "$key" = SleepDisabled ] && sd=$value
      continue
    fi
    case " $AWAKE_KEYS " in *" $key "*) ;; *) continue ;; esac
    case "$src" in
      bat) bat+=("$key" "$value") ;;
      ac)  ac+=("$key" "$value") ;;
      ups) ups+=("$key" "$value") ;;
    esac
  done < "$PMSET_SNAPSHOT"
  if [ "${#bat[@]}" -gt 0 ]; then sudo pmset -b "${bat[@]}"; fi
  if [ "${#ac[@]}" -gt 0 ]; then sudo pmset -c "${ac[@]}"; fi
  if [ "${#ups[@]}" -gt 0 ]; then sudo pmset -u "${ups[@]}"; fi
  sudo pmset -a disablesleep "$sd"
}

# Unload the caffeinate LaunchDaemon. Return 1 if it is still loaded.
stop_caffeinate() {
  local n
  sudo launchctl bootout "system/$CAFFEINATE_LABEL" 2>/dev/null || true
  # launchd can still list the daemon for a moment after the bootout.
  for n in 1 2 3 4 5; do
    caffeinate_loaded || return 0
    [ "$n" = 5 ] || sleep 1
  done
  echo "launchctl bootout failed for $CAFFEINATE_LABEL, so keep-awake is still on. Run this script again." >&2
  return 1
}

# Turn keep-awake off. Stop and remove the caffeinate LaunchDaemon, then
# restore the power settings from the snapshot. With no snapshot, if the
# daemon plist existed (an older version of the setup script set up the Mac),
# restore the pmset defaults. With no snapshot, no plist and no loaded daemon,
# change nothing. If the daemon does not stop, return 1 and change nothing
# else. Safe to run again. Uses sudo.
keep_awake_off() {
  local had_daemon=0 stopped=0
  if [ -f "$CAFFEINATE_PLIST" ]; then
    had_daemon=1
    stop_caffeinate || return 1
    sudo rm -f "$CAFFEINATE_PLIST"
    echo "Removed the caffeinate LaunchDaemon."
  elif caffeinate_loaded; then
    # The daemon is loaded with no plist: an earlier "off" removed the plist,
    # but its bootout failed (for example, a failed sudo password).
    stop_caffeinate || return 1
    stopped=1
    echo "Stopped the caffeinate LaunchDaemon."
  fi
  if [ -f "$PMSET_SNAPSHOT" ]; then
    restore_power_settings
    rm -f "$PMSET_SNAPSHOT"
    echo "Restored the power settings from before keep-awake."
  elif [ "$had_daemon" = 1 ]; then
    sudo pmset restoredefaults
    echo "No saved power settings, so the script ran 'sudo pmset restoredefaults'."
  elif [ "$stopped" = 0 ]; then
    echo "Keep-awake is off. Nothing to change."
  fi
}
