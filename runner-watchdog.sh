#!/bin/bash
# runner-watchdog.sh  (scoped read-only PAT, no gh)
#
# Asks GitHub which of our self-hosted runners are "offline" and restarts their
# launchd services. This catches the stuck state where Runner.Listener is alive
# locally but has lost its session with GitHub. A runner whose LaunchAgent is
# not loaded (turned off with runners-manage.sh, or stopped with
# runners-stop.sh) is skipped.
#
# It also clears the DNS cache if a GitHub server has a certificate for another
# name: macOS can keep a wrong address, and then each job and each restart fails.
# This needs a command that runs as root (README, "A wrong address in the DNS cache").
#
# Allowlist: if ~/.runner-watchdog/watchdog.conf sets ALLOWED_PREFIXES (runner
# name prefixes, separated by commas), the watchdog alerts once on each runner
# on GitHub whose name starts with none of them. It logs the alert and runs
# ALERT_CMD (a shell command) with the message as its last argument. The
# names that it alerted on are in ~/.runner-watchdog/alerted. setup-runner-mac.sh
# writes watchdog.conf from runner.conf.
#
# Low disk: if the free space on the disk of the home directory is under
# DISK_LOW_FREE_GB (watchdog.conf; 20 if empty, 0 = no check), the watchdog
# alerts once in the same way. ~/.runner-watchdog/disk-low marks the alert.
# While the disk is fine, the same file has the name disk-ok: a full disk can
# refuse a new file, but a rename needs no space for one.
#
# Token: a fine-grained PAT stored in ~/.runner-watchdog/token (mode 600).
#   Org runners:  Organization permissions -> "Self-hosted runners: Read-only"
#   Repo runners: Repository permissions   -> "Administration: Read-only"
# Nothing else. The token can list runners and that's all.
#
# Runs as a LaunchAgent every 2 minutes (see setup-runner-mac.sh).
# Needs python3 (present once Xcode Command Line Tools are installed).

set -u

SCOPE="orgs/YOUR_ORG"      # or "repos/OWNER/REPO" — overwritten by setup script
PREFIX="air-m1-"           # only touch runners whose name starts with this
STRIKES=2                  # consecutive offline checks before restarting

STATE="$HOME/.runner-watchdog"
TOKEN_FILE="$STATE/token"
CONF_FILE="$STATE/watchdog.conf"
ALERTED_FILE="$STATE/alerted"
DISK_LOW_FILE="$STATE/disk-low"
DISK_OK_FILE="$STATE/disk-ok"
LOG="$HOME/Library/Logs/runner-watchdog.log"
REREGISTER_PLIST=/Library/LaunchDaemons/com.ben.runner-reregister.plist
ALLOWED_PREFIXES=""
ALERT_CMD=""
DISK_LOW_FREE_GB=""
DNS_RESET=/usr/local/sbin/reset-dns-cache
# The servers that a runner needs to get and to run a job.
GITHUB_HOSTS="github.com api.github.com codeload.github.com broker.actions.githubusercontent.com launch.actions.githubusercontent.com
  run.actions.githubusercontent.com results-receiver.actions.githubusercontent.com"

log() { echo "$(date '+%F %T') $*" >> "$LOG"; }

# Return 0 if the certificate of the host $1 is for another name, 1 if the
# host is correct, and 2 if there is no answer to that (no network, or another
# TLS fault, which a DNS reset cannot repair). curl looks the name up as the
# runner does, in the system cache.
wrong_name() {
  local msg
  msg=$(curl -q -s -I -o /dev/null --connect-timeout 5 --max-time 8 -w '%{errormsg}' "https://$1/") && return 1
  # The message names the host, so a wrong certificate of a proxy does not count.
  case "$msg" in *"subject name"*match*"'$1'"*) return 0 ;; esac
  return 2
}

# Print the servers that GitHub chose for the last jobs, such as
# run-actions-2-azure-eastus.actions.githubusercontent.com. They change, so read
# them from the newest logs of each runner on this Mac.
job_hosts() {
  local dir kind f newest
  for dir in "$HOME"/actions-runner-*/_diag; do
    for kind in Runner Worker; do
      newest=""
      # The names hold the time, so the last one is the newest.
      for f in "$dir/$kind"_*.log; do
        if [ -f "$f" ]; then newest=$f; fi
      done
      if [ -n "$newest" ]; then tail -n 3000 "$newest"; fi
    done
  done | grep -oE '(run-actions|pipelines)[a-z0-9-]*\.actions\.githubusercontent\.com' | sort -u | head -8
}

