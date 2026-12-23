#!/bin/bash
# runner-reregister.sh  (root LaunchDaemon)
#
# GitHub deletes a self-hosted runner that stays offline for more than 14
# days. This daemon registers such a runner again, with no user action.
#
# install-daemon.sh installs it as root from a root-owned clone. The daemon
# trusts only files that root owns:
#   /usr/local/etc/macos-runner-box/runners.conf    the inventory (see below)
#   /usr/local/etc/macos-runner-box/register-token  the PAT (see below)
#   /usr/local/libexec/macos-runner-box/runner-pkg  the runner package that
#       install-daemon.sh downloaded and checked as root
# The inventory lists the runners that an administrator approved, one line
# per runner, with these fields separated by tabs:
#   name  directory  user  URL  labels
# The daemon registers again only a runner of the inventory, with the name,
# URL and labels of the inventory. A runner is deleted if the GitHub list has
# no runner with its name. The daemon reads the runner directory only as the
# runner user, as data: the registration must have the name and the URL of
# the inventory, and .runner-box-labels the labels of the inventory. .service
# gives the LaunchAgent of the runner.
#
# At load and every 10 minutes, for each deleted runner, the daemon:
#   1. stops the LaunchAgent of the runner, if it runs;
#   2. gets a registration token, and runs config.sh as root in a temporary
#      copy of the runner package (never --replace: if GitHub has a runner
#      with the name, config.sh fails and the daemon changes nothing);
#   3. gives the new .runner, .credentials and .credentials_rsaparams to the
#      runner user, in the runner directory;
#   4. starts the LaunchAgent again, if it ran, unless the user turned the
#      runner off since then.
# The registration token never reaches a process of the runner user. Each
# step can stop and continue at the next run: the new registration waits in
# /usr/local/var/macos-runner-box/pending until it is in the runner directory.
# When GitHub has all the runners, the daemon does nothing and logs nothing.
#
# Token: a fine-grained PAT, separate from any other token, with ONLY
#   org runners:  Organization permissions -> Self-hosted runners: Read and write
#   repo runners: Repository permissions   -> Administration: Read and write
# in /usr/local/etc/macos-runner-box/register-token (root:wheel, mode 600, in
# a directory of mode 700). The runner user cannot read it. The daemon never
# prints or logs a token, and never puts one on a command line.
#
# Usage: runner-reregister.sh [--check]
#   --check  print what it would do, and change nothing
# install-daemon.sh also runs, as root:
#   runner-reregister.sh --store-token URL  read a PAT on the terminal, check it, store it
#   runner-reregister.sh --check-token URL  check the stored PAT

set -u

CONF_DIR=/usr/local/etc/macos-runner-box
TOKEN_FILE="$CONF_DIR/register-token"
INVENTORY="$CONF_DIR/runners.conf"
STATE_DIR=/usr/local/var/macos-runner-box
PENDING_DIR="$STATE_DIR/pending"
WORK_DIR="$STATE_DIR/work"
ATTEMPT_DIR="$STATE_DIR/attempts"
RESTART_DIR="$STATE_DIR/restart"
PKG_DIR=/usr/local/libexec/macos-runner-box/runner-pkg
LOG_DIR=/Library/Logs/macos-runner-box
LOG="$LOG_DIR/reregister.log"
LOCK=/var/run/macos-runner-box-reregister.pid
WATCHDOG_LABEL=com.ben.runner-watchdog
# The local registration files of a runner (the same list as in runner-lib.sh).
REG_FILES=".runner .runner_migrated .credentials .credentials_migrated .credentials_rsaparams"
NEW_SUFFIX=.runner-box-new
# The identity of a pending registration: the inventory line, the local ID
# before the registration, and the new ID.
IDENTITY_FILE=.runner-box-identity
# The longest time of one command as the runner user. A file of the runner
# user can block a read or a write (a FIFO, for example).
USER_TIMEOUT=60

# A name or a label must not start with "-": config.sh reads it as an option.
RE_NAME='^[A-Za-z0-9_][A-Za-z0-9._-]*$'
RE_USER='^[A-Za-z_][A-Za-z0-9_.-]*$'
RE_URL='^https://github\.com/[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)?$'
RE_LABELS='^[A-Za-z0-9_][A-Za-z0-9._-]*(,[A-Za-z0-9_][A-Za-z0-9._-]*)*$'
RE_RUNNER_DIR='^actions-runner-([a-z][a-z0-9-]*-)?[1-9][0-9]{0,8}$'
RE_PLIST='^actions\.runner\.[A-Za-z0-9._-]+\.plist$'
RE_TOKEN='^[A-Za-z0-9_]+$'

log() { echo "$(date '+%F %T') $*" >> "$LOG"; }

