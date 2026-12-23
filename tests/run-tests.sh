#!/bin/bash
# Tests of the pure logic of the scripts: the allowlist of the watchdog, the
# comparison of the local runners with GitHub, and the settings. They use
# fixture files and a temporary home directory. They call no GitHub API and
# change no launchd job.
#
# Usage: tests/run-tests.sh

# Each test group runs in a subshell and calls the functions of a sourced
# script, so shellcheck sees its variables as lost or unused.
# shellcheck disable=SC2016,SC2030,SC2031,SC2032,SC2034,SC2329
# shellcheck source-path=SCRIPTDIR/..

set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(dirname "$HERE")"
FIX="$HERE/fixtures"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/runner-box-tests.XXXXXX")
cleanup() {
  case "$TMP" in "${TMPDIR:-/tmp}"*/runner-box-tests.*) rm -rf -- "$TMP" ;; esac
}
trap cleanup EXIT

# Each test group starts with the count so far, and exits with the new count.
fails=0
pass() { echo "ok   $1"; }
fail() { echo "FAIL $1"; fails=$((fails + 1)); }

# Compare the text $2 (actual) with $3 (expected) for test $1.
check() {
  if [ "$2" = "$3" ]; then
    pass "$1"
  else
    fail "$1"
    echo "  expected: $(printf '%q' "$3")"
    echo "  actual:   $(printf '%q' "$2")"
  fi
}

# The two fixture pages, as fetch_pages joins them.
PAGES="$(cat "$FIX/runners-page1.json")"$'\x1e'"$(cat "$FIX/runners-page2.json")"$'\x1e'
TAB=$'\t'

# Write a runner directory in $1: agentId $2, agentName $3, gitHubUrl $4.
# $5 is the registration file name (.runner by default). The runner writes
# it with a UTF-8 BOM.
make_runner() {
  mkdir -p "$1"
  printf '\xef\xbb\xbf{"agentId": %s, "agentName": "%s", "gitHubUrl": "%s"}' \
    "$2" "$3" "$4" > "$1/${5:-.runner}"
}

# ---------------------------------------------------------------------------
# The watchdog

