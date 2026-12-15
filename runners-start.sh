#!/bin/bash
# runners-start.sh
# Start the runners and the watchdog again after runners-stop.sh.
#
# The runners start before the watchdog, so the watchdog never tries to
# kickstart a service that is not loaded yet. Old strike counts are cleared,
# so the watchdog does not restart a runner that is still connecting.
#
# A runner that runners-manage.sh turned off (its name is in
# ~/.runner-watchdog/off) stays off: the script keeps it disabled and does
# not start it. Turn it on with runners-manage.sh.
#
# Usage: ./runners-start.sh

set -euo pipefail

AGENTS="$HOME/Library/LaunchAgents"
WATCHDOG_PLIST="$AGENTS/com.ben.runner-watchdog.plist"
OFF_FILE="$HOME/.runner-watchdog/off"

uid=$(id -u)

# Return 0 if the LaunchAgent label $1 belongs to a runner in the off file.
# svc.sh gives the LaunchAgent the label actions.runner.<scope>.<runner name>.
is_off_label() {
  local name
  [ -f "$OFF_FILE" ] || return 1
  while IFS= read -r name || [ -n "$name" ]; do
    [ -n "$name" ] || continue
    case "$1" in "actions.runner."*".$name") return 0 ;; esac
  done < "$OFF_FILE"
  return 1
}

rm -f "$HOME"/.runner-watchdog/*.strikes

plists=()
for p in "$AGENTS"/actions.runner.*.plist; do
  [ -e "$p" ] && plists+=("$p")
done
plists+=("$WATCHDOG_PLIST")

for p in "${plists[@]}"; do
  label=$(basename "$p" .plist)
  if is_off_label "$label"; then
    # runners-manage.sh disabled it already. Disable it again, in case.
    launchctl disable "gui/$uid/$label"
    echo "off       $label (runners-manage.sh turns it on)"
    continue
  fi
  # Undo runners-stop.sh --persist. This is a no-op if the service is enabled.
  launchctl enable "gui/$uid/$label"
  if launchctl print "gui/$uid/$label" >/dev/null 2>&1; then
    echo "running   $label"
  else
    launchctl bootstrap "gui/$uid" "$p"
    echo "started   $label"
  fi
done
