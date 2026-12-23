#!/bin/bash
# setup-runner-mac.sh  (no gh, no account sign-in on this machine)
# Setup of a MacBook as a GitHub Actions runner box: a headless box (lid
# closed, no display), or a dev Mac that also hosts runners.
#
# Run as the user that will own the runners; it sudos for the power settings
# and the caffeinate daemon. Safe to re-run — configured runners are skipped.
# A runner that GitHub deleted (after a long time offline) is registered again.
#
# Usage: ./setup-runner-mac.sh [--reconfigure] [--reregister]
#   --reconfigure  ask all the settings again (the saved values are the defaults)
#   --reregister   register each runner of this host again, to apply the labels
#
# Settings: at the first run, the script asks for the runner URL, the runner
# name prefix, the labels of all the runners, the runner groups, and whether
# the Mac stays awake. It saves them in runner.conf next to this script. git
# ignores runner.conf, so a git pull keeps it. Later runs use the saved
# settings and ask nothing. To change them, pass --reconfigure, or edit
# runner.conf. An old runner.conf with RUNNER_COUNT=N reads as one group of N
# runners with no name; the script then saves it in the new form.
#
# Runner groups: each group has a name, a count, and its own labels. The
# runners of group G are <prefix>G-1, <prefix>G-2, ... in ~/actions-runner-G-<n>.
# A group with no name (only as the only group) keeps the old layout:
# <prefix>1, <prefix>2, ... in ~/actions-runner-<n>. A re-run reconciles the
# host to the groups: it adds the missing runners and removes the runners that
# no group wants. Use runners-manage.sh to turn runners off and on for a time.
#
# Labels: each runner gets LABELS and the labels of its group. The script
# writes them to .runner-box-labels in the runner directory. If the labels
# change, a re-run registers the runner again with the new labels. A runner
# that an older version of this script registered has no such file; the
# script does not touch it and prints a warning. --reregister applies the labels.
#
# Runners that runners-manage.sh turned off (~/.runner-watchdog/off) stay off:
# the script installs their service, but does not start it.
#
# Keep-awake (KEEP_AWAKE=yes): no sleep, also with the lid closed. The script
# saves the power settings in ~/.runner-watchdog/pmset-before, then changes
# them and installs a caffeinate LaunchDaemon. With KEEP_AWAKE=no, it removes
# the daemon and restores the saved settings. If an older version of this
# script turned keep-awake on, there are no saved settings, so the script
# runs "sudo pmset restoredefaults".
#
# Registration tokens: generate them on your own machine, not here.
#   Org:  https://github.com/organizations/ORG/settings/actions/runners/new
#   Repo: https://github.com/OWNER/REPO/settings/actions/runners/new
#   (or: gh api -X POST orgs/ORG/actions/runners/registration-token --jq .token)
# They expire after 1 hour, and one token can register all the runners in
# that window. The script prompts for it; pass REG_TOKEN=... to skip the prompt.
#
# Removal tokens: only needed when the script removes runners. This is not the
# registration token. Get it from the "Remove" dialog of a runner on GitHub
#   (or: gh api -X POST orgs/ORG/actions/runners/remove-token --jq .token)
# It expires after 1 hour, and one token can remove all the extra runners in
# that window. The script prompts for it; pass REMOVE_TOKEN=... to skip the prompt.
#
# The script never stores the registration token or the removal token: it
# keeps them only in memory for one run.
#
# Watchdog token: a fine-grained PAT with ONLY
#   org runners:  Organization permissions -> Self-hosted runners: Read-only
#   repo runners: Repository permissions   -> Administration: Read-only
# The script prompts for it and stores it in ~/.runner-watchdog/token (mode 600).
# Pass WATCHDOG_TOKEN=... to skip the prompt; it replaces a stored token. If the
# file exists, the script uses it, and asks for a new token if GitHub rejects it.
# The script also uses this token to find the runners that GitHub deleted.
#
# Allowlist (ALLOWED_PREFIXES, ALERT_CMD in runner.conf): the script copies
# them to ~/.runner-watchdog/watchdog.conf. The watchdog then alerts on each
# runner on GitHub whose name starts with none of the prefixes. Empty: off.
# DISK_LOW_FREE_GB goes there too: the watchdog alerts if the disk gets full.
#
# Automatic re-registration (AUTO_REREGISTER=yes): a root LaunchDaemon
# (runner-reregister.sh) registers a runner that GitHub deleted again, with
# no user action. This script runs as the runner user, so it never installs
# the daemon, never runs a file of this folder as root, and never sees the
# token of the daemon. It prints the commands that install the daemon as
# root from a root-owned clone (install-daemon.sh). With AUTO_REREGISTER=no,
# it prints the command that removes the daemon. The first run and
# --reconfigure ask for it. While the daemon is installed, the script holds
# the lock of the daemon, so that the two never change the same runner at once.
#
# Disk cleanup: the script installs runner-cleanup.sh as a LaunchAgent. At
# login and once a day, it removes old files in the runner directories.
#
# Put runner-lib.sh, runner-watchdog.sh and runner-cleanup.sh next to this script.

set -euo pipefail
# Keep the tokens out of the environment of each child process. config.sh
# gets the registration or removal token only in its own environment.
export -n REG_TOKEN REMOVE_TOKEN WATCHDOG_TOKEN