(
  # shellcheck source=runner-watchdog.sh
  . "$ROOT/runner-watchdog.sh"
  HOME="$TMP/wd-home"
  mkdir -p "$HOME"
  LOG="$TMP/wd.log"
  ALERTED_FILE="$TMP/alerted"
  SCOPE=orgs/acme

  PREFIX=box-
  TAB=$'\t'

  body=$(printf '%s' "$PAGES" | merge_pages)
  summary() {
    python3 -c 'import json, sys; d = json.load(sys.stdin); print(d["total_count"], [r["id"] for r in d["runners"]], d["complete"])'
  }
  check "merge_pages joins the pages" "$(printf '%s' "$body" | summary)" "4 [11, 12, 20, 99] True"
  check "merge_pages marks a partial list" \
    "$(cat "$FIX/runners-page1.json" | merge_pages | summary)" "4 [11, 12, 20] False"
  overlap="$(cat "$FIX/runners-page1.json")"$'\x1e''{"total_count": 4, "runners": [{"id": 20, "name": "laptop-1", "status": "online", "busy": true}, {"id": 99, "name": "box-uitest-1", "status": "online", "busy": false}]}'
  check "merge_pages keeps a runner of two pages once" \
    "$(printf '%s' "$overlap" | merge_pages | summary)" "4 [11, 12, 20, 99] True"
  if printf '%s' "$(cat "$FIX/runners-page1.json")"$'\x1e''{"total_count": 4, "runners": [{"id": 12, "name": "other"}]}' \
    | merge_pages >/dev/null 2>&1; then
    fail "merge_pages refuses an ID with two names"
  else
    pass "merge_pages refuses an ID with two names"
  fi
  if printf '{}' | merge_pages >/dev/null 2>&1; then
    fail "merge_pages refuses an unexpected answer"
  else
    pass "merge_pages refuses an unexpected answer"
  fi

  # fetch_pages stops at 50 pages with an error, not with a partial list.
  TOKEN="test"
  curl() { cat >/dev/null; printf '{"total_count": 6000, "runners": []}\n200'; }
  if fetch_pages; then fail "fetch_pages fails past 5000 runners"; else check "fetch_pages fails past 5000 runners" "$API_CODE" "too-many"; fi
  unset -f curl

  # The DNS check: curl fails for the host BAD_HOST with the message BAD_MSG,
  # and after the reset with AFTER_MSG ("ok": no failure).
  curl() {
    local msg=$BAD_MSG
    [ "$1 $3" = "-q -I" ] || echo "no -q or no -I" >> "$TMP/dns-reset"
    [ -f "$TMP/dns-reset" ] && msg=$AFTER_MSG
    [ "${!#}" = "https://$BAD_HOST/" ] && [ "$msg" != ok ] || return 0
    printf '%s' "$msg"
    return 60
  }
  sudo() { echo "$*" >> "$TMP/dns-reset"; return "$SUDO_RC"; }
  sleep() { :; }
  # Print the resets and the last log line, with no date.
  dns_run() {
    rm -f "$TMP/dns-reset"; : > "$LOG"
    fix_dns
    echo "$(cat "$TMP/dns-reset" 2>/dev/null)|$(tail -1 "$LOG" | cut -d' ' -f3-)"
  }
  DNS_RESET="$TMP/reset-dns"
  printf '#!/bin/bash\n' > "$DNS_RESET"; chmod +x "$DNS_RESET"
  AFTER_MSG=ok SUDO_RC=0
  for BAD_HOST in $GITHUB_HOSTS; do
    mismatch="SSL: no alternative certificate subject name matches target host name '$BAD_HOST'"
    BAD_MSG=$mismatch
    check "fix_dns clears the cache for $BAD_HOST" "$(dns_run)" "-n $DNS_RESET|$BAD_HOST: correct after the DNS reset"
  done
  diag="$HOME/actions-runner-dns-1/_diag"
  mkdir -p "$diag"
  echo "https://run-actions-1-azure-eastus.actions.githubusercontent.com/old" > "$diag/Runner_20260101-000000-utc.log"
  echo "POST https://run-actions-2-azure-eastus.actions.githubusercontent.com/42 https://example.com" > "$diag/Runner_20260102-000000-utc.log"
  echo "https://pipelinesghubeus26.actions.githubusercontent.com/x" > "$diag/Worker_20260102-000000-utc.log"
  check "job_hosts reads the servers of the newest logs" "$(job_hosts | tr '\n' ' ')" \
    "pipelinesghubeus26.actions.githubusercontent.com run-actions-2-azure-eastus.actions.githubusercontent.com "
  BAD_HOST=run-actions-2-azure-eastus.actions.githubusercontent.com
  mismatch="SSL: no alternative certificate subject name matches target host name '$BAD_HOST'"
  BAD_MSG=$mismatch
  check "fix_dns clears the cache for a server of the last job" "$(dns_run)" "-n $DNS_RESET|$BAD_HOST: correct after the DNS reset"
  rm -r "$HOME/actions-runner-dns-1"
  check "job_hosts prints nothing with no logs" "$(job_hosts)" ""
  BAD_HOST=github.com mismatch="SSL: no alternative certificate subject name matches target host name 'github.com'"
  BAD_MSG="SSL: certificate subject name 'github.com' does not match target host name '$BAD_HOST'"
  check "fix_dns reads the other text of curl" "$(dns_run)" "-n $DNS_RESET|$BAD_HOST: correct after the DNS reset"
  BAD_MSG=$mismatch AFTER_MSG=$mismatch
  check "fix_dns resets one time in a run" "$(dns_run)" \
    "-n $DNS_RESET|$BAD_HOST: still wrong after the DNS reset; trying again at the next check"
  AFTER_MSG="Could not resolve host: x"
  check "fix_dns claims no success with no answer" "$(dns_run)" "-n $DNS_RESET|$BAD_HOST: no answer after the DNS reset"
  SUDO_RC=1
  check "fix_dns logs a failed reset" "$(dns_run)" \
    "-n $DNS_RESET|could not clear the DNS cache; check the sudo rule for $DNS_RESET (see the README)"
  SUDO_RC=0
  for BAD_MSG in ok "Failed to connect to x port 443" "SSL certificate problem: unable to get local issuer certificate" \
    "SSL: no alternative certificate subject name matches target host name 'proxy.example'"; do
    check "fix_dns leaves the cache alone: $BAD_MSG" "$(dns_run)" "|"
  done
  BAD_MSG=$mismatch DNS_RESET="$TMP/not-installed"
  check "fix_dns without the reset command only logs" "$(dns_run | cut -d, -f1)" "|$BAD_HOST: certificate of another server"
  unset -f curl sudo sleep

  states='{"runners": [{"id": 1, "name": "box-1 extra", "status": "online", "busy": false},
    {"id": 2, "name": "box-2", "status": "offline", "busy": false},
    {"id": 3, "name": "box-3", "status": "weird", "busy": false},
    {"id": 4, "name": "box-4", "status": "online", "busy": "no"}]}'
  check "runner_states: tab-separated fields; a name with a space or a bad value is skipped" \
    "$(printf '%s' "$states" | runner_states)" "box-2${TAB}offline${TAB}false"

  check "unknown_runners: one prefix" \
    "$(printf '%s' "$body" | unknown_runners "box-")" "laptop-1"
  check "unknown_runners: all prefixes known" \
    "$(printf '%s' "$body" | unknown_runners "box-build-, laptop-,box-uitest-")" ""
  check "unknown_runners: a prefix must match the start" \
    "$(printf '%s' "$body" | unknown_runners "build-,laptop-")" \
    "box-build-1"$'\n'"box-build-2"$'\n'"box-uitest-1"
  check "unknown_runners: empty prefixes turn the check off" \
    "$(printf '%s' "$body" | unknown_runners "")" ""

  conf="$TMP/watchdog.conf"
  printf 'ALLOWED_PREFIXES=box-,laptop-\nALERT_CMD=notify --to "me" x=y\n# ALERT_CMD=no\nDISK_LOW_FREE_GB=35\n' > "$conf"
  read_conf "$conf"
  check "read_conf reads DISK_LOW_FREE_GB" "$DISK_LOW_FREE_GB" "35"
  DISK_LOW_FREE_GB=""
  check "read_conf reads ALLOWED_PREFIXES" "$ALLOWED_PREFIXES" "box-,laptop-"
  check "read_conf keeps ALERT_CMD as it is" "$ALERT_CMD" 'notify --to "me" x=y'

  alerts="$TMP/alerts"
  printf '#!/bin/bash\nprintf "%%s|%%s\\n" "$1" "$2" >> "%s"\n' "$alerts" > "$TMP/alert.sh"
  chmod +x "$TMP/alert.sh"
  ALERT_CMD="$TMP/alert.sh first"
  alert_unknown "rogue-1"$'\n'"rogue-2"
  check "alert_unknown runs ALERT_CMD with the message last" "$(cat "$alerts")" \
    "first|Unknown self-hosted runner on GitHub (orgs/acme): rogue-1"$'\n'"first|Unknown self-hosted runner on GitHub (orgs/acme): rogue-2"
  check "alert_unknown remembers the names with the scope" "$(cat "$ALERTED_FILE")" \
    "orgs/acme${TAB}rogue-1"$'\n'"orgs/acme${TAB}rogue-2"
  alert_unknown "rogue-1"$'\n'"rogue-2"
  check "alert_unknown alerts once per name" "$(wc -l < "$alerts" | tr -d ' ')" "2"
  alert_unknown "rogue-2"
  check "alert_unknown forgets a name that is gone" "$(cat "$ALERTED_FILE")" "orgs/acme${TAB}rogue-2"
  alert_unknown "rogue-1"$'\n'"rogue-2"
  check "a name that comes back gets a new alert" "$(wc -l < "$alerts" | tr -d ' ')" "3"
  ALERT_CMD=false
  alert_unknown "rogue-2"$'\n'"rogue-3"
  check "a failed alert is not remembered" "$(cat "$ALERTED_FILE")" "orgs/acme${TAB}rogue-2"
  check "a failed alert is logged" "$(grep -c 'ALERT_CMD failed for rogue-3' "$LOG")" "1"
  # A command that reads stdin must not take the names of the other runners.
  ALERT_CMD="cat >/dev/null; false"
  alert_unknown "rogue-5"$'\n'"rogue-6"$'\n'"rogue-7"
  check "a command that reads stdin gets no runner names" \
    "$(grep -c 'ALERT_CMD failed for rogue-[567]' "$LOG")" "3"
  ALERT_CMD=""
  alert_unknown "rogue-4"
  check "with no ALERT_CMD, the alert is only logged" \
    "$(cat "$ALERTED_FILE"):$(grep -c 'ALERT: .*rogue-4' "$LOG")" "orgs/acme${TAB}rogue-4:1"
  alert_unknown ""
  check "no unknown runner empties the alerted file" "$(cat "$ALERTED_FILE")" ""
  ALERT_CMD="$TMP/alert.sh first"
  alert_unknown "rogue-8"
  SCOPE=orgs/other
  alert_unknown "rogue-8"
  check "a name in a new scope gets a new alert" "$(grep -c 'rogue-8' "$alerts")" "2"
  SCOPE=orgs/acme

  # The low disk alert, with a fake df that has FREE_GB free.
  DISK_LOW_FILE="$TMP/disk-low" DISK_OK_FILE="$TMP/disk-ok"
  df() {
    printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
    printf '/dev/disk3s5 1 1 %s 1%% /\n' "$((FREE_GB * 1048576))"
  }
  # Run the check two times with $1 GB free, and print the number of alerts.
  disk_run() {
    : > "$alerts"
    FREE_GB=$1
    check_disk
    check_disk
    grep -c 'Low disk space on runner host' "$alerts"
  }
  disk_state() { if [ -e "$DISK_LOW_FILE" ]; then echo low; else echo fine; fi; }
  check "check_disk: no alert at the default limit" "$(disk_run 20)" "0"
  check "check_disk alerts once under the limit" "$(disk_run 19)" "1"
  check "check_disk stays quiet while the disk is low" "$(disk_run 5)" "0"
  check "check_disk: no new alert around the limit" "$(disk_run 21):$(disk_run 19)" "0:0"
  check "check_disk alerts again after a recovery" "$(disk_run 22):$(disk_run 19)" "0:1"
  rm -f "$DISK_LOW_FILE"
  DISK_LOW_FREE_GB=50
  check "check_disk uses DISK_LOW_FREE_GB" "$(disk_run 50):$(disk_run 49)" "0:1"
  DISK_LOW_FREE_GB=0
  check "check_disk: 0 turns the check off" "$(disk_run 0):$(disk_state)" "0:fine"
  DISK_LOW_FREE_GB="" ALERT_CMD=false FREE_GB=1
  check_disk
  check "check_disk does not remember a failed alert" "$(disk_state)" "fine"
  ALERT_CMD=""
  check_disk
  check "check_disk with no ALERT_CMD logs once" "$(disk_state)" "low"

  # The marker is a file from before the disk got full.
  FREE_GB=30
  check_disk
  inode=$(/usr/bin/stat -f %i "$DISK_OK_FILE")
  FREE_GB=1
  check_disk
  check "the low disk marker needs no new file" "$(/usr/bin/stat -f %i "$DISK_LOW_FILE")" "$inode"
  rm -f "$DISK_LOW_FILE"

  # A recovery whose rename fails still allows the next alert.
  check_disk
  mv() { return 1; }
  FREE_GB=30
  check_disk
  check "a recovery needs no rename" "$(disk_state)" "fine"
  FREE_GB=1
  check_disk
  rm() { return 1; }
  FREE_GB=30
  check_disk
  unset -f mv rm
  check "a low disk marker that stays is in the log" "$(disk_state):$(grep -c "could not clear $DISK_LOW_FILE" "$LOG")" "low:1"
  rm -f "$DISK_LOW_FILE"
  FREE_GB=1

  # The log is not writable: its directory is missing.
  good_log=$LOG good_alerted=$ALERTED_FILE
  LOG="$TMP/no-such-dir/log" ALERTED_FILE="$TMP/alerted-no-log"
  check_disk 2>/dev/null
  alert_unknown "rogue-20" 2>/dev/null
  check "an alert that no log holds is not remembered" "$(disk_state):$(cat "$ALERTED_FILE")" "fine:"
  ALERT_CMD="printf '%s\n' >> '$TMP/sent'"
  check_disk 2>/dev/null
  alert_unknown "rogue-20" 2>/dev/null
  check "ALERT_CMD runs with no log" "$(grep -c . "$TMP/sent"):$(disk_state):$(grep -c rogue-20 "$ALERTED_FILE")" "2:low:1"
  LOG=$good_log ALERTED_FILE=$good_alerted
  rm -f "$DISK_LOW_FILE"

  # The marker is not writable: the alert repeats, and the log says why.
  DISK_LOW_FILE="$TMP/no-such-dir/disk-low"
  check_disk
  check "a marker that fails is in the log" "$(grep -c "could not write $DISK_LOW_FILE" "$LOG")" "1"
  DISK_LOW_FILE="$TMP/disk-low" ALERT_CMD=""
  df() { return 1; }
  check_disk
  check "check_disk: a failed df is no alert" "$(disk_state)" "fine"
  unset -f df

  make_runner "$HOME/actions-runner-1" 11 box-1 https://github.com/acme
  make_runner "$HOME/actions-runner-2" 77 box-2 https://github.com/Acme/ .runner_migrated
  make_runner "$HOME/actions-runner-3" 78 box-3 https://github.com/other
  make_runner "$HOME/actions-runner-4" 79 zzz-4 https://github.com/acme
  check "deleted_runners lists the local IDs of SCOPE and PREFIX that GitHub has not" \
    "$(printf '%s' "$body" | deleted_runners)" "box-2"
  check "deleted_runners skips an incomplete list" \
    "$(printf '%s' "$(cat "$FIX/runners-page1.json")" | merge_pages | deleted_runners)" ""
  exit "$fails"
) || fails=$?

