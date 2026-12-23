#!/bin/bash
# install-daemon.sh  (root, from a root-owned clone)
#
# Installs, updates or removes the re-registration daemon
# (runner-reregister.sh). Run it only from a clone that root owns and that
# no other user can change, for example /usr/local/src/macos-runner-box:
#
#   sudo -H /usr/bin/git clone <URL of this repo> /usr/local/src/macos-runner-box
#   sudo -H /usr/bin/git -C /usr/local/src/macos-runner-box fetch
#   sudo -H /usr/bin/git -C /usr/local/src/macos-runner-box checkout --detach <commit>
#   sudo -H /usr/local/src/macos-runner-box/install-daemon.sh [--new-token] USER RUNNER_CONF
#   sudo -H /usr/local/src/macos-runner-box/install-daemon.sh --remove
#
# USER is the runner user. RUNNER_CONF is the runner.conf of that user
# (setup-runner-mac.sh prints its path). The script reads it as that user, as
# data, and computes the runners of that user: their names, directories, URL
# and labels. It shows them, and writes them to the inventory of the daemon
# after a yes on the terminal. The daemon registers again only these runners.
#
# As root, the script also downloads the runner package, checks it against
# the SHA-256 in the release notes of GitHub, and installs it for the daemon.
# It installs runner-reregister.sh from this clone and the LaunchDaemon. The
# re-registration PAT is read on the terminal by root (runner-reregister.sh
# --store-token): no process of the runner user gets it. --new-token asks
# for a new PAT; else the script asks only if the stored PAT fails.
#
# The script refuses to run from a clone that another user can change, and
# to install into a directory on whose path another user can write.

# die exits, so "a && b || die" never runs die after a good "b".
# shellcheck disable=SC2015
set -uo pipefail

die() { echo "$*" >&2; exit 1; }

# Return 0 if the file or directory $1 has no ACL.
no_acl() {
  local acl
  # ls -e prints each ACL entry on a line of its own after the first line.
  # The first line shows "@", not "+", if it also has extended
  # attributes, so count the lines. stat cannot show an ACL.
  # shellcheck disable=SC2012
  acl=$(ls -led "$1" 2>/dev/null) || { echo "Could not read the ACL of $1." >&2; return 1; }
  if [ -z "$acl" ] || [ "$(printf '%s\n' "$acl" | wc -l | tr -d ' ')" != 1 ]; then
    echo "$1 has an ACL." >&2
    return 1
  fi
  case "$acl" in ??????????+*) echo "$1 has an ACL." >&2; return 1 ;; esac
}

