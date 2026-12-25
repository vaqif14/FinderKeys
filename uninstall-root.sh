#!/bin/sh
# Run with sudo. Removes only the root service and its module. Then run ./install.sh to go back to loading with the
# password prompt, or ./uninstall.sh to remove the rest.
set -u
PATH=/usr/bin:/bin:/usr/sbin:/sbin
[ "$(id -u)" = 0 ] || { echo "Run this with sudo."; exit 1; }
launchctl bootout system/local.finderkeys.loader 2>/dev/null
rm -f /Library/LaunchDaemons/local.finderkeys.loader.plist /Library/PrivilegedHelperTools/local.finderkeys.loader
rm -rf /Library/ScriptingAdditions/FinderKeys.osax
echo "Root service removed. Finder keeps the loaded module until it restarts."