# ---------------------------------------------------------------------------
# The disk cleanup

(
  # shellcheck source=runner-cleanup.sh
  . "$ROOT/runner-cleanup.sh"
  HOME="$TMP/clean-home"
  LOG="$TMP/clean.log"
  mkdir -p "$HOME"
  run() { main > /dev/null; }
  BUSY_DIR=none PGREP_RC=1
  pgrep() {
    case "$4" in *"/$BUSY_DIR/"*) return 0 ;; esac; return "$PGREP_RC"
  }
  # A test cannot set an old change time, so this find reads the modification
  # time in its place.
  old_find() {
    local a args=()
    for a in "$@"; do
      if [ "$a" = -cmin ]; then a=-mmin; fi
      args+=("$a")
    done
    command find "${args[@]}"
  }
  find() { old_find "$@"; }
  make_old() { command find "$@" -exec touch -h -t 202001010000 {} +; }

  # Set up the runner directory $1 as it is after two self-updates, long ago.
  updated_runner() {
    local r="$HOME/$1" v
    make_runner "$r" 1 box-1 https://github.com/acme
    for v in 2.330.0 2.331.0 2.332.0; do
      mkdir -p "$r/bin.$v" "$r/externals.$v/node20"
      echo x > "$r/bin.$v/Runner.Listener"
      echo x > "$r/externals.$v/node20/node"
    done
    ln -s "$r/bin.2.332.0" "$r/bin"
    ln -s "$r/externals.2.332.0" "$r/externals"
    mkdir -p "$r/_diag/pages" "$r/_work/_update/bin" "$r/_work/_temp/job" "$r/_work/_tool/node" "$r/_work/app/app"
    for v in config.sh svc.sh .credentials .credentials_rsaparams .env .path .service bin.backup _diag/old.log \
      _diag/pages/old.log _work/_update/bin/x _work/_temp/job/old _work/_tool/node/x _work/app/app/x; do
      echo x > "$r/$v"
    done
    make_old "$r"
    echo x > "$r/_diag/new.log"
    echo x > "$r/_work/_temp/new"
  }
  # Print all that is in the runner directory $1.
  tree() { (cd "$HOME/$1" && command find . | sort); }
  # Print what is gone from the runner directory $1 since BEFORE.
  removed() { comm -23 <(printf '%s\n' "$BEFORE") <(tree "$1") | tr '\n' ' '; }

  a=actions-runner-build-1
  updated_runner "$a"
  BEFORE=$(tree "$a")
  out=$(main --dry-run)
  check "a dry run removes nothing" "$(removed "$a")" ""
  check "a dry run names the old versions, _update and the old files" \
    "$(grep -c '^would remove' <<< "$out"):$(grep -c '^dry run: would free' <<< "$out")" "7:1"
  check "a dry run writes no log" "$([ -e "$LOG" ] && echo log)" ""
  run
  gone="./_diag/old.log ./_diag/pages/old.log ./_work/_temp/job/old ./_work/_update ./_work/_update/bin ./_work/_update/bin/x "
  for v in 2.330.0 2.331.0; do gone+="./bin.$v ./bin.$v/Runner.Listener "; done
  for v in 2.330.0 2.331.0; do gone+="./externals.$v ./externals.$v/node20 ./externals.$v/node20/node "; done
  check "a run removes only the old versions, _update and the old files" "$(removed "$a")" "$gone"
  check "a run logs the result" "$(grep -c ' done: removed ' "$LOG")" "1"

  # With the real change time, no file is old, whatever its modification time.
  b=actions-runner-2
  updated_runner "$b"
  BEFORE=$(tree "$b")
  unset -f find
  run
  check "a file with an old modification time that changed now stays" "$(removed "$b")" ""
  find() { old_find "$@"; }

  BUSY_DIR=$b
  run
  check "a runner that executes a job is skipped" \
    "$(removed "$b"):$(grep -c "$b executes a job; skipped" "$LOG")" ":1"
  BUSY_DIR=none PGREP_RC=3
  run
  check "a runner is skipped if pgrep fails" "$(removed "$b")" ""
  PGREP_RC=1

  # A self-update that runs: the new version is there, the symlink is old.
  mkdir -p "$HOME/$b/bin.2.333.0"
  echo x > "$HOME/$b/_work/_update/new"
  run
  check "a new version and a fresh _update stay" "$(cd "$HOME/$b" && echo bin.* _work/_update/*)" \
    "bin.2.332.0 bin.2.333.0 bin.backup _work/_update/bin _work/_update/new"

  # Symlinks that lead out of the runner directory.
  c=actions-runner-ui-tests-3
  updated_runner "$c"
  r="$HOME/$c" o="$TMP/clean-outside"
  mkdir -p "$o/_temp" "$o/_update" "$o/diag" "$o/bin.2.330.0"
  for v in _temp _update diag bin.2.330.0; do echo x > "$o/$v/x"; done
  make_old "$o"
  for v in _work _diag bin.2.330.0; do mv "$r/$v" "$r/moved$v"; done
  ln -s "$o" "$r/_work"
  ln -s "$o/diag" "$r/_diag"
  ln -s "$o/bin.2.330.0" "$r/bin.2.330.0"
  run
  check "a run follows no symlink out of the runner directory" \
    "$(command find "$o" -type f | grep -c .):$(grep -c REFUSED "$LOG")" "4:4"
  rm "$r/bin"
  ln -s "$o/bin.2.330.0" "$r/bin"
  mkdir "$r/bin.2.331.0"
  make_old "$r/bin.2.331.0" "$r/bin"
  run
  check "a bin symlink to an unexpected place keeps all the versions" "$([ -d "$r/bin.2.331.0" ] && echo kept)" "kept"

  n=20
  # Set up a new runner directory: its name in d, its path in r.
  next_runner() { n=$((n + 1)); d="actions-runner-$n"; r="$HOME/$d"; updated_runner "$d"; }
  versions() { (cd "$r" && echo bin.2* externals.2*); }
  all_versions=$(next_runner; versions)

  # A self-update switches the symlinks within minutes of its last change.
  next_runner
  touch -h "$r/bin"
  echo x > "$r/externals.2.330.0/node20/new"
  clean_runner "$r"
  check "a version stays after a switch or a change in the last days" "$(versions)" \
    "bin.2.330.0 bin.2.331.0 bin.2.332.0 externals.2.330.0 externals.2.332.0"
  next_runner
  rm "$r/bin" "$r/externals"
  prune_versions "$r"
  check "the versions stay while the symlinks are missing" "$(versions)" "$all_versions"
  next_runner
  command mv "$r/bin.2.332.0" "$r/moved"
  prune_versions "$r"
  check "the versions stay if the current one is missing" "$(versions)" \
    "bin.2.330.0 bin.2.331.0 externals.2.332.0"

  # A job that starts during the cleanup and ends at once: pgrep finds it only
  # at call $JOB_AT. The cleanup must leave this runner alone from then on.
  for JOB_AT in 1 2 3 4 7 8; do
    next_runner
    : > "$TMP/clean-calls"
    (
      pgrep() { echo x >> "$TMP/clean-calls"; [ "$(grep -c x "$TMP/clean-calls")" = "$JOB_AT" ]; }
      clean_runner "$r"
    )
    check "a job at check $JOB_AT stops the cleanup of the runner" \
      "$(grep -c x "$TMP/clean-calls"):$(grep -c "$d executes a job; skipped" "$LOG")" "$JOB_AT:1"
  done
  check "the files of the later steps stay" "$(cd "$r" && echo _work/_temp/job/*)" "_work/_temp/job/old"

  # /System/Volumes/Preboot is another volume than /System on each Mac.
  other_disk() (
    HOME=/
    real_dir() { local p; p=$(cd -P -- "$1" && pwd -P); echo "${p%/}"; }
    is_plain_dir /System "$1" && echo same
  )
  check "is_plain_dir refuses another disk" "$(other_disk Library):$(other_disk Volumes/Preboot)" "same:"

  # A scan that fails says nothing about the age.
  next_runner
  BEFORE=$(tree "$d")
  find() { return 1; }
  clean_runner "$r"
  find() { old_find "$@"; }
  check "a failed age scan keeps everything" "$(removed "$d")" ""
  chmod 000 "$r/externals.2.330.0/node20"
  remove_dir "$r" externals.2.330.0
  chmod 755 "$r/externals.2.330.0/node20"
  check "a directory that find cannot read stays" \
    "$([ -e "$r/externals.2.330.0/node20/node" ] && echo kept):$(grep -c "could not check the age of $r/externals.2.330.0; kept" "$LOG")" "kept:1"

  # Only what is gone counts.
  dd if=/dev/zero of="$r/bin.2.330.0/big" bs=1048576 count=3 2>/dev/null
  dd if=/dev/zero of="$r/_diag/big.log" bs=1048576 count=2 2>/dev/null
  make_old "$r"
  FREED_KB=0
  rm() { return 1; }
  chmod 555 "$r/_diag" "$r/_diag/pages" "$r/_work/_temp" "$r/_work/_temp/job"
  clean_runner "$r"
  unset -f rm
  chmod 755 "$r/_diag" "$r/_diag/pages" "$r/_work/_temp" "$r/_work/_temp/job"
  check "a failed delete is not counted" "$FREED_KB:$(removed "$d")" "0:"
  make_old "$r"
  clean_runner "$r"
  check "the next run finishes a failed delete" "$(versions):$((FREED_KB / 1024))" "bin.2.332.0 externals.2.332.0:5"

  # Directories that are not a runner of the setup script.
  mkdir -p "$HOME/other"
  for d in actions-runner-build-1-old actions-runner-backup-1 actions-runner-backup-1700000000 other/actions-runner-1; do
    updated_runner "$d"
    if [ "$d" = actions-runner-backup-1 ]; then rm "$HOME/$d/.runner"; fi
    BEFORE=$(tree "$d")
    run
    if is_runner_dir "$HOME/$d"; then
      fail "$d is not a runner directory"
    else
      check "$d is not a runner directory" "$(removed "$d")" ""
    fi
  done
  ln -s "$HOME/other/actions-runner-1" "$HOME/actions-runner-9"
  if is_runner_dir "$HOME/actions-runner-9"; then fail "a symlink is not a runner directory"; else pass "a symlink is not a runner directory"; fi
  if (main --force) 2>/dev/null; then fail "an unknown option stops the cleanup"; else pass "an unknown option stops the cleanup"; fi
  exit "$fails"
) || fails=$?