# Clear the DNS cache if it holds a wrong address for a GitHub server.
fix_dns() {
  local host bad="" rc=0
  for host in $GITHUB_HOSTS $(job_hosts); do
    if wrong_name "$host"; then bad=$host; break; fi
  done
  [ -n "$bad" ] || return 0
  if [ ! -x "$DNS_RESET" ]; then
    log "$bad: certificate of another server, perhaps a wrong address in the DNS cache; $DNS_RESET is missing (see the README)"
    return 0
  fi
  log "$bad: certificate of another server, clearing the DNS cache"
  if ! sudo -n "$DNS_RESET" >/dev/null 2>&1; then
    log "could not clear the DNS cache; check the sudo rule for $DNS_RESET (see the README)"
    return 0
  fi
  sleep 2
  wrong_name "$bad" || rc=$?
  case "$rc" in
    0) log "$bad: still wrong after the DNS reset; trying again at the next check" ;;
    1) log "$bad: correct after the DNS reset" ;;
    *) log "$bad: no answer after the DNS reset" ;;
  esac
}

# Read ALLOWED_PREFIXES, ALERT_CMD and DISK_LOW_FREE_GB from the file $1
# (KEY=value lines).
# The file is data: never source it.
read_conf() {
  local line
  [ -f "$1" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case "${line%%=*}" in
      ALLOWED_PREFIXES) ALLOWED_PREFIXES=${line#*=} ;;
      ALERT_CMD)        ALERT_CMD=${line#*=} ;;
      DISK_LOW_FREE_GB) DISK_LOW_FREE_GB=${line#*=} ;;
    esac
  done < "$1"
}

# Get all the runners of SCOPE. Set PAGES to the pages of the API response,
# separated by the character 0x1e (JSON never holds it unescaped), and
# API_CODE to the HTTP status of the last request. Return 1 if a request fails.
fetch_pages() {
  local page=1 resp body total
  PAGES=""
  while :; do
    # curl reads the header from stdin, so the token is not on its command line.
    resp=$(printf 'header = "Authorization: Bearer %s"\n' "$TOKEN" \
      | curl -q -sS --max-time 20 -K - -w '\n%{http_code}' \
        -H "Accept: application/vnd.github+json" \
        -H "X-GitHub-Api-Version: 2022-11-28" \
        "https://api.github.com/$SCOPE/actions/runners?per_page=100&page=$page" 2>/dev/null) \
      || { API_CODE=000; return 1; }
    API_CODE=${resp##*$'\n'}
    [ "$API_CODE" = 200 ] || return 1
    body=${resp%$'\n'*}
    PAGES+="$body"$'\x1e'
    total=$(printf '%s' "$body" | python3 -c '
import json, sys
t = json.load(sys.stdin)["total_count"]
assert type(t) is int
print(t)') || { API_CODE=parse; return 1; }
    if [ $((page * 100)) -ge "$total" ]; then break; fi
    # A list cut off at the limit would drop the alert state of the other runners.
    if [ "$page" -ge 50 ]; then API_CODE=too-many; return 1; fi
    page=$((page + 1))
  done
}

# Read the pages of fetch_pages on stdin. Print one JSON object with all the
# runners: {"total_count": N, "runners": [...], "complete": true|false}.
# A runner that two pages hold (the list changed between the requests) is in
# it once. "complete" is false if the list misses runners or the count
# changed. Fail if the pages are not valid, or if one ID has two names.
merge_pages() {
  python3 -c '
import json, sys
by_id, total, complete = {}, None, True
for p in sys.stdin.read().split("\x1e"):
    if not p.strip():
        continue
    d = json.loads(p)
    if not isinstance(d, dict) or type(d.get("total_count")) is not int \
            or not isinstance(d.get("runners"), list):
        sys.exit("unexpected runner list")
    if total is not None and d["total_count"] != total:
        complete = False
    total = d["total_count"]
    for r in d["runners"]:
        if not isinstance(r, dict) or type(r.get("id")) is not int \
                or not isinstance(r.get("name"), str):
            sys.exit("unexpected runner entry")
        old = by_id.get(r["id"])
        if old is not None and old["name"] != r["name"]:
            sys.exit("runner %d has two names" % r["id"])
        by_id[r["id"]] = r
if total is None or total != len(by_id):
    complete = False
print(json.dumps({"total_count": total or 0, "runners": list(by_id.values()),
                  "complete": complete}))
'
}

# Read the merged runner list on stdin. Print the name of each runner whose
# name starts with none of the prefixes in $1 (separated by commas). Print
# nothing if $1 is empty.
unknown_runners() {
  python3 -c '
import json, sys
prefixes = [p.strip() for p in sys.argv[1].split(",") if p.strip()]
if not prefixes:
    sys.exit()
for r in json.load(sys.stdin).get("runners", []):
    if not any(r["name"].startswith(p) for p in prefixes):
        print(r["name"])
' "$1"
}

# Read the merged runner list on stdin. Print one line for each runner whose
# name starts with PREFIX: the name, the status (online or offline) and busy
# (true or false), separated by tabs. Skip a runner with another name form or
# another value: a name with a space would else shift the fields.
runner_states() {
  python3 -c '
import json, re, sys
prefix = sys.argv[1]
for r in json.load(sys.stdin).get("runners", []):
    name, status, busy = r.get("name"), r.get("status"), r.get("busy")
    if not isinstance(name, str) or not re.fullmatch(r"[A-Za-z0-9._-]+", name):
        continue
    if status not in ("online", "offline") or type(busy) is not bool:
        continue
    if name.startswith(prefix):
        print("%s\t%s\t%s" % (name, status, str(busy).lower()))
' "$PREFIX"
}

# Run ALERT_CMD with the message $1 as its last argument. The command gets no
# stdin, so it cannot read the names of the other runners.
run_alert() {
  /bin/bash -c "$ALERT_CMD"' "$1"' runner-watchdog "$1" < /dev/null
}

# Log the alert $1 and run ALERT_CMD with it. Return 1 if nobody got it: the
# command failed, or there is no command and the log write failed. The command
# also runs if the log cannot be opened.
send_alert() {
  local logged=0 out=/dev/null
  log "ALERT: $1" || logged=1
  [ -n "$ALERT_CMD" ] || return "$logged"
  if { : >> "$LOG"; } 2>/dev/null; then out=$LOG; fi
  run_alert "$1" >> "$out" 2>&1
}

# Alert once on each unknown runner name in $1 (one per line). ALERTED_FILE
# holds a line "SCOPE<tab>name" for each name it alerted on. Keep in it only
# the names that are still unknown in this SCOPE, so that a name that comes
# back, or a name in a new SCOPE, gets a new alert.
alert_unknown() {
  local name msg keep=""
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    if [ -f "$ALERTED_FILE" ] && grep -qxF -- "$SCOPE"$'\t'"$name" "$ALERTED_FILE"; then
      keep+="$SCOPE"$'\t'"$name"$'\n'
      continue
    fi
    msg="Unknown self-hosted runner on GitHub ($SCOPE): $name"
    if send_alert "$msg"; then
      keep+="$SCOPE"$'\t'"$name"$'\n'
    else
      # Not remembered, so the next check tries the alert again.
      log "ALERT_CMD failed for $name"
    fi
  done <<< "$1"
  printf '%s' "$keep" > "$ALERTED_FILE.tmp" && mv "$ALERTED_FILE.tmp" "$ALERTED_FILE"
}

# Alert once if the disk gets full. DISK_LOW_FILE marks the alert. It goes
# back to DISK_OK_FILE only when the free space is 2 GB above the limit, so
# that a value that moves around the limit does not repeat the alert.
check_disk() {
  local limit=$DISK_LOW_FREE_GB free msg
  case "$limit" in ''|*[!0-9]*|??????????*) limit=20 ;; esac
  limit=$((10#$limit))
  if [ "$limit" = 0 ]; then rm -f "$DISK_LOW_FILE" "$DISK_OK_FILE"; return 0; fi
  free=$(df -P -k "$HOME" 2>/dev/null | awk 'NR == 2 && $4 ~ /^[0-9]+$/ { print int($4 / 1048576) }')
  # A failed df is not a full disk.
  [ -n "$free" ] || return 0
  if [ "$free" -ge "$limit" ]; then
    if [ -e "$DISK_LOW_FILE" ] && [ "$free" -ge $((limit + 2)) ]; then
      if mv -f "$DISK_LOW_FILE" "$DISK_OK_FILE" 2>/dev/null || rm -f "$DISK_LOW_FILE" 2>/dev/null; then
        log "disk space is fine again: $free GB free"
      else
        log "could not clear $DISK_LOW_FILE; the next check tries again"
      fi
    elif [ ! -e "$DISK_LOW_FILE" ] && [ ! -e "$DISK_OK_FILE" ]; then
      : > "$DISK_OK_FILE"
    fi
    return 0
  fi
  [ ! -e "$DISK_LOW_FILE" ] || return 0
  msg="Low disk space on runner host $(hostname -s): $free GB free (limit $limit GB)"
  if ! send_alert "$msg"; then
    # Not marked, so the next check tries the alert again.
    log "ALERT_CMD failed for the low disk space"
    return 0
  fi
  if ! mv -f "$DISK_OK_FILE" "$DISK_LOW_FILE" 2>/dev/null && ! { : > "$DISK_LOW_FILE"; } 2>/dev/null; then
    log "could not write $DISK_LOW_FILE; the next check sends the alert again"
  fi
  return 0
}

# Read the merged runner list on stdin. Print the name of each runner on this
# host (a directory ~/actions-runner-*) of SCOPE and PREFIX whose ID is not
# on GitHub. A runner of another org or repo is not in the list of SCOPE, but
# GitHub did not delete it.
deleted_runners() {
  python3 -c '
import glob, json, os, sys
home, scope, prefix = sys.argv[1:4]
d = json.load(sys.stdin)
if not d.get("complete"):
    sys.exit()
ids = {r["id"] for r in d["runners"]}
path = scope.split("/", 1)[1] if "/" in scope else scope
url = "https://github.com/" + path.lower()

def norm(u):
    u = u.strip().lower().rstrip("/")
    return u[:-4] if u.endswith(".git") else u

for rdir in sorted(glob.glob(os.path.join(home, "actions-runner-*"))):
    # Newer runners also write .runner_migrated; use it if .runner is missing.
    f = next((os.path.join(rdir, n) for n in (".runner", ".runner_migrated")
              if os.path.isfile(os.path.join(rdir, n))), None)
    if f is None:
        continue
    try:
        r = json.load(open(f, encoding="utf-8-sig"))
    except Exception:
        continue
    name = r.get("agentName")
    # A .runner without agentId is not a registration to check.
    if "agentId" not in r or not isinstance(name, str) or not name.startswith(prefix):
        continue
    if norm(str(r.get("gitHubUrl", ""))) != url:
        continue
    if r["agentId"] not in ids:
        print(name)
' "$HOME" "$SCOPE" "$PREFIX"
}

main() {
  local body complete uid name status busy p plist label strikes_file n hint
  mkdir -p "$STATE" "$(dirname "$LOG")"
  read_conf "$CONF_FILE"
  check_disk
  [ -r "$TOKEN_FILE" ] || { log "no token at $TOKEN_FILE"; exit 1; }
  TOKEN=$(tr -d '[:space:]' < "$TOKEN_FILE")
  fix_dns

  if ! fetch_pages; then
    case "$API_CODE" in
      000) log "GitHub API unreachable; skipping this check" ;;
      too-many) log "more than 5000 runners in $SCOPE; the watchdog cannot read them all; skipping" ;;
      parse) log "unexpected answer of the GitHub API; skipping" ;;
      # 401/403 = bad or expired token; 404 = wrong SCOPE or token lacks permission.
      *) log "GitHub API returned HTTP $API_CODE; skipping (check token/SCOPE)" ;;
    esac
    exit 0
  fi
  body=$(printf '%s' "$PAGES" | merge_pages) || { log "could not read the runner list"; exit 0; }
  complete=$(printf '%s' "$body" | python3 -c 'import json, sys; print(json.load(sys.stdin)["complete"])')

  uid=$(id -u)

  while IFS=$'\t' read -r name status busy; do
    [ -n "$name" ] || continue

    plist=""
    for p in "$HOME"/Library/LaunchAgents/actions.runner.*."$name".plist; do
      if [ -e "$p" ]; then plist=$p; break; fi
    done
    if [ -z "$plist" ]; then
      log "$name: no LaunchAgent found, skipping"
      continue
    fi
    label=$(basename "$plist" .plist)
    strikes_file="$STATE/$name.strikes"

    # A runner whose LaunchAgent is not loaded is off on purpose
    # (runners-manage.sh or runners-stop.sh). Do not restart it.
    if ! launchctl print "gui/$uid/$label" >/dev/null 2>&1; then
      rm -f "$strikes_file"
      continue
    fi

    if [ "$status" = "online" ] || [ "$busy" = "true" ]; then
      rm -f "$strikes_file"
      continue
    fi

    n=$(( $(cat "$strikes_file" 2>/dev/null || echo 0) + 1 ))
    echo "$n" > "$strikes_file"
    if [ "$n" -lt "$STRIKES" ]; then
      log "$name: offline (strike $n/$STRIKES)"
      continue
    fi

    log "$name: offline for $n consecutive checks, restarting $label"
    if launchctl kickstart -k "gui/$uid/$label"; then
      rm -f "$strikes_file"
    else
      log "$name: kickstart failed (rc=$?) — is the service bootstrapped?"
    fi
  done < <(printf '%s' "$body" | runner_states)

  # A list that misses runners would forget the alerts of those runners.
  if [ -n "$ALLOWED_PREFIXES" ] && [ "$complete" = True ]; then
    alert_unknown "$(printf '%s' "$body" | unknown_runners "$ALLOWED_PREFIXES")"
  fi

  # GitHub deletes a runner that stays offline for too long. A restart cannot
  # fix that, so log each local runner whose ID is not on GitHub.
  hint="run setup-runner-mac.sh again to register it"
  if [ -f "$REREGISTER_PLIST" ]; then
    # The watchdog cannot read the inventory of the daemon (root only).
    hint="the re-registration daemon registers it again if it is in its inventory; else run setup-runner-mac.sh again"
  fi
  while read -r name; do
    log "$name: not registered on GitHub (deleted?); $hint"
  done < <(printf '%s' "$body" | deleted_runners)
}

# Tests source this file to call the functions; launchd runs it.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
