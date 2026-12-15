#!/bin/bash
# runners-manage.sh
# Turn runners off and on for a time, and turn keep-awake on and off. Use it
# on a dev Mac that also hosts runners: turn some runners off during heavy
# work, and turn them on again later.
#
# Usage: ./runners-manage.sh            (interactive)
#        ./runners-manage.sh [--status] [--run GROUP=N]... [--run N] [--all] [--none]
#                            [--awake yes|no] [--force]
#   --status        print the status and change nothing
#   --run GROUP=N   run N runners of GROUP: 0 to the count of the group, or
#                   "all". Repeat it for more groups.
#   --run N         the same, for the one group with no name
#   --all           run all the runners
#   --none          run no runner
#   --awake yes|no  keep the Mac awake (yes), or let it sleep normally (no)
#   --force         stop a runner that executes a job (the job fails)
# You can combine the flags. If two flags set the same group, the last flag
# applies.
#
# With no arguments, the script prints the status. Then it asks how many
# runners of each group to run, and whether the Mac stays awake. Press Enter
# to keep a value. Then it applies the answers and prints the status again.
#
# A runner that is off: its LaunchAgent is disabled and not loaded, and its
# name is in ~/.runner-watchdog/off. It stays registered on GitHub, and
# GitHub shows it as offline. setup-runner-mac.sh, runners-start.sh and the
# watchdog keep it off. Only this script turns it on again.
#
# To lower a group, the script stops the idle runners first, the highest
# numbers first. It refuses to stop a runner that executes a job, unless you
# pass --force (or answer y in the interactive mode). It checks all the groups
# before the first change. To raise a group, it turns on the lowest numbers
# first.
#
# The script never registers, removes or registers again a runner on GitHub,
# so it needs no token. To change the groups, use
# ./setup-runner-mac.sh --reconfigure.
#
# Keep-awake changes the power settings (with sudo), and writes KEEP_AWAKE to
# runner.conf, so that a later run of setup-runner-mac.sh keeps it.
#
# Put runner-lib.sh next to this script.

set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
CONFIG="$HERE/runner.conf"
USAGE="Usage: $0 [--status] [--run GROUP=N]... [--run N] [--all] [--none] [--awake yes|no] [--force]"

usage() {
  echo "$USAGE" >&2
  exit 2
}

die() {
  echo "$*" >&2
  exit 1
}

if [ ! -f "$HERE/runner-lib.sh" ]; then
  die "Put runner-lib.sh next to this script."
fi
# shellcheck source=runner-lib.sh
. "$HERE/runner-lib.sh"

# ---------------------------------------------------------------------------
# Arguments

interactive=0
status_only=0
force=0
awake=""
# One "GROUP=N" entry per request. GROUP "*" means all the groups. The groups
# are not known yet, so the script checks the entries after it reads runner.conf.
runs=()
[ "$#" -gt 0 ] || interactive=1
while [ "$#" -gt 0 ]; do
  case "$1" in
    --status) status_only=1 ;;
    --run)
      [ "$#" -ge 2 ] || usage
      case "$2" in
        *=*) runs+=("$2") ;;
        *)   runs+=("=$2") ;;
      esac
      shift ;;
    --all)  runs+=("*=all") ;;
    --none) runs+=("*=0") ;;
    --awake)
      [ "$#" -ge 2 ] || usage
      check_yes_no "$2" || { echo "--awake takes yes or no." >&2; usage; }
      awake=$VALID
      shift ;;
    --force) force=1 ;;
    -h|--help) echo "$USAGE"; exit 0 ;;
    *) usage ;;
  esac
  shift
done
if [ "$status_only" = 1 ] && { [ "${#runs[@]}" -gt 0 ] || [ -n "$awake" ]; }; then
  echo "--status changes nothing. Do not use it with --run, --all, --none or --awake." >&2
  usage
fi

# ---------------------------------------------------------------------------
# Settings

[ -f "$CONFIG" ] || die "There is no $CONFIG. Run ./setup-runner-mac.sh first."
load_config "$CONFIG"
check_prefix "$RUNNER_PREFIX" \
  || die "runner.conf has a bad value: RUNNER_PREFIX=$RUNNER_PREFIX. Run ./setup-runner-mac.sh to correct it."
