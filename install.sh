#!/bin/sh
# Builds everything, installs it for this user and starts the agent. Finder is restarted to load the new module.
set -eu
cd "$(dirname "$0")"
./build.sh & A=$!; ./build-module.sh & M=$!; wait $A; wait $M
if [ -e /Library/LaunchDaemons/local.finderkeys.loader.plist ]; then
  echo "Built. The root service is installed, so finish with: sudo \"$PWD/install-root.sh\""; exit 0
fi
L="$HOME/Library/LaunchAgents/local.finderkeys.plist"; D="gui/$(id -u)"
launchctl bootout "$D/local.finderkeys" 2>/dev/null || true
mkdir -p "$HOME/Library/ScriptingAdditions" "$HOME/Applications"
rm -rf "$HOME/Library/ScriptingAdditions/FinderKeys.osax" "$HOME/Applications/FinderKeys.app"
ditto build/FinderKeys.osax "$HOME/Library/ScriptingAdditions/FinderKeys.osax"
ditto build/FinderKeys.app "$HOME/Applications/FinderKeys.app"
[ -f "$L" ] || sed "s|HOME/|$HOME/|" local.finderkeys.plist > "$L"
killall Finder; sleep 1.5                 # launchd starts Finder again by itself
for i in 1 2 3 4 5 6 7 8; do launchctl bootstrap "$D" "$L" 2>/dev/null && break; sleep 0.5; done
launchctl print "$D/local.finderkeys" >/dev/null && echo "agent running"