# ---------------------------------------------------------------------------
# The re-registration daemon

(
  # shellcheck source=runner-reregister.sh
  . "$ROOT/runner-reregister.sh"
  # The tests run as the current user: no sudo, no launchctl. as_user keeps
  # its arguments and its standard input, for the check that no secret
  # reaches a process of the runner user.
  as_user() {
    printf '%s\n' "$*" >> "$TMP/as_user.args"
    tee -a "$TMP/as_user.stdin" | "$@"
  }
  h="$TMP/rr-home"
  user_home() { printf '%s' "$h"; }
  me=$(id -un)
  agents="$h/Library/LaunchAgents"
  mkdir -p "$agents"
  LOG="$TMP/rr.log"
  : > "$LOG"
  STATE_DIR="$TMP/rr-state"
  PENDING_DIR="$STATE_DIR/pending" WORK_DIR="$STATE_DIR/work"
  ATTEMPT_DIR="$STATE_DIR/attempts" RESTART_DIR="$STATE_DIR/restart"
  mkdir -p "$PENDING_DIR" "$WORK_DIR" "$ATTEMPT_DIR" "$RESTART_DIR"
  PKG_DIR="$TMP/rr-pkg"
  url=https://github.com/acme
  labels=self-hosted,build

  # Print an inventory line: name $1, directory name $2, URL $3, labels $4.
  inv_line() {
    printf '%s\t%s\t%s\t%s\t%s\n' "$1" "$h/$2" "$me" "${3:-$url}" "${4:-$labels}"
  }
  # Set up the runner directory $1 as setup-runner-mac.sh does: the labels
  # $2 and a LaunchAgent for the label $3.
  set_up() {
    printf '%s\n' "$2" > "$h/$1/.runner-box-labels"
    printf '%s\n' "$agents/actions.runner.acme.$3.plist" > "$h/$1/.service"
  }

  check "with_timeout passes the standard input" "$(printf 'in' | with_timeout 5 cat)" "in"
  start=$(date +%s)
  if with_timeout 1 sleep 30; then fail "with_timeout stops a command that blocks"; else
    check "with_timeout stops a command that blocks" "$(( $(date +%s) - start < 10 ))" "1"
  fi

  inv="$TMP/runners.conf"
  {
    echo "# a comment"
    inv_line box-build-1 actions-runner-build-1
    inv_line box-build-3 actions-runner-build-3
    inv_line box-build-4 actions-runner-build-4
    inv_line box-uitest-1 actions-runner-uitest-1
    inv_line box-build-5 actions-runner-build-5
    inv_line box-build-6 actions-runner-build-6 https://github.com/other
    inv_line box-build-7 actions-runner-build-7
    inv_line box-build-8 actions-runner-build-8
  } > "$inv"
  if read_inventory "$inv"; then
    check "read_inventory reads the runner lines" "$(printf '%s' "$INV" | grep -c .)" "8"
  else
    fail "read_inventory reads the runner lines ($INV_ERROR)"
  fi
  bad_inventory() {
    printf '%s\n' "$2" > "$TMP/bad.conf"
    if read_inventory "$TMP/bad.conf"; then fail "read_inventory refuses $1"; else pass "read_inventory refuses $1"; fi
  }
  bad_inventory "a directory outside the home" \
    "$(inv_line box-build-1 actions-runner-build-1 | sed "s|$h/actions|/tmp/actions|")"
  bad_inventory "a backup directory" "$(inv_line box-build-1 actions-runner-build-1-old)"
  bad_inventory "bad labels" "$(inv_line box-build-1 actions-runner-build-1 "$url" 'a;b')"
  bad_inventory "a name with a leading dot" "$(inv_line .. actions-runner-build-1)"
  bad_inventory "a name with a leading hyphen" "$(inv_line -box-1 actions-runner-build-1)"
  bad_inventory "labels that read as an option" "$(inv_line box-build-1 actions-runner-build-1 "$url" --replace)"
  bad_inventory "a label that reads as an option" "$(inv_line box-build-1 actions-runner-build-1 "$url" a,-b)"
  bad_inventory "the user root" "$(inv_line box-build-1 actions-runner-build-1 | awk -F'\t' -v OFS='\t' '{ $3 = "root"; print }')"
  bad_inventory "a name twice" \
    "$(inv_line box-build-1 actions-runner-build-1)"$'\n'"$(inv_line BOX-build-1 actions-runner-build-2)"
  bad_inventory "a directory twice" \
    "$(inv_line box-build-1 actions-runner-build-1)"$'\n'"$(inv_line box-build-2 actions-runner-build-1)"
  bad_inventory "an extra field (the old form with a plist)" "$(inv_line box-build-1 actions-runner-build-1)"$'\textra'
  read_inventory "$inv"

  # The GitHub list.
  list() { printf '%s' "$1" | python3 -I -c "$LIST_PY" 2>/dev/null; }
  check "LIST_PY reads all the pages" "$(list "$PAGES" | sort)" \
    "$(printf '11\tbox-build-1\n12\tbox-build-2\n20\tlaptop-1\n99\tbox-uitest-1')"
  refuses() { if list "$2" >/dev/null; then fail "LIST_PY refuses $1"; else pass "LIST_PY refuses $1"; fi; }
  refuses "an incomplete list" "$(cat "$FIX/runners-page1.json")"
  refuses "an empty object" "{}"
  refuses "an ID twice" "$(cat "$FIX/runners-page1.json")"$'\x1e''{"total_count": 4, "runners": [{"id": 11, "name": "box-build-1"}]}'
  refuses "a count that changed" "$(cat "$FIX/runners-page1.json")"$'\x1e''{"total_count": 5, "runners": [{"id": 99, "name": "x"}]}'

  # find_missing compares the inventory with GitHub by name, and the local
  # registration with the inventory.
  make_runner "$h/actions-runner-build-1" 11 box-build-1 "$url"
  set_up actions-runner-build-1 "$labels" box-build-1
  make_runner "$h/actions-runner-build-3" 31 box-build-3 "$url/"
  set_up actions-runner-build-3 "$labels" box-build-3
  mkdir -p "$h/actions-runner-build-4"
  make_runner "$h/actions-runner-uitest-1" 30 box-uitest-1 "$url" .runner_migrated
  set_up actions-runner-uitest-1 "$labels" box-uitest-1
  make_runner "$h/actions-runner-build-5" 33 box-build-5 "$url"
  set_up actions-runner-build-5 "$labels" box-build-5
  mkdir -p "$PENDING_DIR/box-build-5"
  make_runner "$h/actions-runner-build-6" 35 box-build-6 https://github.com/other
  set_up actions-runner-build-6 "$labels" box-build-6
  # A runner that an older prefix registered, and a runner with other labels.
  make_runner "$h/actions-runner-build-7" 37 old-build-7 "$url"
  set_up actions-runner-build-7 "$labels" old-build-7
  make_runner "$h/actions-runner-build-8" 38 box-build-8 "$url"
  set_up actions-runner-build-8 self-hosted box-build-8
  # A backup copy that is not in the inventory.
  cp -R "$h/actions-runner-build-3" "$h/actions-runner-build-3-old"
  GH=$(list "$PAGES")
  find_missing "$url" loud
  check "find_missing: only the inventory runners that GitHub has no name of, with a matching registration" "$MISSING" "box-build-3"$'\n'
  check "find_missing logs a name that GitHub gives to another runner" \
    "$(grep -c 'box-uitest-1: GitHub has no runner with ID 30, but has another runner with this name' "$LOG")" "1"
  check "find_missing logs a runner registered under another name" \
    "$(grep -c 'box-build-7: deleted on GitHub, but it is registered as old-build-7' "$LOG")" "1"
  check "find_missing logs a runner with other labels" \
    "$(grep -c 'box-build-8: deleted on GitHub, but its labels (self-hosted) are not' "$LOG")" "1"
  rmdir "$PENDING_DIR/box-build-5"

  # use_service reads .service as data.
  use_runner_by_name box-build-3
  if use_service; then check "use_service reads the LaunchAgent label" "$R_LABEL" "actions.runner.acme.box-build-3"; else fail "use_service reads the LaunchAgent label"; fi
  d3="$h/actions-runner-build-3"
  cp "$d3/.service" "$TMP/service.keep"
  printf '%s\n' "/Library/LaunchAgents/actions.runner.acme.box-build-3.plist" > "$d3/.service"
  if use_service; then fail "use_service refuses a plist outside the LaunchAgents of the user"; else pass "use_service refuses a plist outside the LaunchAgents of the user"; fi
  rm -f "$d3/.service"
  mkfifo "$d3/.service"
  start=$(date +%s)
  if use_service; then fail "use_service refuses a FIFO"; else
    check "use_service refuses a FIFO, with no wait" "$(( $(date +%s) - start < 10 ))" "1"
  fi
  rm -f "$d3/.service"
  cp "$TMP/service.keep" "$d3/.service"

  # The eligibility checks of a normal run and of --check.
  use_runner_by_name box-build-3
  # A fake pgrep: match the pattern against the command line PROC.
  pgrep() { grep -qE -- "$4" <<< "$PROC"; }
  for bin in bin bin.2.335.1; do
    PROC="/Users/me/actions-runner-build-3/$bin/Runner.Worker spawnclient 1 2"
    check "the daemon finds a job in $bin" "$(worker_running && echo worker; listener_running && echo listener)" "worker"
    PROC="/Users/me/actions-runner-build-3/$bin/Runner.Listener run"
    check "the daemon finds a listener in $bin" "$(worker_running && echo worker; listener_running && echo listener)" "listener"
    if (R_LABEL=""; stop_service); then fail "stop_service refuses a listener in $bin"; else pass "stop_service refuses a listener in $bin"; fi
    PROC="/Users/me/actions-runner-build-33/$bin/Runner.Listener run"
    if listener_running; then fail "the daemon: a listener of another runner in $bin"; else pass "the daemon: a listener of another runner in $bin"; fi
  done
  pgrep() { return 3; }
  printf 'x\n' > "$agents/actions.runner.acme.box-build-3.plist"
  if eligible; then fail "eligible refuses a runner if pgrep fails"; else pass "eligible refuses a runner if pgrep fails"; fi
  if (R_LABEL=""; stop_service); then fail "stop_service refuses a runner if pgrep fails"; else pass "stop_service refuses a runner if pgrep fails"; fi
  check "the daemon logs a failed pgrep" "$(grep -c 'pgrep failed (status 3)' "$LOG")" "2"
  # No process of this Mac may count in the tests below.
  pgrep() { return 1; }
  printf 'x\n' > "$agents/actions.runner.acme.box-build-3.plist"
  worker_running() { return 0; }
  if eligible; then fail "eligible refuses a busy runner"; else pass "eligible refuses a busy runner"; fi
  worker_running() { return 1; }
  if eligible; then pass "eligible accepts an idle runner"; else fail "eligible accepts an idle runner"; fi
  rm -f "$R_PLIST"
  if eligible; then fail "eligible refuses a missing plist"; else pass "eligible refuses a missing plist"; fi
  check "eligible logs a missing plist" "$(grep -c 'box-build-3: deleted on GitHub, but its LaunchAgent .* is missing' "$LOG")" "1"
  printf 'x\n' > "$agents/actions.runner.acme.box-build-3.plist"
  use_service

  # A fake launchctl. LOADED is the loaded label; BOOTOUT_OK and BOOTSTRAP_OK
  # say if those succeed; WD_LOADED is the watchdog.
  LOADED="" BOOTOUT_OK=1 BOOTSTRAP_OK=1 WD_LOADED=1 DISABLED="" STARTED=""
  user_launchctl() {
    case "$1 $2" in
      "print gui/$R_UID/$WATCHDOG_LABEL") [ "$WD_LOADED" = 1 ] ;;
      "print gui/"*) [ -n "$LOADED" ] && [ "$2" = "gui/$R_UID/$LOADED" ] ;;
      "print-disabled "*) printf '\t"%s" => disabled\n' "$DISABLED" ;;
      "bootout "*) [ "$BOOTOUT_OK" = 1 ] && LOADED="" ;;
      "bootstrap "*) [ "$BOOTSTRAP_OK" = 1 ] && STARTED+="$3 " && LOADED=$(basename "$3" .plist) ;;
    esac
  }
  LOADED=$R_LABEL BOOTOUT_OK=0
  if stop_service; then fail "stop_service fails if the bootout fails"; else pass "stop_service fails if the bootout fails"; fi
  check "stop_service writes a restart marker first" "$([ -f "$RESTART_DIR/box-build-3" ] && echo yes)" "yes"
  BOOTOUT_OK=1
  if stop_service; then pass "stop_service stops a loaded runner"; else fail "stop_service stops a loaded runner"; fi
  check "stop_service: the LaunchAgent is not loaded" "$LOADED" ""

  # The names of the files in the directory $1, or their count.
  files() { find "$1" -mindepth 1 -maxdepth 1 -exec basename {} \; | sort | tr '\n' ' '; }
  count() { find "$1" -mindepth 1 -maxdepth 1 | grep -c .; }

  # register with a fake runner package. The fake config.sh writes its
  # arguments, the token and its HOME to FAKE_CAPTURE (outside the runner
  # directory), and a registration with no secret in it.
  FAKE_CAPTURE="$TMP/config-capture"
  export FAKE_CAPTURE
  mkdir -p "$PKG_DIR"
  printf '%s\n' '#!/bin/bash' \
    'for f in .runner .runner_migrated .credentials; do [ -e "$f" ] && { echo "$f exists"; exit 9; }; done' \
    'echo /usr/bin:/bin > .path; echo stray > "$HOME/stray"' \
    '[ -n "${FAKE_FAIL:-}" ] && { echo partial > .runner; exit 3; }' \
    'echo "$* token=$ACTIONS_RUNNER_INPUT_TOKEN home=$HOME root=${RUNNER_ALLOW_RUNASROOT:-}" > "$FAKE_CAPTURE"' \
    'printf "{\"agentId\": 501, \"agentName\": \"%s\"}" "$5" > .runner' \
    'echo new > .credentials; echo key > .credentials_rsaparams' > "$PKG_DIR/config.sh"
  chmod +x "$PKG_DIR/config.sh"
  TOKEN=PATSECRET
  api() {
    case "$1 $2" in
      "POST "*"/registration-token") printf '{"token": "REGTOK"}\n201' ;;
      *) printf '\n500' ;;
    esac
  }
  d="$h/actions-runner-build-3"
  echo old > "$d/.credentials"; mv "$d/.runner" "$d/.runner_migrated"; echo /opt/homebrew/bin > "$d/.path"
  before=$(files "$d")
  FAKE_FAIL=1
  export FAKE_FAIL
  if register; then fail "register returns the failure of config.sh"; else pass "register returns the failure of config.sh"; fi
  unset FAKE_FAIL
  check "a failed register changes nothing in the runner directory" \
    "$(files "$d"):$(cat "$d/.credentials")" "$before:old"
  check "a failed register keeps no pending registration and no work directory" \
    "$(find "$PENDING_DIR" "$WORK_DIR" -mindepth 1 | grep -c .)" "0"
  check "a failed register keeps the attempt record" "$([ -f "$ATTEMPT_DIR/box-build-3" ] && echo yes)" "yes"
  if register; then pass "register registers in a copy of the package"; else fail "register registers in a copy of the package"; fi
  p="$PENDING_DIR/box-build-3"
  check "register: config.sh gets the token from the environment, no --replace" \
    "$(sed 's/ home=.*//' "$FAKE_CAPTURE")" "--unattended --url $url --name box-build-3 --labels $labels token=REGTOK"
  case "$(cat "$FAKE_CAPTURE")" in
    *" home=$WORK_DIR/"??????" root=1") pass "register: config.sh runs with HOME in the work directory" ;;
    *) fail "register: config.sh runs with HOME in the work directory" ;;
  esac
  check "register keeps only the registration files and their identity" "$(files "$p")" \
    ".credentials .credentials_rsaparams .runner .runner-box-identity "
  check "register: the identity names the runner, the old and the new ID" "$(cat "$p/$IDENTITY_FILE")" \
    "box-build-3${TAB}$d${TAB}$me${TAB}$url${TAB}$labels${TAB}31${TAB}501"
  check "register removes the work directory and the attempt record" \
    "$(find "$WORK_DIR" "$ATTEMPT_DIR" -mindepth 1 | grep -c .)" "0"
  check "register does not change the runner directory" "$(files "$d")" "$before"

  # install_pending puts the registration in place, also after an interruption.
  echo partial > "$d/.runner$NEW_SUFFIX"
  mkdir -p "$h/.runner-watchdog"; echo 1 > "$h/.runner-watchdog/box-build-3.strikes"
  if install_pending; then pass "install_pending finishes a pending registration"; else fail "install_pending finishes a pending registration"; fi
  check "install_pending: the new registration replaces the old one" \
    "$(cat "$d/.credentials"):$(cat "$d/.credentials_rsaparams"):$([ -e "$d/.runner_migrated" ] && echo old-kept):$(cat "$d/.path")" \
    "new:key::/opt/homebrew/bin"
  check "install_pending: no new file, pending or strike is left" \
    "$(find "$d" "$PENDING_DIR" "$h/.runner-watchdog" -name "*$NEW_SUFFIX" -o -name box-build-3 -o -name '*.strikes' | grep -c .)" "0"
  check "install_pending: the identity file stays out of the runner directory" \
    "$([ -e "$d/$IDENTITY_FILE" ] && echo there)" ""

  # No secret reaches the runner directory, the pending registrations, the
  # log, or the arguments and the standard input of a runner user process.
  secret_files() {
    grep -rlF -e REGTOK -e PATSECRET "$h" "$STATE_DIR" "$LOG" "$TMP/as_user.args" "$TMP/as_user.stdin" 2>/dev/null
  }
  check "no secret in a file of the runner user, the state, the log or a runner user process" "$(secret_files)" ""
  check "no secret in the environment of the daemon" "$(export -p | grep -c -e REGTOK -e PATSECRET)" "0"

  # A pending registration for another identity, or one that a newer
  # registration of the runner replaced, is dropped.
  use_runner_by_name box-build-1
  mkdir -p "$PENDING_DIR/box-build-1"
  echo new > "$PENDING_DIR/box-build-1/.credentials"
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' box-build-1 "$R_DIR" "$me" "$url" self-hosted 11 600 \
    > "$PENDING_DIR/box-build-1/$IDENTITY_FILE"
  if install_pending; then fail "install_pending drops a registration for other labels"; else
    check "install_pending drops a registration for other labels" \
      "$([ -d "$PENDING_DIR/box-build-1" ] && echo kept):$(grep -c 'box-build-1: the pending registration (GitHub ID 600) is for another runner' "$LOG")" ":1"
  fi
  mkdir -p "$PENDING_DIR/box-build-1"
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' box-build-1 "$R_DIR" "$me" "$url" "$labels" 5 600 \
    > "$PENDING_DIR/box-build-1/$IDENTITY_FILE"
  if install_pending; then fail "install_pending drops a registration that a newer one replaced"; else
    check "install_pending drops a registration that a newer one replaced" \
      "$([ -d "$PENDING_DIR/box-build-1" ] && echo kept):$(cat "$h/actions-runner-build-1/.runner" | grep -c 'agentId": 11')" ":1"
  fi

  # A later run keeps the registration of an interrupted run.
  use_runner_by_name box-build-3
  w="$WORK_DIR/aaaaaa"
  mkdir -p "$w/pkg"
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' box-build-7 "$h/actions-runner-build-7" "$me" "$url" "$labels" 37 > "$w/identity"
  printf '{"agentId": 700}' > "$w/pkg/.runner"; echo c > "$w/pkg/.credentials"; echo k > "$w/pkg/.credentials_rsaparams"
  : > "$ATTEMPT_DIR/box-build-7"
  recover_work "$w"
  check "recover_work keeps a complete registration as pending" \
    "$(files "$PENDING_DIR/box-build-7"):$(cut -f7 "$PENDING_DIR/box-build-7/$IDENTITY_FILE")" \
    ".credentials .credentials_rsaparams .runner .runner-box-identity :700"
  check "recover_work removes the work directory and the attempt record" \
    "$([ -e "$w" ] && echo work)$([ -e "$ATTEMPT_DIR/box-build-7" ] && echo attempt)" ""
  rm -rf "${PENDING_DIR:?}/box-build-7"
  w="$WORK_DIR/bbbbbb"
  mkdir -p "$w/pkg"
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' box-build-7 "$h/actions-runner-build-7" "$me" "$url" "$labels" 37 > "$w/identity"
  echo k > "$w/pkg/.credentials_rsaparams"
  recover_work "$w"
  check "recover_work removes an incomplete registration" \
    "$([ -e "$w" ] && echo work):$(count "$PENDING_DIR")" ":0"

  # restart_services starts the runner again unless the user turned it off.
  use_runner_by_name box-build-3
  : > "$RESTART_DIR/box-build-3"
  restart_services
  check "restart_services starts a stopped runner" "$STARTED" "$agents/actions.runner.acme.box-build-3.plist "
  check "restart_services removes the marker" "$(count "$RESTART_DIR")" "0"
  STARTED="" LOADED=""
  : > "$RESTART_DIR/box-build-3"
  BOOTSTRAP_OK=0
  restart_services
  check "a failed start keeps the marker" "$(ls -A "$RESTART_DIR")" "box-build-3"
  BOOTSTRAP_OK=1
  echo box-build-3 > "$h/.runner-watchdog/off"
  restart_services
  check "a runner turned off since stays off" "$STARTED:$(count "$RESTART_DIR")" ":0"
  rm -f "$h/.runner-watchdog/off"
  : > "$RESTART_DIR/box-build-3"
  WD_LOADED=0
  restart_services
  check "a runner stopped with runners-stop.sh stays off" "$STARTED:$(count "$RESTART_DIR")" ":0"
  WD_LOADED=1 DISABLED=actions.runner.acme.box-build-3
  : > "$RESTART_DIR/box-build-3"
  restart_services
  check "a disabled runner stays off" "$STARTED:$(count "$RESTART_DIR")" ":0"

  check "scope_of: org" "$(scope_of https://github.com/acme)" "orgs/acme"
  check "scope_of: repo" "$(scope_of https://github.com/acme/app)" "repos/acme/app"
  exit "$fails"
) < /dev/null || fails=$?