BIN_DIR="$HOME/bin"
AGENTS="$HOME/Library/LaunchAgents"
HERE="$(cd "$(dirname "$0")" && pwd)"
CONFIG="$HERE/runner.conf"
SETTINGS="RUNNER_URL RUNNER_PREFIX LABELS KEEP_AWAKE"

usage() {
  echo "Usage: $0 [--reconfigure] [--reregister]" >&2
  exit 2
}

if [ ! -f "$HERE/runner-lib.sh" ]; then
  echo "Put runner-lib.sh next to this script." >&2
  exit 1
fi
# shellcheck source=runner-lib.sh
. "$HERE/runner-lib.sh"

# Rosetta changes the answer of uname -m in a translated shell, so ask the hardware.
if [ "$(sysctl -n hw.optional.arm64 2>/dev/null)" = 1 ]; then
  ARCH=osx-arm64; ARCH_LABEL=ARM64
else
  ARCH=osx-x64; ARCH_LABEL=X64
fi

reconfigure=0
reregister=0
for arg in "$@"; do
  case "$arg" in
    --reconfigure) reconfigure=1 ;;
    --reregister)  reregister=1 ;;
    -h|--help) echo "Usage: $0 [--reconfigure] [--reregister]"; exit 0 ;;
    -*) usage ;;
    *)
      echo "The runner-count argument is gone. Change the groups with --reconfigure" >&2
      echo "or in runner.conf. To turn runners off for a time, use runners-manage.sh." >&2
      usage ;;
  esac
done

# Print the registration (gitHubUrl, then agentName) in the config file $1.
# The runner writes .runner with a UTF-8 BOM.
read_registration() {
  python3 -c '
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8-sig"))
print(d.get("gitHubUrl", ""))
print(d.get("agentName", ""))
' "$1" 2>/dev/null
}

# Find the runners on this host. Set HOST_COUNT to the highest number of a
# runner of the old layout (~/actions-runner-<n>), and HOST_URL and
# HOST_PREFIX to the URL and the name prefix of a registered runner (empty if
# there is none). They are the defaults on a host that a version of this
# script with settings in the script itself set up.
HOST_COUNT=0 HOST_URL="" HOST_PREFIX=""
for i in $(host_runner_ids); do
  # A directory with no runner in it is not a runner of the old layout.
  has_runner "$i" || continue
  parse_runner_id "$i"
  if [ -z "$RID_GROUP" ] && [ "$RID_N" -gt "$HOST_COUNT" ]; then HOST_COUNT=$RID_N; fi
  if [ -n "$HOST_URL" ] || ! f=$(runner_config "$i"); then continue; fi
  reg=$(read_registration "$f") || continue
  HOST_URL=$(printf '%s\n' "$reg" | head -1)
  name=$(printf '%s\n' "$reg" | tail -n +2)
  # Remove the runner id at the end of the name: air-m1-3 -> air-m1-.
  # Remove the id of the directory, so that a prefix that ends in a digit
  # (m1 -> m13) stays whole. If the name has another number, remove all the
  # digits at its end.
  case "$name" in
    *"$i") HOST_PREFIX=${name%"$i"} ;;
    *)     HOST_PREFIX=${name%"${name##*[!0-9]}"} ;;
  esac
done

check_setting() {
  case "$1" in
    RUNNER_URL)    check_url "$2" ;;
    RUNNER_PREFIX) check_prefix "$2" ;;
    LABELS)        check_labels "$2" ;;
    KEEP_AWAKE|AUTO_REREGISTER) check_yes_no "$2" ;;
  esac
}

# Print the default of setting $1 for a host with no saved value.
default_setting() {
  local host label
  case "$1" in
    RUNNER_URL) echo "$HOST_URL" ;;
    RUNNER_PREFIX)
      if [ -n "$HOST_PREFIX" ]; then echo "$HOST_PREFIX"; return; fi
      host=$(scutil --get LocalHostName 2>/dev/null || hostname -s)
      echo "$(lower "$host")-" ;;
    LABELS)
      # The prefix without its last separator is a label. A prefix such as
      # "-" gives no label, so add none: an empty label fails the check.
      label=${RUNNER_PREFIX%[-_.]}
      echo "self-hosted,macOS,$ARCH_LABEL${label:+,$label}" ;;
    KEEP_AWAKE) echo yes ;;
    AUTO_REREGISTER) echo no ;;
  esac
}

# Ask for setting $1, with the default $2 (can be empty).
ask_setting() {
  local key=$1 text hint check
  case "$key" in
    RUNNER_URL)
      text="GitHub URL of the runners (https://github.com/ORG or https://github.com/OWNER/REPO)"
      hint="Enter https://github.com/ORG or https://github.com/OWNER/REPO."
      check=check_url ;;
    RUNNER_PREFIX)
      text="Runner name prefix (the runners are <prefix>1, ... or <prefix><group>-1, ...)"
      hint="Start with a letter, a digit or '_'. Then use only letters, digits, '.', '_' and '-'."
      check=check_prefix ;;
    LABELS)
      text="Labels for all runners, separated by commas"
      hint="Separate the labels with commas. Start a label with a letter, a digit or '_', then use only letters, digits, '.', '_' and '-'."
      check=check_labels ;;
    KEEP_AWAKE)
      text="Keep the Mac awake, also with the lid closed? (yes/no)"
      hint="Enter yes or no."
      check=check_yes_no ;;
    AUTO_REREGISTER)
      text="Register a runner that GitHub deleted again, with a root daemon and a separate token? An administrator installs it. (yes/no)"
      hint="Enter yes or no."
      check=check_yes_no ;;
  esac
  ask "$key" "$key" "$text" "$hint" "$check" "$2"
}

