#!/bin/sh
# Removes FinderKeys and restarts Finder without it
set -u
if [ -e /Library/LaunchDaemons/local.finderkeys.loader.plist ]; then
  echo "Remove the root service first: sudo \"$(cd "$(dirname "$0")" && pwd)/uninstall-root.sh\""; exit 1
fi
launchctl bootout "gui/$(id -u)/local.finderkeys" 2>/dev/null
rm -rf "$HOME/Library/ScriptingAdditions/FinderKeys.osax" "$HOME/Library/Application Support/FinderKeys" "$HOME/Applications/FinderKeys.app"
rm -f "$HOME/Library/LaunchAgents/local.finderkeys.plist"
defaults delete local.finderkeys 2>/dev/null
defaults delete com.apple.finder _FXEnableColumnAutoSizing 2>/dev/null
killall Finder
echo "FinderKeys removed"