# Return 0 if the directory $1 is safe for root: not a symbolic link, owned
# by root, with no write permission and no ACL for another user or a group.
# Else another user could replace the files in it, and root would use them.
root_only_dir() {
  local d=$1 owner mode
  if [ -L "$d" ] || [ ! -d "$d" ]; then
    echo "$d is not a directory, or is a symbolic link." >&2
    return 1
  fi
  read -r owner mode <<< "$(stat -f '%u %Lp' "$d" 2>/dev/null)"
  [ "${owner:-}" = 0 ] || { echo "$d is not owned by root." >&2; return 1; }
  case "${mode:-}" in ''|*[!0-7]*) echo "Could not read the mode of $d." >&2; return 1 ;; esac
  if (( 8#$mode & 8#022 )); then
    echo "$d is writable by a group or by other users." >&2
    return 1
  fi
  no_acl "$d"
}

# Check each existing directory from / to $1 with root_only_dir. Stop at the
# first directory that does not exist.
root_only_path() {
  local d="" part rest=${1#/}
  root_only_dir / || return 1
  while [ -n "$rest" ]; do
    part=${rest%%/*}
    if [ "$part" = "$rest" ]; then rest=""; else rest=${rest#*/}; fi
    d+="/$part"
    if [ ! -e "$d" ] && [ ! -L "$d" ]; then return 0; fi
    root_only_dir "$d" || return 1
  done
}

# Create the directory $1 for root, with the mode $2. Check each directory
# from / before the next step, and create a missing one only in a checked
# parent, so that no other user can put a link on the path.
root_dir() {
  local d="" part rest=${1#/}
  root_only_dir / || return 1
  while [ -n "$rest" ]; do
    part=${rest%%/*}
    if [ "$part" = "$rest" ]; then rest=""; else rest=${rest#*/}; fi
    d+="/$part"
    if [ ! -e "$d" ] && [ ! -L "$d" ]; then
      mkdir -m 755 "$d" && chown root:wheel "$d" || return 1
    fi
    root_only_dir "$d" || return 1
  done
  chmod "$2" "$1"
}

# Return 0 if the file $1 is safe for root: a regular file that root owns
# and that no group and no other user can change, also not with an ACL.
root_only_file() {
  local owner mode
  [ -f "$1" ] && [ ! -L "$1" ] || { echo "$1 is not a regular file." >&2; return 1; }
  read -r owner mode <<< "$(stat -f '%u %Lp' "$1" 2>/dev/null)"
  [ "${owner:-}" = 0 ] || { echo "$1 is not owned by root." >&2; return 1; }
  case "${mode:-}" in ''|*[!0-7]*) return 1 ;; esac
  if (( 8#$mode & 8#022 )); then echo "$1 is writable by a group or by other users." >&2; return 1; fi
  no_acl "$1"
}

# Ask the question $1 on the terminal. Return 0 for yes.
confirm() {
  local answer
  { : < /dev/tty; } 2>/dev/null || die "Run this in a terminal: it asks on the terminal."
  read -rp "$1 [y/N] " answer < /dev/tty || return 1
  case "$answer" in y|Y|yes|Yes|YES) return 0 ;; esac
  return 1
}

# ---------------------------------------------------------------------------

# Print the inventory lines of the user $1 with the home $2, from the
# settings of load_config: one line per runner that the groups want.
inventory_lines() {
  local user=$1 home=$2 g n id name labels tab=$'\t'
  build_wanted
  for n in "${!WANTED_IDS[@]}"; do
    id=${WANTED_IDS[n]}
    g=${WANTED_GROUPS[n]}
    name="$RUNNER_PREFIX$id"
    labels=$(group_runner_labels "$g")
    [[ $name =~ $RE_NAME ]] && [[ $labels =~ $RE_LABELS ]] || return 1
    printf '%s\n' "$name$tab$home/actions-runner-$id$tab$user$tab$RUNNER_URL$tab$labels"
  done
}

# Write the inventory lines of the user $1 for the runner.conf $2, after a
# yes on the terminal. Keep the lines of the other users.
update_inventory() {
  local user=$1 conf=$2 home tmp lines old others
  home=$(user_home "$user")
  [ -n "$home" ] && [[ $home =~ ^/[A-Za-z0-9._/-]+$ ]] || die "$user has no home directory that this script can use."
  tmp=$(mktemp "$REREGISTER_STATE_DIR/runner-conf.XXXXXX") || die "Could not create a temporary file."
  # Read the file as the runner user: it is data of that user.
  if ! with_timeout 60 sudo -u "$user" -H /usr/bin/python3 -I -c "$USER_PY" file "$conf" > "$tmp" < /dev/null; then
    rm -f "$tmp"
    die "Could not read $conf as $user."
  fi
  load_config "$tmp"
  rm -f "$tmp"
  check_url "$RUNNER_URL" && RUNNER_URL=$VALID || die "$conf: bad RUNNER_URL. Run setup-runner-mac.sh first."
  check_prefix "$RUNNER_PREFIX" && RUNNER_PREFIX=$VALID || die "$conf: bad RUNNER_PREFIX."
  check_labels "$LABELS" && LABELS=$VALID || die "$conf: bad LABELS."
  check_groups || die "$conf: $GROUP_ERROR"
  lines=$(inventory_lines "$user" "$home") || die "$conf: a runner name or label is not valid for the daemon."
  old=""
  others=""
  if [ -f "$REREGISTER_INVENTORY" ]; then
    old=$(awk -F'\t' -v u="$user" '!/^#/ && NF && $3 == u' "$REREGISTER_INVENTORY")
    others=$(awk -F'\t' -v u="$user" '!/^#/ && NF && $3 != u' "$REREGISTER_INVENTORY")
  fi
  if [ "$old" = "$lines" ]; then
    echo "The inventory of $user does not change."
    return 0
  fi
  echo "The daemon registers again only these runners of $user (name, directory, URL, labels):"
  printf '%s\n' "$lines" | awk -F'\t' '{ printf "  %s  %s  %s  %s\n", $1, $2, $4, $5 }'
  if [ -n "$old" ]; then
    echo "Before:"
    printf '%s\n' "$old" | awk -F'\t' '{ printf "  %s  %s  %s  %s\n", $1, $2, $4, $5 }'
  fi
  confirm "Write this inventory?" || die "The inventory did not change."
  tmp="$REREGISTER_INVENTORY.tmp"
  {
    echo "# The runners that runner-reregister.sh registers again. install-daemon.sh writes this file."
    echo "# name<TAB>directory<TAB>user<TAB>URL<TAB>labels"
    if [ -n "$others" ]; then printf '%s\n' "$others"; fi
    printf '%s\n' "$lines"
  } > "$tmp" && chmod 600 "$tmp" || die "Could not write $tmp."
  read_inventory "$tmp" || { rm -f "$tmp"; die "The new inventory is not valid: $INV_ERROR"; }
  mv -f "$tmp" "$REREGISTER_INVENTORY" || die "Could not write $REREGISTER_INVENTORY."
  echo "Wrote the inventory: $REREGISTER_INVENTORY"
}

# Download the latest runner package as root, check it against the SHA-256
# in the release notes, and install it in REREGISTER_PKG_DIR. Skip it if the
# package of this version is there.
install_runner_pkg() {
  local arch ver sha stamp dl new
  if [ "$(sysctl -n hw.optional.arm64 2>/dev/null)" = 1 ]; then arch=osx-arm64; else arch=osx-x64; fi
  # curl -q (first): no .curlrc.
  ver=$(curl -q -fsSI --max-time 20 https://github.com/actions/runner/releases/latest \
    | awk -F'/tag/v' 'tolower($0) ~ /^location:/ {print $2}' | tr -d '\r\n')
  [[ $ver =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "Could not determine the runner version."
  sha=$(curl -q -fsS --max-time 20 "https://api.github.com/repos/actions/runner/releases/tags/v$ver" \
    | python3 -I -c '
import json, re, sys
a = sys.argv[1]
m = re.search(r"<!-- BEGIN SHA %s -->([0-9a-f]{64})<!-- END SHA %s -->" % (a, a),
              json.load(sys.stdin).get("body") or "")
print(m.group(1) if m else "")
' "$arch")
  [[ $sha =~ ^[0-9a-f]{64}$ ]] || die "Could not get the SHA-256 of the runner package v$ver."
  stamp="$arch $ver $sha"
  if [ -f "$REREGISTER_PKG_DIR/.runner-box-version" ] \
    && [ "$(cat "$REREGISTER_PKG_DIR/.runner-box-version")" = "$stamp" ]; then
    echo "The runner package v$ver is installed."
    return 0
  fi
  dl="$REREGISTER_STATE_DIR/download"
  new="$REREGISTER_PKG_DIR.new"
  rm -rf "$dl" "$new"
  mkdir -m 700 "$dl" && mkdir -m 755 "$new" || die "Could not create $dl or $new."
  curl -q -fsSL --max-time 900 -o "$dl/runner.tar.gz" \
    "https://github.com/actions/runner/releases/download/v$ver/actions-runner-$arch-$ver.tar.gz" \
    || die "Could not download the runner package v$ver."
  [ "$(shasum -a 256 "$dl/runner.tar.gz" | awk '{print $1}')" = "$sha" ] \
    || { rm -rf "$dl" "$new"; die "The SHA-256 of the runner package is wrong."; }
  tar xzf "$dl/runner.tar.gz" --no-same-owner -C "$new" || die "Could not extract the runner package."
  chown -R root:wheel "$new" && chmod -R go-w "$new" || die "Could not set the owner of $new."
  printf '%s\n' "$stamp" > "$new/.runner-box-version"
  rm -rf "$REREGISTER_PKG_DIR" "$dl"
  mv "$new" "$REREGISTER_PKG_DIR" || die "Could not install the runner package."
  echo "Installed the runner package v$ver for the daemon in $REREGISTER_PKG_DIR."
}

# Check the stored PAT, or ask for one on the terminal (as root).
install_token() {
  local url=$1 new=$2
  if [ "$new" = 1 ] || [ ! -s "$REREGISTER_TOKEN_FILE" ]; then
    "$REREGISTER_BIN" --store-token "$url" || die "The token is not stored."
  elif ! "$REREGISTER_BIN" --check-token "$url"; then
    echo "The stored re-registration token failed. It may have expired. Give a new one." >&2
    "$REREGISTER_BIN" --store-token "$url" || die "The token is not stored."
  fi
}

install_plist() {
  cat > "$REREGISTER_PLIST.tmp" <<PLIST || die "Could not write $REREGISTER_PLIST."
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$REREGISTER_LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>$REREGISTER_BIN</string>
  </array>
  <key>StartInterval</key><integer>600</integer>
  <key>RunAtLoad</key><true/>
  <key>StandardOutPath</key><string>$REREGISTER_LOG_DIR/reregister.out</string>
  <key>StandardErrorPath</key><string>$REREGISTER_LOG_DIR/reregister.err</string>
</dict>
</plist>
PLIST
  chown root:wheel "$REREGISTER_PLIST.tmp" && chmod 644 "$REREGISTER_PLIST.tmp" \
    && mv -f "$REREGISTER_PLIST.tmp" "$REREGISTER_PLIST" || die "Could not write $REREGISTER_PLIST."
  launchctl bootout "system/$REREGISTER_LABEL" 2>/dev/null
  launchctl bootstrap system "$REREGISTER_PLIST" || die "launchctl bootstrap failed for $REREGISTER_PLIST."
  echo "The re-registration daemon runs. Log: $REREGISTER_LOG_DIR/reregister.log"
}

install_daemon() {
  local user=$1 conf=$2 new_token=$3 d
  [[ $user =~ $RE_USER ]] && [ "$user" != root ] && id -u "$user" >/dev/null 2>&1 \
    || die "Bad runner user: $user"
  for d in "$REREGISTER_DIR:700" "$REREGISTER_STATE_DIR:700" "$REREGISTER_BIN_DIR:755" "$REREGISTER_LOG_DIR:755"; do
    root_dir "${d%:*}" "${d##*:}" || die "Refusing to install the re-registration daemon there."
  done
  root_only_path /Library/LaunchDaemons || die "Refusing to install the re-registration daemon there."
  update_inventory "$user" "$conf"
  install_runner_pkg
  install -o root -g wheel -m 755 "$HERE/runner-reregister.sh" "$REREGISTER_BIN" \
    || die "Could not install $REREGISTER_BIN."
  install_token "$RUNNER_URL" "$new_token"
  install_plist
}

# Remove the daemon, its inventory, its state, its runner package and its token.
remove_daemon() {
  local d left="" paths
  for d in "$REREGISTER_DIR" "$REREGISTER_STATE_DIR" "$REREGISTER_BIN_DIR" /Library/LaunchDaemons; do
    root_only_path "$d" || die "Refusing to remove the re-registration daemon there."
  done
  if launchctl print "system/$REREGISTER_LABEL" >/dev/null 2>&1; then
    launchctl bootout "system/$REREGISTER_LABEL"
    if launchctl print "system/$REREGISTER_LABEL" >/dev/null 2>&1; then
      die "launchctl bootout failed for $REREGISTER_LABEL; run this script again."
    fi
  fi
  # An interrupted run can leave the .tmp files and the .new directory.
  paths=("$REREGISTER_PLIST" "$REREGISTER_PLIST.tmp" "$REREGISTER_BIN" "$REREGISTER_TOKEN_FILE" "$REREGISTER_TOKEN_FILE.tmp"
    "$REREGISTER_INVENTORY" "$REREGISTER_INVENTORY.tmp" "$REREGISTER_PKG_DIR" "$REREGISTER_PKG_DIR.new" "$REREGISTER_STATE_DIR")
  rm -rf "${paths[@]}"
  for d in "${paths[@]}"; do
    if [ -e "$d" ] || [ -L "$d" ]; then left+=" $d"; fi
  done
  [ -z "$left" ] || die "Could not remove:$left. Run this script again, and revoke the token on GitHub."
  rmdir "$REREGISTER_DIR" "$REREGISTER_BIN_DIR" 2>/dev/null
  echo "Removed the daemon and its token. Revoke the token on GitHub too."
}

usage() {
  echo "Usage: $0 [--new-token] USER RUNNER_CONF" >&2
  echo "       $0 --remove" >&2
  exit 2
}

# Not "main": runner-reregister.sh, which this function sources, has a main.
install_main() {
  local new_token=0 f
  PATH=/usr/bin:/bin:/usr/sbin:/sbin
  # sudo can keep the HOME of the user that runs it.
  export HOME=/var/root
  umask 022
  [ "$(id -u)" = 0 ] || die "Run this as root (sudo -H $0 ...)."
  HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P) || die "Could not find the folder of this script."
  # Root runs the files of this folder: no other user may change them.
  root_only_path "$HERE" || die "Run this script from a clone that only root can change (for example /usr/local/src/macos-runner-box)."
  for f in install-daemon.sh runner-lib.sh runner-reregister.sh; do
    root_only_file "$HERE/$f" || die "Run this script from a clone that only root can change."
  done
  # shellcheck source=runner-lib.sh
  . "$HERE/runner-lib.sh"
  # shellcheck source=runner-reregister.sh
  . "$HERE/runner-reregister.sh"
  case "${1:-}" in
    --remove) [ "$#" = 1 ] || usage; remove_daemon; exit ;;
    --new-token) new_token=1; shift ;;
    -*|'') usage ;;
  esac
  [ "$#" = 2 ] || usage
  install_daemon "$1" "$2" "$new_token"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  install_main "$@"
fi