# The check of a group name answer. "-" (no name) is allowed only if there
# is one group. A name must not repeat a name of an earlier group.
check_name_answer() {
  if [ "$1" = - ]; then
    [ "$NGROUPS" -eq 1 ] || return 1
    VALID=""
    return 0
  fi
  check_group_name "$1" || return 1
  case " $ASKED_NAMES " in *" $1 "*) return 1 ;; esac
}

# Ask for the runner groups. Set GROUP_NAMES, GROUP_COUNTS and GROUP_LABELS.
# The defaults are the saved GROUP lines. With none, on a host of the old
# layout, the default is one group with no name of HOST_COUNT runners.
ask_groups() {
  local line i def_n def_name def_count def_labels hint a_name a_count a_labels
  local -a dn=() dc=() dl=()
  if [ "${#GROUP_LINES[@]}" -gt 0 ]; then
    for line in "${GROUP_LINES[@]}"; do
      if split_group "$line"; then
        dn+=("$SG_NAME"); dc+=("$SG_COUNT"); dl+=("$SG_LABELS")
      else
        dn+=(""); dc+=(""); dl+=("")
      fi
    done
  elif [ "$HOST_COUNT" -gt 0 ]; then
    dn=(""); dc=("$HOST_COUNT"); dl=("")
  fi
  def_n=${#dn[@]}
  [ "$def_n" -gt 0 ] || def_n=1
  ask NGROUPS GROUP "Number of runner groups" "Enter a whole number, 1 or more." \
    check_count "$def_n"
  GROUP_NAMES=() GROUP_COUNTS=() GROUP_LABELS=()
  ASKED_NAMES=""
  for ((i = 0; i < NGROUPS; i++)); do
    def_name="" def_count="" def_labels="-"
    if [ "$i" -lt "${#dn[@]}" ]; then
      def_name=${dn[i]:--}
      def_count=${dc[i]}
      def_labels=${dl[i]:--}
    fi
    # A new host: 4 runners in one group, as the older versions of this script.
    if [ -z "$def_count" ]; then
      if [ "$NGROUPS" -eq 1 ]; then def_count=4; else def_count=2; fi
    fi
    echo "Group $((i + 1)) of $NGROUPS:"
    hint="Start with a lower-case letter. Then use lower-case letters, digits and '-'. Use a new name for each group."
    a_name="" a_count="" a_labels=""
    if [ "$NGROUPS" -eq 1 ]; then
      ask a_name GROUP "  Name of the group (- = no name: runners <prefix>1, <prefix>2, ...)" \
        "$hint Or enter - for no name." check_name_answer "$def_name"
    else
      ask a_name GROUP "  Name of the group" "$hint" check_name_answer "$def_name"
    fi
    ASKED_NAMES+=" $a_name"
    ask a_count GROUP "  Number of runners in the group" "Enter a whole number, 1 or more." \
      check_count "$def_count"
    ask a_labels GROUP "  Labels for only these runners, separated by commas (- = none)" \
      "Separate the labels with commas. Start a label with a letter, a digit or '_', then use only letters, digits, '.', '_' and '-'. Or enter - for none." \
      check_group_labels "$def_labels"
    GROUP_NAMES+=("$a_name")
    GROUP_COUNTS+=("$a_count")
    GROUP_LABELS+=("$a_labels")
  done
}

# Ask for setting $1 if it is missing or bad, or with --reconfigure. A good
# saved value is the default of its question. Set asked to 1 if it asks.
settle_setting() {
  local key=$1 value default
  value=${!key}
  if [ -n "$value" ] && check_setting "$key" "$value"; then
    printf -v "$key" '%s' "$VALID"
    [ "$reconfigure" = 1 ] || return 0
    default=$VALID
  else
    if [ -n "$value" ]; then
      echo "runner.conf has a bad value: $key=$value" >&2
    fi
    default=$(default_setting "$key")
  fi
  ask_setting "$key" "$default"
  asked=1
}

echo "== Settings ($CONFIG) =="
load_config "$CONFIG"
asked=0
settle_setting RUNNER_URL
settle_setting RUNNER_PREFIX
settle_setting LABELS
if ! check_groups; then
  if [ "${#GROUP_LINES[@]}" -gt 0 ]; then
    echo "runner.conf has a bad value: $GROUP_ERROR" >&2
  fi
  ask_groups
  asked=1
elif [ "$reconfigure" = 1 ]; then
  ask_groups
  asked=1
fi
settle_setting KEEP_AWAKE
# With no AUTO_REREGISTER line, a run that asks nothing else keeps asking
# nothing, and the script does not change the daemon.
if [ -n "$AUTO_REREGISTER" ] || [ "$asked" = 1 ] || [ "$reconfigure" = 1 ]; then
  settle_setting AUTO_REREGISTER
fi
if ! check_prefixes "$ALLOWED_PREFIXES"; then
  echo "runner.conf has a bad value: ALLOWED_PREFIXES=$ALLOWED_PREFIXES (use prefixes separated by commas)" >&2
  exit 1
fi
ALLOWED_PREFIXES=$VALID
if ! check_disk_limit "$DISK_LOW_FREE_GB"; then
  echo "runner.conf has a bad value: DISK_LOW_FREE_GB=$DISK_LOW_FREE_GB (use a whole number of GB)" >&2
  exit 1
fi
DISK_LOW_FREE_GB=$VALID

# Save after a question, and save an old file (RUNNER_COUNT) in the new form.
if [ "$asked" = 1 ] || [ "$CONF_OLD" = 1 ]; then
  save_config "$CONFIG"
  echo "Saved the settings in $CONFIG"
fi

for key in $SETTINGS; do
  echo "  $key=${!key}"
done
for g in "${!GROUP_NAMES[@]}"; do
  echo "  GROUP=${GROUP_NAMES[g]}:${GROUP_COUNTS[g]}:${GROUP_LABELS[g]}"
done
for key in AUTO_REREGISTER ALLOWED_PREFIXES ALERT_CMD DISK_LOW_FREE_GB; do
  if [ -n "${!key}" ]; then echo "  $key=${!key}"; fi
done
if [ -n "${REREGISTER_TOKEN:-}" ]; then
  unset REREGISTER_TOKEN
  echo "Warning: the script ignores REREGISTER_TOKEN. A process of the runner user must never hold that token." >&2
  echo "  Revoke that token on GitHub. install-daemon.sh asks for a new one as root." >&2
fi

# The API path of the runners: orgs/ORG or repos/OWNER/REPO.
path=${RUNNER_URL#https://github.com/}
case "$path" in
  */*) SCOPE="repos/$path" ;;
  *)   SCOPE="orgs/$path" ;;
esac

# The script skips a runner that is registered, so a new URL or prefix does
# not change the runners that exist. Say so, so that the mismatch is not silent.
if [ -n "$HOST_URL" ] && ! same_url "$HOST_URL" "$RUNNER_URL"; then
  echo "Warning: the runners on this Mac are registered for $HOST_URL, not $RUNNER_URL." >&2
  echo "  The script registers only new runners for $RUNNER_URL." >&2
fi
if [ -n "$HOST_PREFIX" ] && [ "$HOST_PREFIX" != "$RUNNER_PREFIX" ]; then
  echo "Warning: the runners on this Mac have names that start with $HOST_PREFIX, not $RUNNER_PREFIX." >&2
  echo "  The script does not rename them, and the watchdog checks only $RUNNER_PREFIX* runners." >&2
fi

# Ask for a secret with the prompt $2 and store it in the variable $1. The
# input is hidden, so an empty paste is easy to miss: ask again until the
# answer is not empty. Remove whitespace, which a token never contains.
# The secret stays in memory only: never write it to a file.
prompt_secret() {
  local value
  while :; do
    # At end of input, stop: without this, the loop never ends.
    if ! read -rsp "$2: " value; then
      echo; echo "No input for: $2" >&2; exit 1
    fi
    echo
    value=$(printf '%s' "$value" | tr -d '[:space:]')
    [ -n "$value" ] && break
    echo "The answer is empty. Paste it again." >&2
  done
  printf -v "$1" '%s' "$value"
}

# Return 0 if launchd has the re-registration daemon loaded. launchctl print
# of a system service needs no root.
reregister_loaded() {
  launchctl print "system/$REREGISTER_LABEL" >/dev/null 2>&1
}

# Take the lock of the re-registration daemon for the run of this script.
# The daemon skips its runs while this script runs. Wait for a run of the
# daemon to finish.
DAEMON_LOCKED=0
take_daemon_lock() {
  local i
  for ((i = 0; i < 120; i++)); do
    if sudo shlock -f "$REREGISTER_LOCK" -p $$; then
      DAEMON_LOCKED=1
      return 0
    fi
    if [ "$i" = 0 ]; then echo "Waiting for a run of the re-registration daemon to finish..."; fi
    sleep 5
  done
  echo "The re-registration daemon still runs after 10 minutes. Run this script again later." >&2
  exit 1
}
# shlock also removes a lock whose process is gone, so a failed removal is no problem.
trap '[ "$DAEMON_LOCKED" = 0 ] || sudo -n rm -f "$REREGISTER_LOCK" 2>/dev/null || true' EXIT

if [ "$KEEP_AWAKE" = yes ]; then
  echo "== Power: never sleep, even with the lid closed =="
  keep_awake_on
else
  echo "== Power: normal sleep (KEEP_AWAKE=no) =="
  keep_awake_off
fi

# Take the lock before the script reads which runners GitHub has.
if [ -e "$REREGISTER_PLIST" ] || reregister_loaded; then
  take_daemon_lock
fi

echo "== Watchdog token =="
TOKEN_DIR="$STATE_DIR"
mkdir -p "$TOKEN_DIR"; chmod 700 "$TOKEN_DIR"
# WATCHDOG_TOKEN replaces a stored token, so a new token needs no prompt.
if [ -n "${WATCHDOG_TOKEN:-}" ]; then
  printf '%s\n' "$WATCHDOG_TOKEN" > "$TOKEN_DIR/token"
elif [ ! -s "$TOKEN_DIR/token" ]; then
  prompt_secret WATCHDOG_TOKEN "Watchdog PAT (read-only self-hosted runners)"
  printf '%s\n' "$WATCHDOG_TOKEN" > "$TOKEN_DIR/token"
fi
chmod 600 "$TOKEN_DIR/token"

# Set GITHUB_IDS to the IDs of all the runners in SCOPE and GITHUB_NAMES to
# their names in lower case, one per line, GITHUB_LIST to both (ID, tab,
# name), and API_CODE to the HTTP status of the last request. Return 1 if a
# request fails, or if the list is not complete and consistent (API_CODE is
# then parse, too-many or incomplete).
fetch_runner_ids() {
  local page=1 resp pages="" total out
  GITHUB_IDS="" GITHUB_NAMES="" GITHUB_LIST=""
  while :; do
    # curl reads the header from stdin, so the token is not on its command line.
    resp=$(printf 'header = "Authorization: Bearer %s"\n' "$(tr -d '[:space:]' < "$TOKEN_DIR/token")" \
      | curl -q -sS --max-time 20 -K - -w '\n%{http_code}' \
      -H "Accept: application/vnd.github+json" \
      -H "X-GitHub-Api-Version: 2022-11-28" \
      "https://api.github.com/$SCOPE/actions/runners?per_page=100&page=$page" 2>/dev/null) \
      || { API_CODE=000; return 1; }
    API_CODE=${resp##*$'\n'}
    [ "$API_CODE" = 200 ] || return 1
    pages+="${resp%$'\n'*}"$'\x1e'
    total=$(printf '%s' "${resp%$'\n'*}" | python3 -c '
import json, sys
t = json.load(sys.stdin)["total_count"]
assert type(t) is int
print(t)') || { API_CODE=parse; return 1; }
    [ $((page * 100)) -ge "$total" ] && break
    [ "$page" -lt 50 ] || { API_CODE=too-many; return 1; }
    page=$((page + 1))
  done
  out=$(printf '%s' "$pages" | python3 -c "$RUNNER_LIST_PY" 2>&1) \
    || { API_CODE=incomplete; echo "$out" >&2; return 1; }
  GITHUB_LIST=$out
  GITHUB_IDS=$(printf '%s\n' "$out" | cut -f1)
  GITHUB_NAMES=$(printf '%s\n' "$out" | cut -f2- | tr '[:upper:]' '[:lower:]')
}

# A fine-grained PAT expires. If GitHub rejects the stored token, ask for a new one.
if ! fetch_runner_ids && { [ "$API_CODE" = 401 ] || [ "$API_CODE" = 403 ]; }; then
  echo "GitHub rejected the watchdog token (HTTP $API_CODE). It may have expired."
  prompt_secret WATCHDOG_TOKEN "New watchdog PAT (read-only self-hosted runners)"
  printf '%s\n' "$WATCHDOG_TOKEN" > "$TOKEN_DIR/token"
  fetch_runner_ids || true
fi
case "$API_CODE" in
  200) ;;
  parse|incomplete) echo "The runner list of GitHub for $SCOPE is not complete or not valid. Run the script again later."; exit 1 ;;
  too-many) echo "GitHub has more than 5000 runners in $SCOPE; the script cannot read them all."; exit 1 ;;
  *) echo "Token check failed: HTTP $API_CODE for $SCOPE/actions/runners (000 = GitHub unreachable, 401/403 = bad token, 404 = wrong SCOPE or missing permission)"; exit 1 ;;
esac

# GitHub deletes a runner that stays offline for too long. The runner
# directory still holds the old registration, so the script cannot skip it.
# Return 0 if runner id $1 is configured here but GitHub has no runner with
# its ID. Set REG_ID to the ID and REG_URL to the URL of its registration
# (empty if unknown).
is_deleted_on_github() {
  local runner_file reg id
  REG_ID="" REG_URL=""
  runner_file=$(runner_config "$1") || return 1
  # The runner writes .runner with a UTF-8 BOM. If the file is unreadable,
  # keep the runner: a false "deleted" would clear a good registration.
  reg=$(python3 -c '
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8-sig"))
print(d["agentId"])
print(d.get("gitHubUrl", ""))
' "$runner_file" 2>/dev/null) || return 1
  id=$(printf '%s\n' "$reg" | head -1)
  case "$id" in ''|*[!0-9]*) return 1 ;; esac
  REG_ID=$id
  REG_URL=$(printf '%s\n' "$reg" | tail -n +2)
  # GITHUB_IDS holds only the runners of RUNNER_URL. A runner that is
  # registered for another URL is not in it, but GitHub did not delete it.
  # Keep that runner: a false "deleted" would clear a good registration.
  if [ -n "$REG_URL" ] && ! same_url "$REG_URL" "$RUNNER_URL"; then
    return 1
  fi
  # A here-string, not a pipe: with pipefail, an early grep -q exit can make
  # the pipe fail and mark a live runner as deleted.
  ! grep -qx "$id" <<< "$GITHUB_IDS"
}

stop_if_busy() {
  if runner_busy "$1"; then
    echo "$(runner_name "$1") is busy with a job. Wait for it to finish, then run this script again." >&2
    exit 1
  fi
}

# Print the runner names of the ids $@, separated by spaces.
names_of() {
  local id out=""
  for id in "$@"; do out+="${out:+ }$(runner_name "$id")"; done
  printf '%s' "$out"
}

# Remove the LaunchAgent of runner id $1, if it has one.
uninstall_service() {
  local dir label plist uid
  dir=$(runner_dir "$1")
  label=$(runner_agent_label "$1") || return 0
  uid=$(id -u)
  # Undo runners-stop.sh --persist and runners-manage.sh. A disabled label
  # blocks a later runner with the same name.
  launchctl enable "gui/$uid/$label" || true
  plist=$(cat "$dir/.service")
  if ! agent_loaded "$label" && [ "${plist#"$AGENTS"/}" != "$plist" ]; then
    # svc.sh uninstall unloads the service first, which can fail for a
    # service that is not loaded (a runner that is off). Remove the files
    # that svc.sh uninstall removes.
    rm -f "$plist" "$dir/.service"
    return 0
  fi
  (
    cd "$dir"
    ./svc.sh stop || true
    ./svc.sh uninstall
  )
}

# Clear the local registration of runner id $1. The registration loop then
# registers it again under the same name (config.sh --replace) and keeps its
# files.
clear_registration() {
  local dir f
  dir=$(runner_dir "$1")
  # svc.sh install fails while the old plist exists, so remove the service too.
  uninstall_service "$1"
  for f in $REG_FILES "$LABELS_FILE"; do
    rm -f "$dir/$f"
  done
  rm -f "$STATE_DIR/$(runner_name "$1").strikes"
}

echo "== Runners =="
build_wanted

# The runners on this host that no group wants: remove them.
extras=()
for id in $(host_runner_ids); do
  is_wanted "$id" && continue
  # Remove only a runner install or a runner registration. A directory such as
  # ~/actions-runner-backup-1 with other files in it is not ours to delete.
  if ! has_runner "$id"; then
    echo "Skipping $(runner_dir "$id"): it has no runner in it" >&2
    continue
  fi
  extras+=("$id")
done

# The runners to register again: GitHub deleted them, their labels changed,
# or --reregister. A runner of another URL keeps its registration. Only a
# runner in "replace" still has its registration on GitHub: config.sh gets
# --replace for it and for no other runner.
rereg=() replace=() unknown=() other_url=() not_ours=()
for k in "${!WANTED_IDS[@]}"; do
  id=${WANTED_IDS[k]}
  is_configured "$id" || continue
  name=$(runner_name "$id")
  if is_deleted_on_github "$id"; then
    echo "$name is configured here, but GitHub deleted it — registering it again"
    rereg+=("$id")
    continue
  fi
  labels=$(group_runner_labels "${WANTED_GROUPS[k]}")
  lf="$(runner_dir "$id")/$LABELS_FILE"
  changed=0
  if [ "$reregister" = 1 ]; then
    changed=1
  elif [ -f "$lf" ]; then
    [ "$(cat "$lf")" = "$labels" ] || changed=1
  fi
  if [ "$changed" = 0 ]; then
    [ -f "$lf" ] || unknown+=("$id")
    continue
  fi
  if [ -n "$REG_URL" ] && ! same_url "$REG_URL" "$RUNNER_URL"; then
    other_url+=("$id")
  elif [ "$(github_name_of "$REG_ID")" != "$(lower "$name")" ]; then
    # --replace takes the name on GitHub. Take it only from the runner that
    # this directory registered: after a new prefix, or with a registration
    # that is not readable, the name can belong to another host's runner.
    not_ours+=("$name")
  elif [ "$reregister" = 1 ]; then
    echo "$name: registering it again (--reregister)"
    rereg+=("$id") replace+=("$id")
  else
    echo "$name: the labels changed to $labels — registering it again"
    rereg+=("$id") replace+=("$id")
  fi
done
if [ "${#unknown[@]}" -gt 0 ]; then
  echo "Warning: the labels of these runners are unknown (an older version of this script registered them): $(names_of "${unknown[@]}")" >&2
  echo "  Run ./setup-runner-mac.sh --reregister to apply the labels." >&2
fi
if [ "${#other_url[@]}" -gt 0 ]; then
  echo "Warning: these runners are registered for another URL, so the script does not register them again: $(names_of "${other_url[@]}")" >&2
fi

if [ "${#extras[@]}" -gt 0 ]; then
  echo "Runners that no group wants, to remove: $(names_of "${extras[@]}")"
fi

# Check all the runners to remove or register again before the first change.
for id in ${extras[@]+"${extras[@]}"} ${rereg[@]+"${rereg[@]}"}; do
  stop_if_busy "$id"
done

need_remove_token=0
# The removal token must come from the URL that the runners are registered for.
remove_url=$RUNNER_URL
for id in ${extras[@]+"${extras[@]}"}; do
  # A runner that GitHub deleted needs no removal on GitHub.
  if is_configured "$id" && ! is_deleted_on_github "$id"; then
    need_remove_token=1
    if [ -n "$REG_URL" ]; then remove_url=$REG_URL; fi
  fi
done

need_token=0
[ "${#rereg[@]}" -eq 0 ] || need_token=1
for id in "${WANTED_IDS[@]}"; do
  is_configured "$id" || need_token=1
done

# Return 0 if runner id $1 is in "replace".
in_replace() {
  local r
  for r in ${replace[@]+"${replace[@]}"}; do [ "$r" = "$1" ] && return 0; done
  return 1
}

# A runner that the script registers with no --replace needs a free name. A
# runner with the name on GitHub can be another host's runner: never take it.
taken=()
for id in "${WANTED_IDS[@]}"; do
  if is_configured "$id"; then
    case " ${rereg[*]-} " in *" $id "*) ;; *) continue ;; esac
    in_replace "$id" && continue
  fi
  name=$(runner_name "$id")
  if grep -qxF -- "$(lower "$name")" <<< "$GITHUB_NAMES"; then taken+=("$name"); fi
done
if [ "${#not_ours[@]}" -gt 0 ]; then
  echo "The registration on this Mac of these runners has another name on GitHub, or is not readable: ${not_ours[*]}" >&2
  echo "  The script does not replace a runner on GitHub that it cannot match to this Mac. Check the runners on GitHub." >&2
  exit 1
fi
if [ "${#taken[@]}" -gt 0 ]; then
  echo "GitHub has a runner with the name of these runners already: ${taken[*]}" >&2
  echo "  If it is a leftover of this Mac, remove it on GitHub (Settings > Actions > Runners), then run this script again." >&2
  exit 1
fi

# Ask for the tokens before the first change, so that a missing token
# changes nothing. The tokens stay in memory only.
if [ "$need_remove_token" = 1 ] && [ -z "${REMOVE_TOKEN:-}" ]; then
  prompt_secret REMOVE_TOKEN "Removal token for $remove_url"
fi
if [ "$need_token" = 1 ] && [ -z "${REG_TOKEN:-}" ]; then
  prompt_secret REG_TOKEN "Registration token for $RUNNER_URL"
fi

# Latest version from the unauthenticated releases redirect (no API, no token).
VER=$(curl -q -fsSI https://github.com/actions/runner/releases/latest \
  | awk -F'/tag/v' 'tolower($0) ~ /^location:/ {print $2}' | tr -d '\r\n')
[ -n "$VER" ] || { echo "Could not determine runner version"; exit 1; }
TARBALL="/tmp/actions-runner-$ARCH-$VER.tar.gz"
# The release notes give the SHA-256 of each package (unauthenticated API).
SHA=$(curl -q -fsS --max-time 20 "https://api.github.com/repos/actions/runner/releases/tags/v$VER" \
  | python3 -c '
import json, re, sys
a = sys.argv[1]
m = re.search(r"<!-- BEGIN SHA %s -->([0-9a-f]{64})<!-- END SHA %s -->" % (a, a),
              json.load(sys.stdin).get("body") or "")
print(m.group(1) if m else "")
' "$ARCH") || SHA=""
[ -n "$SHA" ] || { echo "Could not get the SHA-256 of the runner package v$VER"; exit 1; }
sha_ok() { [ "$(shasum -a 256 "$1" | awk '{print $1}')" = "$SHA" ]; }
# A download cut off by an earlier run leaves a truncated cache; discard it.
if [ -f "$TARBALL" ] && ! sha_ok "$TARBALL"; then
  echo "Cached $TARBALL is corrupt — downloading again"
  rm -f "$TARBALL"
fi
if [ ! -f "$TARBALL" ]; then
  # Download to a temporary name so an interrupted transfer never becomes the cache.
  curl -q -fsSL -o "$TARBALL.part" \
    "https://github.com/actions/runner/releases/download/v$VER/actions-runner-$ARCH-$VER.tar.gz"
  sha_ok "$TARBALL.part" || { echo "The SHA-256 of the downloaded runner package is wrong"; rm -f "$TARBALL.part"; exit 1; }
  mv "$TARBALL.part" "$TARBALL"
fi

for id in ${extras[@]+"${extras[@]}"}; do
  name=$(runner_name "$id")
  dir=$(runner_dir "$id")
  # Check again. The runner can accept a job while the script waits for the token.
  stop_if_busy "$id"
  remove=0
  if is_configured "$id" && ! is_deleted_on_github "$id"; then remove=1; fi
  uninstall_service "$id"
  if [ "$remove" = 1 ]; then
    # The runner reads the token from its environment, not from its command line.
    (cd "$dir" && ACTIONS_RUNNER_INPUT_TOKEN=$REMOVE_TOKEN ./config.sh remove)
  fi
  rm -rf "$dir"
  rm -f "$STATE_DIR/$name.strikes"
  off_remove "$name"
  echo "removed $name"
done

for id in ${rereg[@]+"${rereg[@]}"}; do
  stop_if_busy "$id"
  clear_registration "$id"
done

uid=$(id -u)
off_names=()
for k in "${!WANTED_IDS[@]}"; do
  id=${WANTED_IDS[k]}
  name=$(runner_name "$id")
  dir=$(runner_dir "$id")
  off=0
  if is_off "$name"; then off=1; off_names+=("$name"); fi
  # svc.sh install writes .service. A configured runner with no .service, or
  # with a .service whose plist is gone, is registered but has no LaunchAgent:
  # an earlier run failed after config.sh, or the plist was removed.
  configured=0 has_service=0
  if is_configured "$id"; then configured=1; fi
  if plist=$(runner_plist "$id") && [ -f "$plist" ]; then has_service=1; fi
  if [ "$configured" = 1 ] && [ "$has_service" = 1 ]; then
    echo "$name already configured in $dir — skipping"
    # runners-manage.sh disabled it already. Disable it again, in case.
    if [ "$off" = 1 ]; then
      launchctl disable "gui/$uid/$(runner_agent_label "$id")"
    fi
    continue
  fi
  if [ "$configured" = 1 ]; then
    echo "$name is registered but has no service — installing the service"
  else
    mkdir -p "$dir"
    tar xzf "$TARBALL" -C "$dir"
  fi
  labels=$(group_runner_labels "${WANTED_GROUPS[k]}")
  replace_arg=()
  if in_replace "$id"; then replace_arg=(--replace); fi
  (
    cd "$dir"
    if [ "$configured" = 0 ]; then
      # The runner reads the token from its environment, not from its command line.
      ACTIONS_RUNNER_INPUT_TOKEN=$REG_TOKEN ./config.sh --url "$RUNNER_URL" --name "$name" \
        --labels "$labels" --unattended ${replace_arg[@]+"${replace_arg[@]}"}
      printf '%s\n' "$labels" > "$LABELS_FILE"
    fi
    # A .service with no plist: svc.sh install writes both again.
    rm -f .service
    ./svc.sh install    # creates ~/Library/LaunchAgents/actions.runner.<scope>.<name>.plist with KeepAlive
  )
  if [ "$off" = 1 ]; then
    # runners-manage.sh turned this runner off: keep it off, also after a reboot.
    launchctl disable "gui/$uid/$(runner_agent_label "$id")"
    echo "$name is off (runners-manage.sh) — service installed, not started"
  else
    (cd "$dir" && ./svc.sh start)
  fi
done

echo "== Watchdog LaunchAgent (every 2 minutes) =="
mkdir -p "$BIN_DIR" "$AGENTS" "$HOME/Library/Logs"
cp "$HERE/runner-watchdog.sh" "$BIN_DIR/runner-watchdog.sh"
chmod +x "$BIN_DIR/runner-watchdog.sh"
sed -i '' \
  -e "s|^SCOPE=.*|SCOPE=\"$SCOPE\"|" \
  -e "s|^PREFIX=.*|PREFIX=\"$RUNNER_PREFIX\"|" \
  "$BIN_DIR/runner-watchdog.sh"

cat > "$AGENTS/com.ben.runner-watchdog.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>com.ben.runner-watchdog</string>
  <key>ProgramArguments</key>
  <array><string>$BIN_DIR/runner-watchdog.sh</string></array>
  <key>StartInterval</key><integer>120</integer>
  <key>RunAtLoad</key><true/>
  <key>StandardOutPath</key><string>$HOME/Library/Logs/runner-watchdog.out</string>
  <key>StandardErrorPath</key><string>$HOME/Library/Logs/runner-watchdog.err</string>
</dict>
</plist>
EOF
# The watchdog reads its settings as data from this file.
printf 'ALLOWED_PREFIXES=%s\nALERT_CMD=%s\nDISK_LOW_FREE_GB=%s\n' \
  "$ALLOWED_PREFIXES" "$ALERT_CMD" "$DISK_LOW_FREE_GB" > "$WATCHDOG_CONF.tmp"
mv "$WATCHDOG_CONF.tmp" "$WATCHDOG_CONF"
launchctl bootout "gui/$(id -u)/com.ben.runner-watchdog" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$AGENTS/com.ben.runner-watchdog.plist"

echo "== Cleanup LaunchAgent (at login and once a day) =="
cp "$HERE/runner-cleanup.sh" "$BIN_DIR/runner-cleanup.sh"
chmod +x "$BIN_DIR/runner-cleanup.sh"
# launchd starts a run that the Mac slept through when it wakes. RunAtLoad
# covers a Mac that is off at that time.
cat > "$AGENTS/com.ben.runner-cleanup.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>com.ben.runner-cleanup</string>
  <key>ProgramArguments</key>
  <array><string>$BIN_DIR/runner-cleanup.sh</string></array>
  <key>StartCalendarInterval</key>
  <dict><key>Hour</key><integer>4</integer><key>Minute</key><integer>30</integer></dict>
  <key>RunAtLoad</key><true/>
  <key>ProcessType</key><string>Background</string>
  <key>StandardOutPath</key><string>$HOME/Library/Logs/runner-cleanup.out</string>
  <key>StandardErrorPath</key><string>$HOME/Library/Logs/runner-cleanup.err</string>
</dict>
</plist>
EOF
launchctl bootout "gui/$(id -u)/com.ben.runner-cleanup" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$AGENTS/com.ben.runner-cleanup.plist"

# The daemon runs root code. This script runs as the runner user, so it only
# prints the commands: an administrator runs them, with the commit that they
# checked.
print_daemon_steps() {
  echo "  Run these commands in a terminal of an administrator account"
  echo "  (the first time: sudo -H /usr/bin/git clone <URL of this repo> $REREGISTER_SRC):"
  echo "    sudo -H /usr/bin/git -C $REREGISTER_SRC fetch"
  echo "    sudo -H /usr/bin/git -C $REREGISTER_SRC log --oneline -5 origin/HEAD"
  echo "    sudo -H /usr/bin/git -C $REREGISTER_SRC checkout --detach <the commit that you checked>"
  echo "    sudo -H $REREGISTER_SRC/install-daemon.sh $(id -un) $CONFIG"
}

case "$AUTO_REREGISTER" in
  yes)
    echo "== Re-registration daemon =="
    if reregister_loaded; then
      echo "  The daemon runs. After a change of the URL, the prefix, the labels or the groups, install it again."
    else
      echo "  The daemon is not installed."
    fi
    print_daemon_steps ;;
  no)
    if [ -e "$REREGISTER_PLIST" ] || reregister_loaded; then
      echo "== Re-registration daemon =="
      echo "  AUTO_REREGISTER=no, but the daemon is installed. To remove it and its token:"
      echo "    sudo -H $REREGISTER_SRC/install-daemon.sh --remove"
      echo "  Then revoke the token on GitHub."
    fi ;;
esac

echo
if [ "${#off_names[@]}" -gt 0 ]; then
  echo "Off (runners-manage.sh turns them on): ${off_names[*]}"
fi
echo "Done. Check:"
echo "  launchctl list | grep -E 'actions.runner|com.ben'"
echo "  tail -f ~/Library/Logs/runner-watchdog.log ~/Library/Logs/runner-cleanup.log"