# Print the home directory of the user $1.
user_home() {
  dscl . -read "/Users/$1" NFSHomeDirectory 2>/dev/null | awk '{print $2}'
}

# Print the URL $1 in lower case, without a "/" or ".git" at its end.
norm_url() {
  local u
  u=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
  u=${u%/}
  printf '%s' "${u%.git}"
}

# Run a command, and kill it after $1 seconds. Return its status (137 if it
# was killed). The command keeps the standard input of the caller.
with_timeout() {
  local secs=$1 pid watcher rc
  shift
  "$@" <&0 &
  pid=$!
  (
    i=0
    while kill -0 "$pid" 2>/dev/null; do
      if [ "$i" -ge "$secs" ]; then kill -KILL "$pid" 2>/dev/null; exit 0; fi
      sleep 1
      i=$((i + 1))
    done
  ) </dev/null >/dev/null 2>&1 &
  watcher=$!
  # No "Killed" notice of the shell in the log.
  { wait "$pid"; } 2>/dev/null
  rc=$?
  kill "$watcher" 2>/dev/null
  wait "$watcher" 2>/dev/null
  return "$rc"
}

# ---------------------------------------------------------------------------
# The inventory

# Read the inventory file $1. Set INV to its runner lines. Return 1 and set
# INV_ERROR if a line is bad, or if two lines have the same name or directory:
# the daemon then registers no runner.
read_inventory() {
  local line name dir user url labels extra home low names="," dirs=","
  INV="" INV_ERROR=""
  [ -f "$1" ] || { INV_ERROR="no inventory"; return 1; }
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|'#'*) continue ;; esac
    IFS=$'\t' read -r name dir user url labels extra <<< "$line"
    INV_ERROR="bad line: $line"
    [ -z "$extra" ] && [[ $name =~ $RE_NAME ]] && [[ $user =~ $RE_USER ]] && [ "$user" != root ] \
      && [[ $url =~ $RE_URL ]] && [[ $labels =~ $RE_LABELS ]] || return 1
    home=$(user_home "$user")
    [ -n "$home" ] || { INV_ERROR="no home directory for $user"; return 1; }
    # The directory must be where setup-runner-mac.sh puts it.
    [ "$dir" = "$home/${dir##*/}" ] && [[ ${dir##*/} =~ $RE_RUNNER_DIR ]] || return 1
    low=$(printf '%s' "$name" | tr '[:upper:]' '[:lower:]')
    case "$names" in *",$low,"*) INV_ERROR="the name $name is used twice"; return 1 ;; esac
    case "$dirs" in *",$dir,"*) INV_ERROR="the directory $dir is used twice"; return 1 ;; esac
    names+="$low," dirs+="$dir,"
    INV+="$line"$'\n'
  done < "$1"
  INV_ERROR=""
}

# Set the R_* variables to the runner of the inventory line $1. R_PLIST and
# R_LABEL stay empty until use_service.
use_runner() {
  IFS=$'\t' read -r R_NAME R_DIR R_USER R_URL R_LABELS <<< "$1"
  R_PLIST="" R_LABEL=""
  R_UID=$(id -u "$R_USER" 2>/dev/null) || return 1
  R_HOME=$(user_home "$R_USER")
}

# Set the R_* variables to the runner of the inventory with the name $1.
# Return 1 if the inventory has no such runner.
use_runner_by_name() {
  local line
  while IFS= read -r line; do
    [ "${line%%$'\t'*}" = "$1" ] && { use_runner "$line"; return; }
  done <<< "$INV"
  return 1
}

# ---------------------------------------------------------------------------
# The runner user

# Run a command as the runner user, for at most USER_TIMEOUT seconds. sudo
# resets the environment.
as_user() {
  with_timeout "$USER_TIMEOUT" sudo -u "$R_USER" -H "$@"
}

# Run launchctl as the runner user, in the user's launchd context.
user_launchctl() {
  launchctl asuser "$R_UID" sudo -u "$R_USER" -H launchctl "$@"
}

# The Python code that reads files of the runner user, as that user. It opens
# only a regular file, with no wait (a FIFO does not block it), and reads at
# most 1 MiB. A value with a control character prints as "?".
#   reg DIR    print the agentId, agentName and gitHubUrl of the registration
#              of DIR, and the labels in DIR/.runner-box-labels, separated by
#              the character 0x1f. Empty fields if DIR has no registration;
#              "?" if a file is not readable.
#   line FILE  print the first line of FILE; fail if it is not readable.
#   file FILE  print FILE (UTF-8 text); fail if it is not readable.
USER_PY='
import json, os, stat, sys

