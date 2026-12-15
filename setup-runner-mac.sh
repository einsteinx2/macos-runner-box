#!/bin/bash
# setup-runner-mac.sh  (no gh, no account sign-in on this machine)
# One-time setup for a headless MacBook (lid closed, no display) as a
# dedicated GitHub Actions runner box.
#
# Run as the user that will own the runners; it sudos for the power settings
# and the caffeinate daemon. Safe to re-run — configured runners are skipped.
# A runner that GitHub deleted (after a long time offline) is registered again.
#
# Usage: ./setup-runner-mac.sh [--reconfigure] [runner-count]
#
# Settings: at the first run, the script asks for the runner URL, the runner
# count, the runner name prefix and the labels. It saves them in runner.conf
# next to this script. git ignores runner.conf, so a git pull keeps it. Later
# runs use the saved settings and ask nothing. To change them, pass
# --reconfigure (the saved values are the defaults), or edit runner.conf.
#
# A re-run reconciles the host to the runner count: it adds the missing
# runners and removes the runners with a number above the count. The
# runner-count argument overrides the saved count for one run; it is not saved.
# On a host with no saved count and no runners, it is the default of the
# count question.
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
# Watchdog token: a fine-grained PAT with ONLY
#   org runners:  Organization permissions -> Self-hosted runners: Read-only
#   repo runners: Repository permissions   -> Administration: Read-only
# The script prompts for it and stores it in ~/.runner-watchdog/token (mode 600).
# Pass WATCHDOG_TOKEN=... to skip the prompt; it replaces a stored token. If the
# file exists, the script uses it, and asks for a new token if GitHub rejects it.
# The script also uses this token to find the runners that GitHub deleted.
#
# Put runner-watchdog.sh next to this script.

set -euo pipefail

BIN_DIR="$HOME/bin"
AGENTS="$HOME/Library/LaunchAgents"
HERE="$(cd "$(dirname "$0")" && pwd)"
CONFIG="$HERE/runner.conf"
SETTINGS="RUNNER_URL RUNNER_COUNT RUNNER_PREFIX LABELS"

usage() {
  echo "Usage: $0 [--reconfigure] [runner-count]  (runner-count: a whole number, 1 or more)" >&2
  exit 2
}

# Rosetta changes the answer of uname -m in a translated shell, so ask the hardware.
if [ "$(sysctl -n hw.optional.arm64 2>/dev/null)" = 1 ]; then
  ARCH=osx-arm64; ARCH_LABEL=ARM64
else
  ARCH=osx-x64; ARCH_LABEL=X64
fi

# Print $1 without whitespace at its start and end (a CR of a CRLF line too).
trim() {
  printf '%s' "$1" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'
}

# Each check function tests the value $1. If the value is good, the function
# sets VALID to the value in its normal form and returns 0. Else it returns 1.
check_url() {
  local u=${1%/} re='^https://github\.com/[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)?$'
  u=${u%.git}
  case "$u" in https://*) ;; *) u="https://$u" ;; esac
  [[ $u =~ $re ]] || return 1
  VALID=$u
}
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
check_prefix() {
  local re='^[A-Za-z0-9._-]+$'
  [[ $1 =~ $re ]] || return 1
  VALID=$1
}
check_labels() {
  local v re='^[A-Za-z0-9._-]+(,[A-Za-z0-9._-]+)*$'
  # Turn "a, b" into "a,b".
  v=$(printf '%s' "$1" | sed 's/[[:space:]]*,[[:space:]]*/,/g')
  [[ $v =~ $re ]] || return 1
  VALID=$v
}
check_setting() {
  case "$1" in
    RUNNER_URL)    check_url "$2" ;;
    RUNNER_COUNT)  check_count "$2" ;;
    RUNNER_PREFIX) check_prefix "$2" ;;
    LABELS)        check_labels "$2" ;;
  esac
}

# Print URL $1 in its normal form, in lower case.
norm_url() {
  if check_url "$1"; then printf '%s' "$VALID"; else printf '%s' "$1"; fi \
    | tr '[:upper:]' '[:lower:]'
}
# Return 0 if the URLs $1 and $2 name the same org or repo. GitHub ignores
# the case of the names, so compare them in lower case.
same_url() { [ "$(norm_url "$1")" = "$(norm_url "$2")" ]; }

reconfigure=0
count_arg=""
for arg in "$@"; do
  case "$arg" in
    --reconfigure) reconfigure=1 ;;
    -*) usage ;;
    *) [ -z "$count_arg" ] || usage; count_arg=$arg ;;
  esac