# ---------------------------------------------------------------------------
# install-daemon.sh

(
  # shellcheck source=install-daemon.sh
  . "$ROOT/install-daemon.sh"
  d="$TMP/acl-dir"
  mkdir -p "$d"
  stat() { printf '0 755\n'; }
  ls() { printf 'drwxr-xr-x  2 root  wheel  64 Dec 21 12:00 %s\n' "$d"; }
  if root_only_dir "$d" 2>/dev/null; then pass "root_only_dir accepts a root directory"; else fail "root_only_dir accepts a root directory"; fi
  refuses_dir() { if root_only_dir "$d" 2>/dev/null; then fail "root_only_dir refuses $1"; else pass "root_only_dir refuses $1"; fi; }
  ls() { printf 'drwxr-xr-x+ 2 root  wheel  64 Dec 21 12:00 %s\n 0: user:someone allow add_file\n' "$d"; }
  refuses_dir "an ACL"
  # ls shows "@", not "+", if the directory has extended attributes too.
  ls() { printf 'drwxr-xr-x@ 2 root  wheel  64 Dec 21 12:00 %s\n 0: user:someone allow add_file,add_subdirectory\n' "$d"; }
  refuses_dir "an ACL on a directory with extended attributes"
  ls() { return 1; }
  refuses_dir "a directory whose ACL it cannot read"
  ls() { printf 'drwxr-xr-x  2 root  wheel  64 Dec 21 12:00 %s\n' "$d"; }
  stat() { printf '501 755\n'; }
  refuses_dir "a directory of another owner"
  stat() { printf '0 775\n'; }
  refuses_dir "a directory that a group can write"
  f="$TMP/acl-file"
  : > "$f"
  stat() { printf '0 755\n'; }
  ls() { printf -- '-rwxr-xr-x  1 root  wheel  64 Dec 21 12:00 %s\n' "$f"; }
  if root_only_file "$f" 2>/dev/null; then pass "root_only_file accepts a root file"; else fail "root_only_file accepts a root file"; fi
  ls() { printf -- '-rwxr-xr-x@ 1 root  wheel  64 Dec 21 12:00 %s\n 0: user:someone allow write\n' "$f"; }
  if root_only_file "$f" 2>/dev/null; then fail "root_only_file refuses an ACL"; else pass "root_only_file refuses an ACL"; fi
  unset -f stat ls

  # inventory_lines computes the runners of a runner.conf.
  # shellcheck source=runner-lib.sh
  . "$ROOT/runner-lib.sh"
  # shellcheck source=runner-reregister.sh
  . "$ROOT/runner-reregister.sh"
  printf '%s\n' "RUNNER_URL=https://github.com/acme" "RUNNER_PREFIX=box-" "LABELS=self-hosted,macOS" \
    "GROUP=build:2:build" "GROUP=uitest:1:" > "$TMP/inv-runner.conf"
  load_config "$TMP/inv-runner.conf"
  check_groups
  check "inventory_lines: one line per runner of the groups" "$(inventory_lines bob /Users/bob)" \
    "box-build-1${TAB}/Users/bob/actions-runner-build-1${TAB}bob${TAB}https://github.com/acme${TAB}self-hosted,macOS,build"$'\n'"box-build-2${TAB}/Users/bob/actions-runner-build-2${TAB}bob${TAB}https://github.com/acme${TAB}self-hosted,macOS,build"$'\n'"box-uitest-1${TAB}/Users/bob/actions-runner-uitest-1${TAB}bob${TAB}https://github.com/acme${TAB}self-hosted,macOS"

  # update_inventory reads runner.conf as the runner user, keeps the lines of
  # the other users, and writes only after a yes.
  me=$(id -un)
  user_home() { printf '/Users/%s' "$1"; }
  sudo() { shift 3; "$@"; }
  REREGISTER_STATE_DIR="$TMP/inst-state" REREGISTER_INVENTORY="$TMP/inst-runners.conf"
  mkdir -p "$REREGISTER_STATE_DIR"
  printf 'x-1\t/Users/other/actions-runner-1\tother\thttps://github.com/acme\tself-hosted\n' > "$REREGISTER_INVENTORY"
  confirm() { return 0; }
  update_inventory "$me" "$TMP/inv-runner.conf" > /dev/null
  check "update_inventory keeps the lines of other users and adds the runners" \
    "$(grep -v '^#' "$REREGISTER_INVENTORY" | cut -f1 | tr '\n' ' ')" "x-1 box-build-1 box-build-2 box-uitest-1 "
  confirm() { return 1; }
  check "update_inventory asks nothing if the inventory does not change" \
    "$(update_inventory "$me" "$TMP/inv-runner.conf")" "The inventory of $me does not change."
  printf 'GROUP=extra:1:\n' >> "$TMP/inv-runner.conf"
  out=$(update_inventory "$me" "$TMP/inv-runner.conf" 2>&1)
  check "update_inventory shows the new runners and changes nothing without a yes" \
    "$(grep -c 'box-extra-1' <<< "$out"):$(grep -c 'The inventory did not change' <<< "$out"):$(grep -c box-extra-1 "$REREGISTER_INVENTORY")" "1:1:0"

  # remove_daemon reports what it could not delete.
  root_only_path() { :; }
  launchctl() { return 1; }
  REREGISTER_DIR="$TMP/rm/etc" REREGISTER_BIN_DIR="$TMP/rm/bin" REREGISTER_STATE_DIR="$TMP/rm/state"
  REREGISTER_PLIST="$TMP/rm/d.plist" REREGISTER_BIN="$REREGISTER_BIN_DIR/run" REREGISTER_PKG_DIR="$REREGISTER_BIN_DIR/pkg"
  REREGISTER_TOKEN_FILE="$REREGISTER_DIR/token" REREGISTER_INVENTORY="$REREGISTER_DIR/runners.conf"
  mkdir -p "$REREGISTER_DIR" "$REREGISTER_PKG_DIR" "$REREGISTER_STATE_DIR"
  : > "$REREGISTER_TOKEN_FILE"; : > "$REREGISTER_TOKEN_FILE.tmp"
  if out=$(rm() { :; }; remove_daemon 2>&1); then fail "remove_daemon reports a token that stays"; else
    check "remove_daemon reports a token that stays" "$(grep -c "Could not remove:.*$REREGISTER_TOKEN_FILE $REREGISTER_TOKEN_FILE.tmp" <<< "$out")" "1"
  fi
  if (remove_daemon > /dev/null 2>&1) && [ ! -e "$REREGISTER_DIR" ]; then pass "remove_daemon removes the token and its .tmp file"; else fail "remove_daemon removes the token and its .tmp file"; fi
  exit "$fails"
) || fails=$?