RUNNER_PREFIX=$VALID
check_groups \
  || die "runner.conf has a bad value: $GROUP_ERROR. Run ./setup-runner-mac.sh to correct it."
build_wanted
uid=$(id -u)

# ---------------------------------------------------------------------------
# State of the runners

# Read the state of each wanted runner k (an index of WANTED_IDS):
#   R_LABEL[k]   the LaunchAgent label; empty if setup did not set up the runner
#   R_OFF[k]     1 if the runner is in the off file
#   R_LOADED[k]  1 if the LaunchAgent is loaded
#   R_BUSY[k]    1 if the runner executes a job
read_state() {
  local k id label
  R_LABEL=() R_OFF=() R_LOADED=() R_BUSY=()
  for k in "${!WANTED_IDS[@]}"; do
    id=${WANTED_IDS[k]}
    label=""
    if is_configured "$id"; then
      label=$(runner_agent_label "$id") || label=""
    fi
    R_LABEL+=("$label")
    if is_off "$(runner_name "$id")"; then R_OFF+=(1); else R_OFF+=(0); fi
    if [ -n "$label" ] && agent_loaded "$label"; then R_LOADED+=(1); else R_LOADED+=(0); fi
    if runner_busy "$id"; then R_BUSY+=(1); else R_BUSY+=(0); fi
  done
}

# Return 0 if runner k is set up on this host and is not off.
runner_on() {
  [ -n "${R_LABEL[$1]}" ] && [ "${R_OFF[$1]}" = 0 ]
}

# Set ON_COUNT to the number of runners of group $1 that are on.
count_on() {
  local k
  ON_COUNT=0
  for k in "${!WANTED_IDS[@]}"; do
    if [ "${WANTED_GROUPS[k]}" = "$1" ] && runner_on "$k"; then
      ON_COUNT=$((ON_COUNT + 1))
    fi
  done
}

# Print the title of group $1.
group_title() {
  if [ -z "${GROUP_NAMES[$1]}" ]; then
    printf 'Runners'
  else
    printf 'Group %s' "${GROUP_NAMES[$1]}"
  fi
}

print_status() {
  local g k name state work note not_set_up="" not_loaded=""
  if keep_awake_active; then
    echo "Keep-awake: on"
  elif [ -f "$PMSET_SNAPSHOT" ]; then
    echo "Keep-awake: off, but the power settings are changed (pass --awake no to restore them)"
  else
    echo "Keep-awake: off"
  fi
  for g in "${!GROUP_NAMES[@]}"; do
    count_on "$g"
    echo "$(group_title "$g"): $ON_COUNT/${GROUP_COUNTS[g]} on"
    for k in "${!WANTED_IDS[@]}"; do
      [ "${WANTED_GROUPS[k]}" = "$g" ] || continue
      name=$(runner_name "${WANTED_IDS[k]}")
      note=""
      if [ -z "${R_LABEL[k]}" ]; then
        state="-"
        note="not set up"
        not_set_up+=" $name"
      elif [ "${R_OFF[k]}" = 1 ]; then
        state=off
      else
        state=on
        if [ "${R_LOADED[k]}" = 0 ]; then
          note="not loaded"
          not_loaded+=" $name"
        fi
      fi
      if [ "${R_BUSY[k]}" = 1 ]; then work=busy; else work=idle; fi
      printf '  %-28s %-4s %-5s %s\n' "$name" "$state" "$work" "$note"
    done
  done
  if [ -n "$not_set_up" ]; then
    echo "Not set up on this Mac:$not_set_up. Run ./setup-runner-mac.sh to set them up."
  fi
  if [ -n "$not_loaded" ]; then
    echo "On, but not loaded:$not_loaded. Run ./runners-start.sh to start them."
  fi
}

# ---------------------------------------------------------------------------
# Wanted counts

# The number of runners to run for each group; empty for no change.
targets=()
for g in "${!GROUP_NAMES[@]}"; do targets+=(""); done