done
if [ -n "$count_arg" ]; then
  check_count "$count_arg" || usage
  count_arg=$VALID
fi

# Newer runners also write .runner_migrated. config.sh refuses to configure a
# runner while .runner or .runner_migrated exists, so check both.
# Print the config file of runner $1, or return 1 if the runner has none.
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
is_configured() { runner_config "$1" >/dev/null; }

# Find the runners on this host. Set HOST_COUNT to the highest runner number,
# and HOST_URL and HOST_PREFIX to the URL and the name prefix of a registered
# runner (empty if there is none). They are the defaults on a host that a
# version of this script with settings in the script itself set up.
HOST_COUNT=0 HOST_URL="" HOST_PREFIX=""
for dir in "$HOME"/actions-runner-*; do
  [ -d "$dir" ] || continue
  i=${dir##*/actions-runner-}
  case "$i" in ''|*[!0-9]*) continue ;; esac
  if [ "$i" -gt "$HOST_COUNT" ]; then HOST_COUNT=$i; fi
  if [ -n "$HOST_URL" ] || ! f=$(runner_config "$i"); then continue; fi
  # The runner writes .runner with a UTF-8 BOM.
  reg=$(python3 -c '
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8-sig"))
print(d.get("gitHubUrl", ""))
print(d.get("agentName", ""))
' "$f" 2>/dev/null) || continue
  HOST_URL=$(printf '%s\n' "$reg" | head -1)
  name=$(printf '%s\n' "$reg" | tail -n +2)
  # Remove the runner number at the end of the name: air-m1-3 -> air-m1-.
  # Remove the number of the directory, so that a prefix that ends in a digit
  # (m1 -> m13) stays whole. If the name has another number, remove all the
  # digits at its end.
  case "$name" in
    *"$i") HOST_PREFIX=${name%"$i"} ;;
    *)     HOST_PREFIX=${name%"${name##*[!0-9]}"} ;;
  esac
done

# Print the default of setting $1 for a host with no saved value.
default_setting() {
  local host label
  case "$1" in
    RUNNER_URL) echo "$HOST_URL" ;;
    RUNNER_COUNT)
      # On a new host, the runner-count argument is the default.
      if [ "$HOST_COUNT" -gt 0 ]; then echo "$HOST_COUNT"
      elif [ -n "$count_arg" ]; then echo "$count_arg"
      else echo 4; fi ;;
    RUNNER_PREFIX)
      if [ -n "$HOST_PREFIX" ]; then echo "$HOST_PREFIX"; return; fi
      host=$(scutil --get LocalHostName 2>/dev/null || hostname -s)
      echo "$(printf '%s' "$host" | tr '[:upper:]' '[:lower:]')-" ;;
    LABELS)
      # The prefix without its last separator is a label. A prefix such as
      # "-" gives no label, so add none: an empty label fails the check.
      label=${RUNNER_PREFIX%[-_.]}
      echo "self-hosted,macOS,$ARCH_LABEL${label:+,$label}" ;;
  esac
}

# Ask for setting $1, with the default $2 (can be empty), until the answer
# passes the check. Store the answer in its normal form in the variable $1.
ask_setting() {
  local key=$1 default=$2 text hint value
  case "$key" in
    RUNNER_URL)
      text="GitHub URL of the runners (https://github.com/ORG or https://github.com/OWNER/REPO)"
      hint="Enter https://github.com/ORG or https://github.com/OWNER/REPO." ;;
    RUNNER_COUNT)
      text="Number of runners"
      hint="Enter a whole number, 1 or more." ;;
    RUNNER_PREFIX)
      text="Runner name prefix (the runners are <prefix>1, <prefix>2, ...)"
      hint="Use only letters, digits, '.', '_' and '-'." ;;
    LABELS)
      text="Runner labels, separated by commas"
      hint="Separate the labels with commas. Use only letters, digits, '.', '_' and '-' in a label." ;;
  esac
  if [ -n "$default" ]; then text+=" [$default]"; fi
  while :; do
    # At end of input, stop: without this, the loop never ends.
    if ! read -rp "$text: " value; then
      echo; echo "No input for: $key" >&2; exit 1
    fi
    value=$(trim "$value")
    [ -n "$value" ] || value=$default
    if [ -z "$value" ]; then
      echo "The answer is empty." >&2
    elif check_setting "$key" "$value"; then
      break
    else
      echo "$hint" >&2
    fi
  done
  printf -v "$key" '%s' "$VALID"
}