# ---------------------------------------------------------------------------
# keep_awake_off

(
  # shellcheck source=runner-lib.sh
  . "$ROOT/runner-lib.sh"
  CAFFEINATE_PLIST="$TMP/caffeinate.plist" PMSET_SNAPSHOT="$TMP/no-snapshot" LOADED=1 BOOTOUT=1
  sudo() { "$@"; }
  pmset() { :; }
  # A bootout with BOOTOUT=slow ends only during the first sleep.
  sleep() { [ "$BOOTOUT" != slow ] || LOADED=0; }
  launchctl() {
    case "$1" in
      print) [ "$LOADED" = 1 ] ;;
      bootout) [ "$BOOTOUT" = 0 ] && LOADED=0 ;;
    esac
  }
  if keep_awake_off > /dev/null 2>&1; then fail "keep_awake_off reports a daemon that still runs"; else pass "keep_awake_off reports a daemon that still runs"; fi
  : > "$CAFFEINATE_PLIST"
  keep_awake_off > /dev/null 2>&1
  check "keep_awake_off keeps the plist of a daemon that still runs" "$?:$(ls "$CAFFEINATE_PLIST")" "1:$CAFFEINATE_PLIST"
  BOOTOUT=0
  keep_awake_off > /dev/null 2>&1
  check "keep_awake_off removes the daemon" "$?:$LOADED:$(ls "$CAFFEINATE_PLIST" 2>/dev/null)" "0:0:"
  LOADED=1 BOOTOUT=slow
  : > "$CAFFEINATE_PLIST"
  keep_awake_off > /dev/null 2>&1
  check "keep_awake_off waits for a daemon that stops late" "$?:$LOADED:$(ls "$CAFFEINATE_PLIST" 2>/dev/null)" "0:0:"
  exit "$fails"
) || fails=$?