def read(path):
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
    except FileNotFoundError:
        return None
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise OSError("not a regular file")
        return os.read(fd, 1 << 20)
    finally:
        os.close(fd)

def clean(v):
    return v if isinstance(v, str) and v.isprintable() else "?"

if sys.argv[1] == "file":
    b = read(sys.argv[2])
    if b is None:
        sys.exit(1)
    sys.stdout.write(b.decode("utf-8"))
    sys.exit()
if sys.argv[1] == "line":
    b = read(sys.argv[2])
    if b is None:
        sys.exit(1)
    v = b.decode("utf-8").splitlines()[0].strip() if b.strip() else ""
    if not v or not v.isprintable():
        sys.exit(1)
    print(v)
    sys.exit()
d = sys.argv[2]
reg = ("", "", "")
for n in (".runner", ".runner_migrated"):
    try:
        b = read(os.path.join(d, n))
        if b is None:
            continue
        j = json.loads(b.decode("utf-8-sig"))
        i = j["agentId"]
        reg = (str(i) if type(i) is int else "?", clean(j.get("agentName")), clean(j.get("gitHubUrl")))
    except Exception:
        reg = ("?", "?", "?")
    break
try:
    b = read(os.path.join(d, ".runner-box-labels"))
    labels = "" if b is None else clean(b.decode("utf-8").strip())
except Exception:
    labels = "?"
print("\x1f".join(reg + (labels,)))
'

# Set L_ID, L_NAME, L_URL and L_LABELS to the local registration of the
# runner (see USER_PY). L_ID is "?" if it is unreadable, empty if the runner
# has no registration.
local_registration() {
  local out
  out=$(as_user /usr/bin/python3 -I -c "$USER_PY" reg "$R_DIR" 2>/dev/null < /dev/null) || out="?"$'\x1f?\x1f?\x1f?'
  IFS=$'\x1f' read -r L_ID L_NAME L_URL L_LABELS <<< "$out"
}

# Print the agentId of the local registration of the runner: "?" if it is
# unreadable, nothing if the runner has no registration.
local_agent_id() {
  local_registration
  printf '%s' "$L_ID"
}

# Return 0 if the local registration of the runner is the runner of the
# inventory: a numeric ID, the name and the URL of the inventory, and the
# labels of the inventory in .runner-box-labels. Else set MISMATCH to the
# reason and return 1. Call local_registration first.
registration_matches() {
  local low_l low_r
  MISMATCH=""
  case "$L_ID" in
    ''|*[!0-9]*) MISMATCH="its registration is not readable"; return 1 ;;
  esac
  low_l=$(printf '%s' "$L_NAME" | tr '[:upper:]' '[:lower:]')
  low_r=$(printf '%s' "$R_NAME" | tr '[:upper:]' '[:lower:]')
  if [ "$low_l" != "$low_r" ]; then
    MISMATCH="it is registered as $L_NAME"
  elif [ "$(norm_url "$L_URL")" != "$(norm_url "$R_URL")" ]; then
    MISMATCH="it is registered for $L_URL"
  elif [ "$L_LABELS" != "$R_LABELS" ]; then
    MISMATCH="its labels ($L_LABELS) are not the labels of the inventory ($R_LABELS)"
  fi
  [ -z "$MISMATCH" ]
}