echo "== Settings ($CONFIG) =="
RUNNER_URL="" RUNNER_COUNT="" RUNNER_PREFIX="" LABELS=""
# Read KEY=value lines. Do not source the file: it is data, not code.
if [ -f "$CONFIG" ]; then
  while IFS='=' read -r key value || [ -n "$key" ]; do
    key=$(trim "$key")
    # Accept a value in quotes, as in KEY="value".
    value=$(trim "$value")
    value=${value#[\"\']}
    value=${value%[\"\']}
    case " $SETTINGS " in
      *" $key "*) printf -v "$key" '%s' "$value" ;;
    esac
  done < "$CONFIG"
fi

# Ask for each setting that is missing or bad, or for all of them with
# --reconfigure. A good saved value is the default of its question.
asked=0
for key in $SETTINGS; do
  value=${!key}
  if [ -n "$value" ] && check_setting "$key" "$value"; then
    printf -v "$key" '%s' "$VALID"
    [ "$reconfigure" = 1 ] || continue
    default=$VALID
  else
    if [ -n "$value" ]; then
      echo "runner.conf has a bad value: $key=$value" >&2
    fi
    default=$(default_setting "$key")
  fi
  ask_setting "$key" "$default"
  asked=1
done

if [ "$asked" = 1 ]; then
  {
    echo "# Settings of setup-runner-mac.sh. git ignores this file."
    echo "# Edit it, or run ./setup-runner-mac.sh --reconfigure to change it."
    for key in $SETTINGS; do
      echo "$key=${!key}"
    done
  } > "$CONFIG.tmp"
  mv "$CONFIG.tmp" "$CONFIG"
  echo "Saved the settings in $CONFIG"
fi

for key in $SETTINGS; do
  echo "  $key=${!key}"
done
if [ -n "$count_arg" ] && [ "$count_arg" != "$RUNNER_COUNT" ]; then
  echo "  RUNNER_COUNT=$count_arg for this run only (from the argument)"
  RUNNER_COUNT=$count_arg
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

echo "== Power: never sleep, even with the lid closed =="
# disablesleep 1 is what lets a laptop stay awake with the lid closed and no
# external display. Everything else is belt-and-suspenders.
sudo pmset -a sleep 0 disksleep 0 displaysleep 2 disablesleep 1 \
  standby 0 autopoweroff 0 hibernatemode 0 powernap 0 womp 1 tcpkeepalive 1
pmset -g | grep -E 'sleep|disablesleep|standby' || true

echo "== caffeinate LaunchDaemon (runs as root, before any login) =="
sudo tee /Library/LaunchDaemons/com.ben.caffeinate.plist >/dev/null <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>com.ben.caffeinate</string>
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
sudo chown root:wheel /Library/LaunchDaemons/com.ben.caffeinate.plist
sudo chmod 644 /Library/LaunchDaemons/com.ben.caffeinate.plist
sudo launchctl bootout system/com.ben.caffeinate 2>/dev/null || true
sudo launchctl bootstrap system /Library/LaunchDaemons/com.ben.caffeinate.plist

echo "== Watchdog token =="
TOKEN_DIR="$HOME/.runner-watchdog"
mkdir -p "$TOKEN_DIR"; chmod 700 "$TOKEN_DIR"
# WATCHDOG_TOKEN replaces a stored token, so a new token needs no prompt.
if [ -n "${WATCHDOG_TOKEN:-}" ]; then
  printf '%s\n' "$WATCHDOG_TOKEN" > "$TOKEN_DIR/token"
elif [ ! -s "$TOKEN_DIR/token" ]; then
  prompt_secret WATCHDOG_TOKEN "Watchdog PAT (read-only self-hosted runners)"
  printf '%s\n' "$WATCHDOG_TOKEN" > "$TOKEN_DIR/token"
fi
chmod 600 "$TOKEN_DIR/token"

# Set GITHUB_IDS to the IDs of all the runners in SCOPE, one per line, and
# API_CODE to the HTTP status of the last request. Return 1 if a request fails.
fetch_runner_ids() {
  local page=1 resp out total
  GITHUB_IDS=""
  while :; do
    resp=$(curl -sS --max-time 20 -w '\n%{http_code}' \
      -H "Authorization: Bearer $(tr -d '[:space:]' < "$TOKEN_DIR/token")" \
      -H "Accept: application/vnd.github+json" \
      -H "X-GitHub-Api-Version: 2022-11-28" \
      "https://api.github.com/$SCOPE/actions/runners?per_page=100&page=$page" 2>/dev/null) \
      || { API_CODE=000; return 1; }
    API_CODE=${resp##*$'\n'}
    [ "$API_CODE" = 200 ] || return 1
    # The first line is total_count. The other lines are the runner IDs.
    out=$(printf '%s' "${resp%$'\n'*}" | python3 -c '
import json, sys
d = json.load(sys.stdin)
print(d.get("total_count", 0))
for r in d.get("runners", []):
    print(r["id"])
') || { API_CODE=parse; return 1; }
    total=$(printf '%s\n' "$out" | head -1)
    GITHUB_IDS+="$(printf '%s\n' "$out" | tail -n +2)"$'\n'
    [ $((page * 100)) -ge "$total" ] && return 0
    page=$((page + 1))
  done
}

# A fine-grained PAT expires. If GitHub rejects the stored token, ask for a new one.
if ! fetch_runner_ids && { [ "$API_CODE" = 401 ] || [ "$API_CODE" = 403 ]; }; then
  echo "GitHub rejected the watchdog token (HTTP $API_CODE). It may have expired."
  prompt_secret WATCHDOG_TOKEN "New watchdog PAT (read-only self-hosted runners)"
  printf '%s\n' "$WATCHDOG_TOKEN" > "$TOKEN_DIR/token"
  fetch_runner_ids || true
fi
if [ "$API_CODE" != "200" ]; then
  echo "Token check failed: HTTP $API_CODE for $SCOPE/actions/runners (000 = GitHub unreachable, 401/403 = bad token, 404 = wrong SCOPE or missing permission)"
  exit 1
fi

# GitHub deletes a runner that stays offline for too long. The runner
# directory still holds the old registration, so the script cannot skip it.
# Return 0 if runner $1 is configured here but GitHub has no runner with its ID.
# Set REG_URL to the URL that the runner is registered for (empty if unknown).
is_deleted_on_github() {
  local runner_file reg id
  REG_URL=""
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

echo "== Runners =="
# Remove the runners with a number above RUNNER_COUNT.
extras=()
for dir in "$HOME"/actions-runner-*; do
  [ -d "$dir" ] || continue
  i=${dir##*/actions-runner-}
  case "$i" in ''|*[!0-9]*) continue ;; esac
  [ "$i" -gt "$RUNNER_COUNT" ] && extras+=("$i")
done

# Runner.Worker only exists while a runner executes a job. The pattern has no
# $HOME prefix, because the process path differs from $HOME if $HOME holds a symlink.
stop_if_busy() {
  if pgrep -u "$(id -u)" -f "/actions-runner-$1/bin/Runner\.Worker" >/dev/null; then
    echo "$RUNNER_PREFIX$1 is busy with a job. Wait for it to finish, then run this script again." >&2
    exit 1
  fi
}

if [ "${#extras[@]}" -gt 0 ]; then
  echo "Runners above the count of $RUNNER_COUNT, to remove: ${extras[*]/#/$RUNNER_PREFIX}"
fi

# Check all the extra runners before the script removes a runner.
need_remove_token=0
# The removal token must come from the URL that the runners are registered for.
remove_url=$RUNNER_URL
for i in ${extras[@]+"${extras[@]}"}; do
  dir="$HOME/actions-runner-$i"
  stop_if_busy "$i"
  # A runner that GitHub deleted needs no removal on GitHub.
  if is_configured "$i" && ! is_deleted_on_github "$i"; then
    need_remove_token=1
    if [ -n "$REG_URL" ]; then remove_url=$REG_URL; fi
  fi
done
if [ "$need_remove_token" = 1 ] && [ -z "${REMOVE_TOKEN:-}" ]; then
  prompt_secret REMOVE_TOKEN "Removal token for $remove_url"
fi

for i in ${extras[@]+"${extras[@]}"}; do
  name="$RUNNER_PREFIX$i"
  dir="$HOME/actions-runner-$i"
  # Check again. The runner can accept a job while the script waits for the token.
  stop_if_busy "$i"
  remove=0
  if is_configured "$i" && ! is_deleted_on_github "$i"; then remove=1; fi
  (
    cd "$dir"
    # svc.sh install writes .service, so the file shows that the LaunchAgent exists.
    if [ -f .service ]; then
      # Undo runners-stop.sh --persist. A disabled label blocks a later runner
      # with the same name.
      launchctl enable "gui/$(id -u)/$(basename "$(cat .service)" .plist)" || true
      ./svc.sh stop || true
      ./svc.sh uninstall
    fi
    if [ "$remove" = 1 ]; then
      ./config.sh remove --token "$REMOVE_TOKEN"
    fi
  )
  rm -rf "$dir"
  rm -f "$HOME/.runner-watchdog/$name.strikes"
  echo "removed $name"
done

# Latest version from the unauthenticated releases redirect (no API, no token).
VER=$(curl -fsSI https://github.com/actions/runner/releases/latest \
  | awk -F'/tag/v' 'tolower($0) ~ /^location:/ {print $2}' | tr -d '\r\n')
[ -n "$VER" ] || { echo "Could not determine runner version"; exit 1; }
TARBALL="/tmp/actions-runner-$ARCH-$VER.tar.gz"
# A download cut off by an earlier run leaves a truncated cache; discard it.
if [ -f "$TARBALL" ] && ! gzip -t "$TARBALL" 2>/dev/null; then
  echo "Cached $TARBALL is corrupt — downloading again"
  rm -f "$TARBALL"
fi
if [ ! -f "$TARBALL" ]; then
  # Download to a temporary name so an interrupted transfer never becomes the cache.
  curl -fsSL -o "$TARBALL.part" \
    "https://github.com/actions/runner/releases/download/v$VER/actions-runner-$ARCH-$VER.tar.gz"
  gzip -t "$TARBALL.part" || { echo "Downloaded runner tarball is corrupt"; rm -f "$TARBALL.part"; exit 1; }
  mv "$TARBALL.part" "$TARBALL"
fi

# Clear the local registration of each runner that GitHub deleted. The loop
# below then registers it again under the same name and keeps its files.
for i in $(seq 1 "$RUNNER_COUNT"); do
  is_deleted_on_github "$i" || continue
  name="$RUNNER_PREFIX$i"
  echo "$name is configured here, but GitHub deleted it — clearing the local registration"
  stop_if_busy "$i"
  (
    cd "$HOME/actions-runner-$i"
    # svc.sh install fails while the old plist exists, so remove the service too.
    if [ -f .service ]; then
      launchctl enable "gui/$(id -u)/$(basename "$(cat .service)" .plist)" || true
      ./svc.sh stop || true
      ./svc.sh uninstall
    fi
    rm -f .runner .runner_migrated .credentials .credentials_migrated \
      .credentials_rsaparams .service
  )
  rm -f "$HOME/.runner-watchdog/$name.strikes"
done

need_token=0
for i in $(seq 1 "$RUNNER_COUNT"); do
  is_configured "$i" || need_token=1
done
if [ "$need_token" = 1 ] && [ -z "${REG_TOKEN:-}" ]; then
  prompt_secret REG_TOKEN "Registration token for $RUNNER_URL"
fi

for i in $(seq 1 "$RUNNER_COUNT"); do
  name="$RUNNER_PREFIX$i"
  dir="$HOME/actions-runner-$i"
  # svc.sh install writes .service. A configured runner with no .service is
  # registered but has no LaunchAgent, because an earlier run failed after config.sh.
  configured=0
  if is_configured "$i"; then configured=1; fi
  if [ "$configured" = 1 ] && [ -f "$dir/.service" ]; then
    echo "$name already configured in $dir — skipping"
    continue
  fi
  if [ "$configured" = 1 ]; then
    echo "$name is registered but has no service — installing the service"
  else
    mkdir -p "$dir"
    tar xzf "$TARBALL" -C "$dir"
  fi
  (
    cd "$dir"
    if [ "$configured" = 0 ]; then
      ./config.sh --url "$RUNNER_URL" --token "$REG_TOKEN" --name "$name" \
        --labels "$LABELS" --unattended --replace
    fi
    ./svc.sh install    # creates ~/Library/LaunchAgents/actions.runner.<scope>.<name>.plist with KeepAlive
    ./svc.sh start
  )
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
launchctl bootout "gui/$(id -u)/com.ben.runner-watchdog" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$AGENTS/com.ben.runner-watchdog.plist"

echo
echo "Done. Check:"
echo "  launchctl list | grep -E 'actions.runner|com.ben'"
echo "  tail -f ~/Library/Logs/runner-watchdog.log"
