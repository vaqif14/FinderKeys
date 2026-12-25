#!/bin/sh
# Run with sudo after ./install.sh or ./build.sh. Installs the root service that loads the module without a password
# prompt, restarts Finder and checks that it works. If it does not, everything is put back.
set -eu
cd "$(dirname "$0")"
PATH=/usr/bin:/bin:/usr/sbin:/sbin; umask 022
[ "$(id -u)" = 0 ] && [ -n "${SUDO_UID:-}" ] && [ "$SUDO_UID" != 0 ] || { echo "Run this with sudo from your own account."; exit 1; }
U=$SUDO_UID; NAME=$(id -un "$U"); H=$(dscl . -read "/Users/$NAME" NFSHomeDirectory | sed 's/^NFSHomeDirectory: //')
MINE="$H/Library/ScriptingAdditions"; SYS=/Library/ScriptingAdditions/FinderKeys.osax
TOOL=/Library/PrivilegedHelperTools/local.finderkeys.loader; PLIST=/Library/LaunchDaemons/local.finderkeys.loader.plist
AGENT="$H/Library/LaunchAgents/local.finderkeys.plist"
[ "$(stat -f %u /dev/console)" = "$U" ] || { echo "$NAME is not the user at the screen."; exit 1; }
for f in build/FinderKeys.osax build/FinderKeys.app build/local.finderkeys.loader "$AGENT"; do [ -e "$f" ] || { echo "Missing: $f. Run ./install.sh first."; exit 1; }; done
others=$(ls -A "$MINE" 2>/dev/null | grep -vxE 'FinderKeys\.osax|\.DS_Store|\.localized' || true)
[ -z "$others" ] || { echo "Nothing changed. $MINE also holds: $others"; echo "The root service refuses to load while other additions are there."; exit 1; }

# Everything root installs is first copied to a folder only root can open, and checked there. Links are refused, because
# root would follow them. This does not prove who built the files: they come from this folder, like this script.
STAGE=$(mktemp -d /private/var/root/finderkeys.XXXXXX)
trap 'rm -rf "$STAGE"' EXIT
ditto --noextattr --noacl build/FinderKeys.osax "$STAGE/FinderKeys.osax"
[ ! -L build/local.finderkeys.loader ] || { echo "Nothing changed. The loader is a link."; exit 1; }
cp -P build/local.finderkeys.loader "$STAGE/loader"
cat > "$STAGE/daemon.plist" <<PLIST_END
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>local.finderkeys.loader</string>
<key>ProgramArguments</key><array><string>$TOOL</string><string>$U</string></array>
<key>MachServices</key><dict><key>local.finderkeys.loader</key><true/></dict>
</dict></plist>
PLIST_END
[ -z "$(find "$STAGE" ! -type f ! -type d)" ] || { echo "Nothing changed. The build holds a link or special file."; exit 1; }
chown -R root:wheel "$STAGE"; chmod -R u=rwX,go=rX "$STAGE/FinderKeys.osax"
codesign --verify --strict "$STAGE/FinderKeys.osax"; codesign --verify --strict "$STAGE/loader"; plutil -lint -s "$STAGE/daemon.plist"

restart() {                               # the agent must be off while Finder restarts, so that it loads only once
  killall -u "$NAME" Finder || true
  i=0; while [ $i -lt 20 ]; do launchctl bootstrap "gui/$U" "$AGENT" 2>/dev/null && return 0; i=$((i+1)); sleep 0.5; done
  echo "The agent did not start."; return 1
}
remove_root_parts() {
  launchctl bootout system/local.finderkeys.loader 2>/dev/null || true
  rm -f "$PLIST" "$TOOL"; rm -rf "$SYS"
}
undo() {
  trap 'rm -rf "$STAGE"' EXIT
  echo "Did not work. Putting the earlier setup back; macOS will ask for the password again."
  launchctl bootout "gui/$U/local.finderkeys" 2>/dev/null || true
  remove_root_parts
  sudo -u "$NAME" mkdir -p "$MINE"; sudo -u "$NAME" ditto build/FinderKeys.osax "$MINE/FinderKeys.osax"
  restart || true
  exit 1
}
trap undo EXIT

launchctl bootout "gui/$U/local.finderkeys" 2>/dev/null || true
remove_root_parts
mkdir -p /Library/ScriptingAdditions /Library/PrivilegedHelperTools
ditto "$STAGE/FinderKeys.osax" "$SYS"
install -o root -g wheel -m 755 "$STAGE/loader" "$TOOL"
install -o root -g wheel -m 644 "$STAGE/daemon.plist" "$PLIST"
A="$H/Library/Application Support/FinderKeys"
sudo -u "$NAME" rm -rf "$MINE/FinderKeys.osax" "$A/FinderKeys.app" "$H/Applications/FinderKeys.app"     # the last one: up to version 2.0
sudo -u "$NAME" mkdir -p "$A"; sudo -u "$NAME" ditto build/FinderKeys.app "$A/FinderKeys.app"
sed "s|HOME/|$H/|" local.finderkeys.plist | sudo -u "$NAME" tee "$AGENT" >/dev/null
launchctl bootstrap system "$PLIST"
START=$(date '+%Y-%m-%d %H:%M:%S')
restart

echo "Checking for up to 40 seconds. Do not approve a password window if one appears."
found() { log show --start "$START" --style compact --info --predicate "$1" | grep -q "$2"; }
i=0; loaded=
while [ $i -lt 20 ]; do
  P=$(pgrep -x -U "$U" Finder || true)
  if [ -n "$P" ] && found 'subsystem == "local.finderkeys" AND eventMessage BEGINSWITH "module ready"' "Finder\[$P:"; then loaded=1; break; fi
  i=$((i+1)); sleep 1
done
log show --start "$START" --style compact --predicate 'subsystem == "local.finderkeys"' | sed 1d | cut -c1-240
[ -n "$loaded" ] || { echo "FAIL: the module did not load."; exit 1; }
if found 'process == "authd" AND eventMessage CONTAINS "OpenScripting.additions.send"' 'authenticated as user'; then echo "FAIL: macOS still asked for the password."; exit 1; fi
trap 'rm -rf "$STAGE"' EXIT
echo "PASS: the module loaded and macOS did not ask for a password."