# ---------------------------------------------------------------------------
# The settings in runner.conf

(
  set -euo pipefail
  HOME="$TMP/conf-home"
  # shellcheck source=runner-lib.sh
  . "$ROOT/runner-lib.sh"
  set +e
  conf="$TMP/runner.conf"
  printf '%s\n' "RUNNER_URL=https://github.com/acme" "RUNNER_PREFIX=\"box-\"" \
    "LABELS=self-hosted" "KEEP_AWAKE=no" "GROUP=build:2:build" \
    "AUTO_REREGISTER=yes" "ALLOWED_PREFIXES=box-,laptop-" \
    "ALERT_CMD=notify --title 'Runner box'" "DISK_LOW_FREE_GB=35" > "$conf"
  load_config "$conf"
  check "load_config removes the quotes of a value" "$RUNNER_PREFIX" "box-"
  check "load_config keeps the quotes of ALERT_CMD" "$ALERT_CMD" "notify --title 'Runner box'"
  check "load_config reads the new settings" "$AUTO_REREGISTER $ALLOWED_PREFIXES" "yes box-,laptop-"
  check_groups
  save_config "$conf"
  load_config "$conf"
  check "save_config keeps the new settings" "$AUTO_REREGISTER|$ALLOWED_PREFIXES|$ALERT_CMD|$DISK_LOW_FREE_GB" \
    "yes|box-,laptop-|notify --title 'Runner box'|35"
  AUTO_REREGISTER="" ALLOWED_PREFIXES="" ALERT_CMD=""
  save_config "$conf"
  check "save_config writes no empty AUTO_REREGISTER" "$(grep -c '^AUTO_REREGISTER' "$conf")" "0"
  check "save_config writes the empty allowlist settings" \
    "$(grep -E '^(ALLOWED_PREFIXES|ALERT_CMD)=' "$conf")" "ALLOWED_PREFIXES="$'\n'"ALERT_CMD="

  printf '%s\n' "ALERT_CMD=notify token=" "LABELS = a,b " > "$conf"
  load_config "$conf"
  check "load_config keeps a = at the end of a value" "$ALERT_CMD|$LABELS" "notify token=|a,b"

  if check_prefixes "box- , laptop-"; then
    check "check_prefixes removes spaces" "$VALID" "box-,laptop-"
  else
    fail "check_prefixes removes spaces"
  fi
  if check_prefixes ""; then check "check_prefixes accepts empty" "$VALID" ""; else fail "check_prefixes accepts empty"; fi
  if check_prefixes "box-,a b"; then fail "check_prefixes refuses a space"; else pass "check_prefixes refuses a space"; fi

  for v in "" 0 50; do
    if check_disk_limit "$v"; then check "check_disk_limit accepts '$v'" "$VALID" "$v"; else fail "check_disk_limit accepts '$v'"; fi
  done
  for v in -1 10% 5GB; do
    if check_disk_limit "$v"; then fail "check_disk_limit refuses $v"; else pass "check_disk_limit refuses $v"; fi
  done

  # A name or a label that starts with "-" reads as an option of config.sh,
  # and the daemon refuses a name that starts with ".".
  for v in -box- .box- --replace; do
    if check_prefix "$v"; then fail "check_prefix refuses $v"; else pass "check_prefix refuses $v"; fi
  done
  if check_prefix "_box-"; then pass "check_prefix accepts _box-"; else fail "check_prefix accepts _box-"; fi
  for v in --replace "a,-b" "a,.b"; do
    if check_labels "$v"; then fail "check_labels refuses $v"; else pass "check_labels refuses $v"; fi
  done

  # A fake pgrep: match the pattern against the command line PROC.
  pgrep() { grep -qE -- "$4" <<< "$PROC"; }
  for bin in bin bin.2.335.1; do
    PROC="/Users/me/actions-runner-build-1/$bin/Runner.Worker spawnclient 1 2"
    if runner_busy build-1; then pass "runner_busy finds a job in $bin"; else fail "runner_busy finds a job in $bin"; fi
    if runner_busy build-11 || runner_busy 1; then
      fail "runner_busy: a job in $bin of another runner"
    else
      pass "runner_busy: a job in $bin of another runner"
    fi
  done
  PROC="/Users/me/actions-runner-build-1/bin/Runner.Listener run"
  if runner_busy build-1; then fail "runner_busy: a listener is not a job"; else pass "runner_busy: a listener is not a job"; fi
  pgrep() { return 3; }
  if err=$(runner_busy build-1 2>&1); then
    check "runner_busy: a failed pgrep counts as busy" "$err" "pgrep failed (status 3), so actions-runner-build-1 counts as busy."
  else
    fail "runner_busy: a failed pgrep counts as busy"
  fi
  unset -f pgrep

  # runners-stop.sh with a fake pgrep that returns PGREP_RC, and a fake
  # launchctl that stops nothing and writes its arguments to a file.
  mkdir -p "$TMP/stop-bin" "$TMP/stop-home"
  printf '#!/bin/bash\nexit "$PGREP_RC"\n' > "$TMP/stop-bin/pgrep"
  printf '#!/bin/bash\necho "$*" >> "%s"\n' "$TMP/stop.args" > "$TMP/stop-bin/launchctl"
  chmod +x "$TMP/stop-bin/pgrep" "$TMP/stop-bin/launchctl"
  for v in 0:refused 1:stopped 3:refused; do
    rm -f "$TMP/stop.args"
    HOME="$TMP/stop-home" PATH="$TMP/stop-bin:$PATH" PGREP_RC=${v%:*} "$ROOT/runners-stop.sh" >/dev/null 2>&1
    check "runners-stop.sh with pgrep status ${v%:*}" "$(if [ -e "$TMP/stop.args" ]; then echo stopped; else echo refused; fi)" "${v#*:}"
  done

  GITHUB_LIST="11${TAB}Box-1"$'\n'"22${TAB}new-1"
  check "github_name_of prints the name of the ID in lower case" "$(github_name_of 11)" "box-1"
  check "github_name_of prints nothing for an ID that GitHub has not" "$(github_name_of 33)" ""
  check "github_name_of prints nothing for no ID" "$(github_name_of "")" ""
  exit "$fails"
) || fails=$?

echo
if [ "$fails" -eq 0 ]; then
  echo "All tests passed."
else
  echo "$fails test(s) failed."
  exit 1
fi