# Set R_PLIST to the LaunchAgent plist of the runner and R_LABEL to its
# label. svc.sh install writes the plist path to .service; read it as the
# runner user, as data. Return 1 if it is missing, or if it is not a runner
# LaunchAgent of the runner user. The runner can shorten a long name in the
# label, so the label need not end with the runner name.
use_service() {
  local p
  R_PLIST="" R_LABEL=""
  p=$(as_user /usr/bin/python3 -I -c "$USER_PY" line "$R_DIR/.service" 2>/dev/null < /dev/null) || return 1
  [ "$p" = "$R_HOME/Library/LaunchAgents/${p##*/}" ] && [[ ${p##*/} =~ $RE_PLIST ]] || return 1
  R_PLIST=$p
  R_LABEL=${p##*/}
  R_LABEL=${R_LABEL%.plist}
}

# Runner.Worker exists only while the runner executes a job. After a
# self-update, the path of a runner process can hold bin.<version> in place
# of bin.
worker_running() { process_running Worker; }

listener_running() { process_running Listener; }

# Return 0 if the process Runner.$1 of the runner runs. If pgrep fails, log it
# and return 0 too: only a clear "no process" permits a change.
process_running() {
  local rc=0
  pgrep -u "$R_UID" -f "/${R_DIR##*/}/bin[^/]*/Runner\.$1" >/dev/null || rc=$?
  if [ "$rc" -gt 1 ]; then log "$R_NAME: pgrep failed (status $rc), so Runner.$1 counts as running"; fi
  [ "$rc" -ne 1 ]
}

agent_loaded() {
  [ -n "$R_LABEL" ] && user_launchctl print "gui/$R_UID/$R_LABEL" >/dev/null 2>&1
}

# Return 0 if the runner can be registered again now. Else log why and
# return 1. --check uses it too.
eligible() {
  if ! use_service || ! as_user test -f "$R_PLIST" < /dev/null; then
    log "$R_NAME: deleted on GitHub, but its LaunchAgent (in $R_DIR/.service) is missing; run setup-runner-mac.sh"
    return 1
  fi
  if worker_running; then
    log "$R_NAME: busy with a job; trying again later"
    return 1
  fi
}

# Stop the LaunchAgent of the runner, so that launchd does not start it with a
# half registration. If it is loaded, write a restart marker first: a later
# step or run starts it again. Return 1 if the runner still runs.
stop_service() {
  if agent_loaded; then
    : > "$RESTART_DIR/$R_NAME"
    if worker_running; then
      log "$R_NAME: busy with a job; trying again later"
      return 1
    fi
    user_launchctl bootout "gui/$R_UID/$R_LABEL" >/dev/null 2>&1
    if agent_loaded; then
      log "$R_NAME: could not stop the LaunchAgent $R_LABEL; trying again later"
      return 1
    fi
  fi
  if listener_running; then
    log "$R_NAME: Runner.Listener runs outside of its LaunchAgent; stop it, and the daemon tries again later"
    return 1
  fi
}

# Return 0 if the user wants the runner to run: it is not in the off file
# (runners-manage.sh), its LaunchAgent is not disabled (runners-stop.sh
# --persist), and the watchdog is loaded (runners-stop.sh stops it first).
should_start() {
  if as_user grep -qxF -- "$R_NAME" "$R_HOME/.runner-watchdog/off" 2>/dev/null < /dev/null; then
    return 1
  fi
  user_launchctl print "gui/$R_UID/$WATCHDOG_LABEL" >/dev/null 2>&1 || return 1
  ! user_launchctl print-disabled "gui/$R_UID" 2>/dev/null \
    | grep -qF -e "\"$R_LABEL\" => disabled" -e "\"$R_LABEL\" => true"
}

# Start the LaunchAgent of each runner with a restart marker, unless the
# registration of the runner is not in place yet, or the user stopped the
# runner since. Keep the marker if the start fails: the next run tries again.
restart_services() {
  local marker name
  for marker in "$RESTART_DIR"/*; do
    [ -f "$marker" ] || continue
    name=${marker##*/}
    if ! use_runner_by_name "$name"; then
      rm -f "$marker"
      continue
    fi
    [ -d "$PENDING_DIR/$name" ] && continue
    if ! use_service; then
      log "$name: its LaunchAgent (in $R_DIR/.service) is missing; it stays off"
      rm -f "$marker"
    elif agent_loaded; then
      rm -f "$marker"
    elif ! should_start; then
      log "$name: turned off since it was stopped; it stays off"
      rm -f "$marker"
    elif user_launchctl bootstrap "gui/$R_UID" "$R_PLIST" >> "$LOG" 2>&1; then
      log "$name: started the LaunchAgent $R_LABEL"
      rm -f "$marker"
    else
      log "$name: could not start the LaunchAgent $R_LABEL; trying again at the next run"
    fi
  done
}

# ---------------------------------------------------------------------------
# GitHub

# Print the API path of the URL $1: orgs/ORG or repos/OWNER/REPO.
scope_of() {
  local path=${1#https://github.com/}
  case "$path" in
    */*) printf 'repos/%s' "$path" ;;
    *)   printf 'orgs/%s' "$path" ;;
  esac
}

# Send a request to the GitHub API with TOKEN: method $1, path $2. Print the
# body, then a line with the HTTP status (000 if GitHub is unreachable).
api() {
  # curl reads the header from stdin, so the token is not on its command line.
  # -q (first): no .curlrc, also if sudo kept the HOME of another user.
  printf 'header = "Authorization: Bearer %s"\n' "$TOKEN" \
    | curl -q -sS --max-time 20 -K - -X "$1" -w '\n%{http_code}' \
      -H "Accept: application/vnd.github+json" \
      -H "X-GitHub-Api-Version: 2022-11-28" \
      "https://api.github.com/$2" 2>/dev/null \
    || printf '\n000'
}

# Get all the runners of SCOPE. Set PAGES to the pages of the API response,
# separated by the character 0x1e (JSON never holds it unescaped), and
# API_CODE to the HTTP status of the last request. Return 1 if a request fails.
fetch_pages() {
  local page=1 resp body total
  PAGES=""
  while :; do
    resp=$(api GET "$SCOPE/actions/runners?per_page=100&page=$page")
    API_CODE=${resp##*$'\n'}
    [ "$API_CODE" = 200 ] || return 1
    body=${resp%$'\n'*}
    PAGES+="$body"$'\x1e'
    total=$(printf '%s' "$body" | python3 -I -c '
import json, sys
t = json.load(sys.stdin)["total_count"]
assert type(t) is int
print(t)') || { API_CODE=parse; return 1; }
    if [ $((page * 100)) -ge "$total" ]; then return 0; fi
    if [ "$page" -ge 50 ]; then API_CODE=too-many; return 1; fi
    page=$((page + 1))
  done
}

# The Python code that reads the pages of fetch_pages on stdin and prints one
# line per runner: the ID and the name, separated by a tab. It fails on a
# list that is not complete and consistent: a partial list would make every
# runner look deleted.
LIST_PY='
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

# Fetch the runner list of the URL $1. Set GH to its lines (ID, tab, name).
# Return 1 and log if it fails.
scan_url() {
  SCOPE=$(scope_of "$1")
  if ! fetch_pages; then
    case "$API_CODE" in
      000) log "GitHub API unreachable; skipping this check" ;;
      too-many) log "more than 5000 runners in $SCOPE; skipping" ;;
      parse) log "unexpected answer of the GitHub API for $SCOPE/actions/runners; skipping" ;;
      *) log "GitHub API returned HTTP $API_CODE for $SCOPE/actions/runners; skipping (check the token and the URL)" ;;
    esac
    return 1
  fi
  GH=$(printf '%s' "$PAGES" | python3 -I -c "$LIST_PY" 2>&1) || {
    log "could not read the runner list of $SCOPE: $GH"
    return 1
  }
}

# Return 0 if GH has a runner with the name $1. GitHub ignores the case.
gh_has_name() {
  awk -F'\t' -v n="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" \
    'tolower($2) == n { f = 1 } END { exit !f }' <<< "$GH"
}

gh_has_id() {
  cut -f1 <<< "$GH" | grep -qxF -- "$1"
}

# Set MISSING to the names of the runners of URL $1 in the inventory that GH
# does not have and that have a matching registration on this Mac, one per
# line. With $2 = loud, log a runner whose name GitHub gives to another
# runner, and a runner whose local registration does not match the inventory.
find_missing() {
  local url=$1 loud=${2:-} line msg
  MISSING=""
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    use_runner "$line" || continue
    [ "$R_URL" = "$url" ] || continue
    if gh_has_name "$R_NAME"; then
      [ "$loud" = loud ] || continue
      local_registration
      case "$L_ID" in ''|*[!0-9]*) continue ;; esac
      gh_has_id "$L_ID" && continue
      msg="$R_NAME: GitHub has no runner with ID $L_ID, but has another runner with this name; skipping."
      if [ -f "$ATTEMPT_DIR/$R_NAME" ]; then
        msg+=" A registration of $(cat "$ATTEMPT_DIR/$R_NAME") did not finish, and can have left that runner."
      fi
      log "$msg If that runner is a leftover of this Mac (offline), remove it on GitHub; the next run then registers this runner again."
      continue
    fi
    # The first step of each run finishes a pending registration.
    [ -d "$PENDING_DIR/$R_NAME" ] && continue
    local_registration
    # No registration: setup-runner-mac.sh did not set up this runner.
    [ -n "$L_ID" ] || continue
    if ! registration_matches; then
      [ "$loud" = loud ] && log "$R_NAME: deleted on GitHub, but $MISMATCH; skipping (run setup-runner-mac.sh, and install-daemon.sh again)"
      continue
    fi
    MISSING+="$R_NAME"$'\n'
  done <<< "$INV"
}

# ---------------------------------------------------------------------------
# Registration

# Remove the work directory $1 of register.
remove_work() {
  case "$1" in "$WORK_DIR"/??????) rm -rf -- "$1" ;; esac
}

# Move the registration that config.sh wrote in the work directory $1 to
# PENDING_DIR/<name>, with its identity. $1/identity names the runner. With
# $2 = quiet, log nothing if the registration is not complete. Return 1 if
# it fails. The caller removes the work directory.
finish_work() {
  local work=$1 ident name f new_id
  ident=$(head -1 "$work/identity" 2>/dev/null) || return 1
  name=${ident%%$'\t'*}
  [[ $name =~ $RE_NAME ]] || return 1
  [ -d "$work/out" ] || mkdir "$work/out" || return 1
  for f in $REG_FILES; do
    if [ -f "$work/pkg/$f" ]; then mv "$work/pkg/$f" "$work/out/$f" || return 1; fi
  done
  for f in .runner .runner_migrated; do
    [ -f "$work/out/$f" ] || continue
    new_id=$(python3 -I -c '
import json, sys
i = json.load(open(sys.argv[1], encoding="utf-8-sig"))["agentId"]
assert type(i) is int
print(i)' "$work/out/$f" 2>/dev/null)
    break
  done
  case "${new_id:-}" in
    ''|*[!0-9]*) [ "${2:-}" = quiet ] || log "$name: config.sh wrote no complete registration"; return 1 ;;
  esac
  if [ ! -f "$work/out/.credentials" ]; then
    [ "${2:-}" = quiet ] || log "$name: config.sh wrote no complete registration"
    return 1
  fi
  printf '%s\t%s\n' "$ident" "$new_id" > "$work/out/$IDENTITY_FILE" || return 1
  if [ -e "$PENDING_DIR/$name" ]; then
    log "$name: a pending registration exists already; dropping the new one (GitHub ID $new_id): remove that runner on GitHub"
    return 1
  fi
  # One rename: the pending registration is complete or absent.
  if ! mv "$work/out" "$PENDING_DIR/$name"; then
    log "$name: could not keep the new registration"
    return 1
  fi
}

# Keep the registration of the work directory $1 of an interrupted run, if
# config.sh finished it; then remove the work directory.
recover_work() {
  local name
  if [ -f "$1/identity" ] && finish_work "$1" quiet; then
    name=$(head -1 "$1/identity" | cut -f1)
    log "$name: kept the new registration of an interrupted run"
    rm -f "$ATTEMPT_DIR/$name"
  fi
  remove_work "$1"
}

# Register the runner on GitHub with config.sh, as root, in a temporary copy
# of the runner package. config.sh writes the registration to the root of
# the package copy. Move it to PENDING_DIR/<name>. Return 1 if it fails.
register() {
  local resp code reg work rc old_id
  old_id=$(local_agent_id)
  resp=$(api POST "$(scope_of "$R_URL")/actions/runners/registration-token")
  code=${resp##*$'\n'}
  if [ "$code" != 201 ]; then
    log "$R_NAME: could not get a registration token (HTTP $code; 401/403 = bad token or missing write permission)"
    return 1
  fi
  reg=$(printf '%s' "${resp%$'\n'*}" | python3 -I -c 'import json, sys; print(json.load(sys.stdin)["token"])') \
    && [[ $reg =~ $RE_TOKEN ]] || {
    log "$R_NAME: could not read the registration token"
    return 1
  }
  work=$(mktemp -d "$WORK_DIR/XXXXXX") || { log "$R_NAME: could not create a work directory"; return 1; }
  # A later run keeps the registration of an interrupted run with this identity.
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$R_NAME" "$R_DIR" "$R_USER" "$R_URL" "$R_LABELS" "$old_id" > "$work/identity" || {
    remove_work "$work"
    return 1
  }
  if ! ditto "$PKG_DIR" "$work/pkg"; then
    log "$R_NAME: could not copy the runner package"
    remove_work "$work"
    return 1
  fi
  # Kept until the registration is complete, for the log of find_missing.
  date '+%F %T' > "$ATTEMPT_DIR/$R_NAME"
  log "$R_NAME: registering it again"
  # config.sh refuses root without RUNNER_ALLOW_RUNASROOT. The runner reads
  # ACTIONS_RUNNER_INPUT_TOKEN from the environment, so the token is not on
  # a command line. HOME and TMPDIR keep the other files of config.sh in the
  # work directory. No --replace: never take the name of another runner.
  (
    cd "$work/pkg" || exit 1
    HOME=$work TMPDIR="$work/" RUNNER_ALLOW_RUNASROOT=1 ACTIONS_RUNNER_INPUT_TOKEN=$reg \
      ./config.sh --unattended --url "$R_URL" --name "$R_NAME" --labels "$R_LABELS" < /dev/null
  ) >> "$LOG" 2>&1
  rc=$?
  reg=""
  if [ "$rc" != 0 ]; then
    log "$R_NAME: config.sh failed (rc=$rc); the runner keeps its old registration, trying again later"
    remove_work "$work"
    return 1
  fi
  finish_work "$work"
  rc=$?
  remove_work "$work"
  [ "$rc" = 0 ] || return 1
  rm -f "$ATTEMPT_DIR/$R_NAME"
}

# The shell code that puts the new registration in place, as the runner user.
# Arguments: the runner directory, the registration file names, the suffix of
# the new files, and the names of the new files.
# shellcheck disable=SC2016  # bash -c expands it, with the arguments.
SWAP_SH='
dir=$1 reg_files=$2 new=$3 files=$4
cd "$dir" || exit 1
for f in $files; do [ -f "$f$new" ] || { echo "$f$new is missing"; exit 1; }; done
for f in $reg_files; do rm -f "$f" || exit 1; done
for f in $files; do mv -f "$f$new" "$f" || exit 1; done
'

# Remove the pending registration of the runner.
drop_pending() {
  [ -n "$R_NAME" ] && rm -rf -- "${PENDING_DIR:?}/$R_NAME"
}

# Put the registration in PENDING_DIR/<name> in the runner directory, as the
# runner user, then remove it from PENDING_DIR. Safe to run again after an
# interruption. Return 1 if it fails: the next run tries again. Drop the
# registration if it was made for another runner, or if the runner has a new
# registration since.
install_pending() {
  local p="$PENDING_DIR/$R_NAME" f files="" i_name i_dir i_user i_url i_labels i_old i_new cur
  IFS=$'\t' read -r i_name i_dir i_user i_url i_labels i_old i_new 2>/dev/null < "$p/$IDENTITY_FILE"
  if [ "${i_name:-}|${i_dir:-}|${i_user:-}|${i_url:-}|${i_labels:-}" != "$R_NAME|$R_DIR|$R_USER|$R_URL|$R_LABELS" ]; then
    log "$R_NAME: the pending registration (GitHub ID ${i_new:-?}) is for another runner of the inventory; dropping it. Remove that runner on GitHub."
    drop_pending
    return 1
  fi
  cur=$(local_agent_id)
  case "$cur" in
    "$i_old"|"$i_new"|'') ;;
    '?')
      log "$R_NAME: the registration in $R_DIR is not readable; the pending registration waits"
      return 1 ;;
    *)
      log "$R_NAME: the runner has a new registration (ID $cur) since the daemon registered it again (ID $i_new); dropping the pending registration. Remove the runner with ID $i_new on GitHub."
      drop_pending
      return 1 ;;
  esac
  use_service
  stop_service || return 1
  for f in $REG_FILES; do
    [ -f "$p/$f" ] || continue
    if ! as_user /bin/bash -c 'umask 077; cat > "$1"' install "$R_DIR/$f$NEW_SUFFIX" < "$p/$f"; then
      log "$R_NAME: could not write $R_DIR/$f$NEW_SUFFIX; trying again later"
      return 1
    fi
    files+="${files:+ }$f"
  done
  if ! as_user /bin/bash -c "$SWAP_SH" swap "$R_DIR" "$REG_FILES" "$NEW_SUFFIX" "$files" >> "$LOG" 2>&1 < /dev/null; then
    log "$R_NAME: could not put the new registration in $R_DIR; trying again later"
    return 1
  fi
  drop_pending
  as_user rm -f "$R_HOME/.runner-watchdog/$R_NAME.strikes" < /dev/null
  log "$R_NAME: registered again"
}

# Register the runner again. Return 1 if it fails.
reregister() {
  eligible || return 1
  if [ ! -x "$PKG_DIR/config.sh" ]; then
    log "$R_NAME: no runner package in $PKG_DIR; run install-daemon.sh"
    return 1
  fi
  stop_service || return 1
  register || return 1
  install_pending
}

# ---------------------------------------------------------------------------
# The token

# Read TOKEN from TOKEN_FILE. Return 1 and log if it is missing or bad.
read_token() {
  [ -r "$TOKEN_FILE" ] || { log "no token at $TOKEN_FILE"; return 1; }
  TOKEN=$(tr -d '[:space:]' < "$TOKEN_FILE")
  [[ $TOKEN =~ $RE_TOKEN ]] || { log "bad token in $TOKEN_FILE"; return 1; }
}

# Check that TOKEN can list the runners of the URL $1 and create a
# registration token for it. A registration token expires after one hour, and
# the check discards it. Print the problem and return 1 if it fails.
check_pat() {
  local scope code
  scope=$(scope_of "$1")
  code=$(api GET "$scope/actions/runners?per_page=1")
  code=${code##*$'\n'}
  if [ "$code" != 200 ]; then
    echo "The token cannot list the runners of $scope (HTTP $code; 000 = GitHub unreachable, 401/403 = bad token, 404 = wrong URL or missing permission)." >&2
    return 1
  fi
  code=$(api POST "$scope/actions/runners/registration-token")
  code=${code##*$'\n'}
  if [ "$code" != 201 ]; then
    echo "The token cannot register runners in $scope (HTTP $code). It needs Read and write." >&2
    return 1
  fi
}

# --store-token URL: read a PAT on the terminal (/dev/tty, hidden), check it
# for the URL, and store it in TOKEN_FILE. It reads no other input, so no
# process of another user can give it the token.
store_token() {
  [[ $1 =~ $RE_URL ]] || { echo "Bad URL: $1" >&2; return 2; }
  [ -d "$CONF_DIR" ] || { echo "$CONF_DIR is missing; run install-daemon.sh" >&2; return 1; }
  if ! { : < /dev/tty; } 2>/dev/null; then
    echo "Run this in a terminal: it reads the token only from the terminal." >&2
    return 1
  fi
  while :; do
    read -rsp "Re-registration PAT (self-hosted runners: read and write): " TOKEN < /dev/tty || { echo >&2; return 1; }
    echo >&2
    TOKEN=$(printf '%s' "$TOKEN" | tr -d '[:space:]')
    [ -n "$TOKEN" ] && break
    echo "The answer is empty. Paste it again." >&2
  done
  [[ $TOKEN =~ $RE_TOKEN ]] || { echo "The token has characters that a PAT never has." >&2; return 1; }
  check_pat "$1" || return 1
  ( umask 077; printf '%s\n' "$TOKEN" > "$TOKEN_FILE.tmp" ) && mv -f "$TOKEN_FILE.tmp" "$TOKEN_FILE" || return 1
  TOKEN=""
  echo "Stored the token in $TOKEN_FILE (root only)."
}

# ---------------------------------------------------------------------------

main() {
  local check=0 url urls first name p marker
  PATH=/usr/bin:/bin:/usr/sbin:/sbin
  # sudo can keep the HOME of the user that runs it.
  export HOME=/var/root
  umask 022
  if [ "$(id -u)" != 0 ]; then echo "Run this as root." >&2; exit 1; fi
  case "${1:-}" in
    --check) check=1 ;;
    --store-token) store_token "${2:-}"; exit ;;
    --check-token)
      [[ ${2:-} =~ $RE_URL ]] || { echo "Bad URL: ${2:-}" >&2; exit 2; }
      LOG=/dev/stderr
      read_token && check_pat "$2"
      exit ;;
    '') ;;
    *) echo "Usage: $0 [--check]" >&2; exit 2 ;;
  esac
  if [ "$check" = 1 ]; then LOG=/dev/stdout; fi
  [ -d "$LOG_DIR" ] || LOG=/dev/stderr
  # launchd never runs two copies of the job. A manual run can overlap, and
  # setup-runner-mac.sh holds this lock while it changes the runners.
  if ! shlock -f "$LOCK" -p $$; then
    if [ "$check" = 1 ]; then echo "Another run or setup-runner-mac.sh holds $LOCK." >&2; fi
    exit 0
  fi
  trap 'rm -f "$LOCK"' EXIT
  trap 'exit 143' TERM

  read_token || exit 1
  read_inventory "$INVENTORY" || { log "$INVENTORY: $INV_ERROR; registering no runner"; exit 1; }
  if [ "$check" = 0 ]; then
    mkdir -p "$PENDING_DIR" "$WORK_DIR" "$ATTEMPT_DIR" "$RESTART_DIR" || exit 1
    for p in "$WORK_DIR"/*; do
      [ -d "$p" ] && recover_work "$p"
    done
  fi

  # Finish the registrations that an earlier run did not put in place.
  for p in "$PENDING_DIR"/*; do
    [ -d "$p" ] || continue
    name=${p##*/}
    if ! use_runner_by_name "$name"; then
      log "$name: not in the inventory any more; dropping its pending registration"
      [ "$check" = 1 ] || case "$p" in "$PENDING_DIR"/?*) rm -rf -- "$p" ;; esac
    elif [ "$check" = 1 ]; then
      log "$name: a new registration waits; it would be put in $R_DIR"
    else
      install_pending
    fi
  done

  urls=$(cut -f4 <<< "$INV" | sort -u)
  for url in $urls; do
    scan_url "$url" || continue
    find_missing "$url" loud
    [ -n "$MISSING" ] || continue
    # The registration of a runner can change while this runs. Act only on a
    # runner that both scans find.
    first=$MISSING
    scan_url "$url" || continue
    find_missing "$url"
    for name in $MISSING; do
      grep -qxF -- "$name" <<< "$first" || continue
      use_runner_by_name "$name" || continue
      if [ "$check" = 1 ]; then
        eligible && log "$name: GitHub has no runner with this name; it would be registered again"
      else
        reregister
      fi
    done
  done

  if [ "$check" = 1 ]; then
    for marker in "$RESTART_DIR"/*; do
      [ -f "$marker" ] && log "${marker##*/}: its LaunchAgent would be started again"
    done
  else
    restart_services
  fi
  TOKEN=""
}

# Tests source this file to call the functions; launchd runs it.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