# The check of a number of runners to run: 0 to RUN_MAX, or "all".
check_run_count() {
  case "$(lower "$1")" in
    all) VALID=$RUN_MAX; return 0 ;;
    0) VALID=0; return 0 ;;
  esac
  check_count "$1" || return 1
  [ "$VALID" -le "$RUN_MAX" ]
}

# Print the names of the groups, for a message.
group_list() {
  local g out=""
  for g in "${!GROUP_NAMES[@]}"; do out+="${out:+, }${GROUP_NAMES[g]:-(no name)}"; done
  printf '%s' "$out"
}

# Apply the "GROUP=N" entries of runs to targets.
for r in ${runs[@]+"${runs[@]}"}; do
  grp=${r%%=*}
  val=${r#*=}
  found=0
  for g in "${!GROUP_NAMES[@]}"; do
    if [ "$grp" != "*" ] && [ "$grp" != "${GROUP_NAMES[g]}" ]; then continue; fi
    found=1
    RUN_MAX=${GROUP_COUNTS[g]}
    if ! check_run_count "$val"; then
      die "Bad count for $(group_title "$g"): $val. Use 0 to $RUN_MAX, or all."
    fi
    targets[g]=$VALID
  done
  if [ "$found" = 0 ]; then
    if [ -z "$grp" ]; then
      die "--run N works only for one group with no name. Use --run GROUP=N. The groups: $(group_list)."
    fi
    die "runner.conf has no group $grp. The groups: $(group_list)."
  fi
done

read_state

if [ "$status_only" = 1 ] || { [ "$interactive" = 0 ] && [ "${#runs[@]}" -eq 0 ] && [ -z "$awake" ]; }; then
  print_status
  exit 0
fi

if keep_awake_active; then awake_now=yes; else awake_now=no; fi
# A keep-awake "on" that stopped before it installed the caffeinate daemon
# leaves a power snapshot and changed settings. The state is then mixed, so
# apply a yes or a no answer even if it equals awake_now.
awake_mixed=0
if [ "$awake_now" = no ] && [ -f "$PMSET_SNAPSHOT" ]; then awake_mixed=1; fi

if [ "$interactive" = 1 ]; then
  print_status
  echo
  for g in "${!GROUP_NAMES[@]}"; do
    count_on "$g"
    RUN_MAX=${GROUP_COUNTS[g]}
    if [ -z "${GROUP_NAMES[g]}" ]; then
      text="Runners to run (0-$RUN_MAX)"
    else
      text="Runners of ${GROUP_NAMES[g]} to run (0-$RUN_MAX)"
    fi
    ask answer "$(group_title "$g")" "$text" "Enter a whole number from 0 to $RUN_MAX, or all." \
      check_run_count "$ON_COUNT"
    targets[g]=$answer
  done
  # In the mixed state, the question has no default: Enter must not run sudo
  # and change the power settings. The user answers yes or no.
  awake_default=$awake_now
  if [ "$awake_mixed" = 1 ]; then awake_default=""; fi
  ask answer KEEP_AWAKE "Keep the Mac awake? (yes/no)" "Enter yes or no." check_yes_no "$awake_default"
  # The current value (Enter) changes nothing, also not runner.conf. In the
  # mixed state, each answer applies.
  if [ "$answer" != "$awake_now" ] || [ "$awake_mixed" = 1 ]; then awake=$answer; fi
fi

# ---------------------------------------------------------------------------
# The changes. Find all of them before the first change.

stops=() starts=() busy_names="" rc=0
for g in "${!GROUP_NAMES[@]}"; do
  want=${targets[g]}
  [ -n "$want" ] || continue
  count_on "$g"
  if [ "$ON_COUNT" -gt "$want" ]; then
    need=$((ON_COUNT - want))
    # The idle runners first, then the busy runners. In each part, the
    # highest numbers first.
    for b in 0 1; do
      for ((k = ${#WANTED_IDS[@]} - 1; k >= 0 && need > 0; k--)); do
        if [ "${WANTED_GROUPS[k]}" = "$g" ] && runner_on "$k" && [ "${R_BUSY[k]}" = "$b" ]; then
          stops+=("$k")
          need=$((need - 1))
          if [ "$b" = 1 ]; then busy_names+=" $(runner_name "${WANTED_IDS[k]}")"; fi
        fi
      done
    done
  elif [ "$ON_COUNT" -lt "$want" ]; then
    need=$((want - ON_COUNT))
    for k in "${!WANTED_IDS[@]}"; do
      [ "$need" -gt 0 ] || break
      if [ "${WANTED_GROUPS[k]}" = "$g" ] && [ -n "${R_LABEL[k]}" ] && [ "${R_OFF[k]}" = 1 ]; then
        starts+=("$k")
        need=$((need - 1))
      fi
    done
    if [ "$need" -gt 0 ]; then
      echo "$(group_title "$g"): $need of the wanted runners are not set up on this Mac. Run ./setup-runner-mac.sh to set them up." >&2
      rc=1
    fi
  fi
done

if [ -n "$busy_names" ] && [ "$force" = 0 ]; then
  echo "These runners execute a job:$busy_names" >&2
  if [ "$interactive" = 1 ]; then
    answer=""
    read -rp "Stop them anyway? Their jobs fail. [y/N]: " answer || echo
    case "$(lower "$(trim "$answer")")" in
      y|yes) ;;
      *) die "Nothing changed." ;;
    esac
  else
    die "Wait for the jobs to finish, or pass --force (the jobs fail). Nothing changed."
  fi
fi

# Turn off runner k.
stop_runner() {
  local k=$1 id name label
  id=${WANTED_IDS[k]}
  name=$(runner_name "$id")
  label=${R_LABEL[k]}
  # Check an idle runner again: it can accept a job after the first check.
  # A busy runner gets here only with --force or after the answer y.
  if [ "$force" = 0 ] && [ "${R_BUSY[k]}" = 0 ] && runner_busy "$id"; then
    echo "$name accepted a job. It stays on." >&2
    rc=1
    return 0
  fi
  # Write the off file first, so that setup and runners-start.sh keep the
  # runner off also if a launchctl command fails.
  off_add "$name"
  launchctl disable "gui/$uid/$label"
  if agent_loaded "$label" && ! launchctl bootout "gui/$uid/$label"; then
    echo "launchctl bootout failed for $label." >&2
    rc=1
  fi
  rm -f "$STATE_DIR/$name.strikes"
  echo "off: $name"
}

# Turn on runner k.
start_runner() {
  local k=$1 id name label plist
  id=${WANTED_IDS[k]}
  name=$(runner_name "$id")
  label=${R_LABEL[k]}
  off_remove "$name"
  launchctl enable "gui/$uid/$label"
  # Clear old strike counts, so that the watchdog does not restart a runner
  # that is still connecting.
  rm -f "$STATE_DIR/$name.strikes"
  if agent_loaded "$label"; then
    echo "on: $name"
    return 0
  fi
  plist=$(runner_plist "$id")
  if launchctl bootstrap "gui/$uid" "$plist"; then
    echo "on: $name"
  else
    echo "launchctl bootstrap failed for $plist." >&2
    rc=1
  fi
}

changed=0
for k in ${stops[@]+"${stops[@]}"}; do
  stop_runner "$k"
  changed=1
done
for k in ${starts[@]+"${starts[@]}"}; do
  start_runner "$k"
  changed=1
done

if [ -n "$awake" ]; then
  if [ "$awake" != "$awake_now" ] || [ "$awake_mixed" = 1 ]; then
    if [ "$awake" = yes ]; then keep_awake_on; else keep_awake_off; fi
    changed=1
  fi
  # Write the value to runner.conf, so that a later run of setup keeps it.
  if [ "$KEEP_AWAKE" != "$awake" ]; then
    KEEP_AWAKE=$awake
    save_config "$CONFIG"
    echo "Saved KEEP_AWAKE=$awake in $CONFIG"
  fi
fi

echo
if [ "$changed" = 0 ]; then
  echo "Nothing to change."
fi
read_state
print_status
exit "$rc"
