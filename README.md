# FinderKeys

Chrome-style tabs, cut and paste for files, dual windows and more, inside the macOS Finder itself. Inspired by TotalFinder, written from scratch, and not connected with it or with Apple.

![A Finder window with tabs in its title bar](docs/window.png)

> [!WARNING]
> FinderKeys loads code into Finder. macOS only allows that with **System Integrity Protection switched off**, which removes a protection for the whole Mac, not only for Finder. Any program running as you can then do much more harm. Install it only if you understand and accept that. It uses private Finder classes, so a macOS update can break it or make Finder crash.

Tested on one Mac only: Apple silicon, macOS 27.2.

## Features
- Tabs in the window's title bar: drag to reorder, detach or move to another window. ⇧⌘T reopens closed tabs, and open tabs come back after Finder restarts.
- Compact toolbar without labels or glass, and Back and Forward above the sidebar.
- ⌘X and ⌘V move files.
- Dual mode: ⌘U puts two windows side by side, and they move and resize together.
- Visor: a Finder window that drops from the top of the screen with a shortcut.
- Off by default: Cut in the context menu, Copy Path, automatic column width, coloured sidebar icons, rows in the colour of their tag, copy progress on the Dock icon.

Each feature has a switch in Finder > Settings > FinderKeys.

## Requirements
- Without the root service macOS asks for Touch ID or an administrator password each time the module is loaded, so also at login and after Finder restarts. Until that is approved, Finder runs without these features.
- System Integrity Protection must be off and the boot argument `-arm64e_preview_abi` set. With either missing, macOS refuses the module and Finder runs without these features.
- The module uses private Finder classes. If a macOS update removes one, that feature shows as not available in the settings tab. A class that stays but behaves differently can still crash Finder; run `./uninstall.sh` in that case.
- Xcode Command Line Tools, to build it.

## Install
1. Switch System Integrity Protection off in Recovery (`csrutil disable`), set the boot argument with `sudo nvram boot-args=-arm64e_preview_abi` (this replaces boot arguments you already have) and restart.
2. Run `./install.sh`. macOS asks for your password when the module is loaded.
3. Optional: run `sudo ./install-root.sh`, so that macOS does not ask each time. The module is then loaded into Finder without your approval, by a small root service.

To go back, remove FinderKeys, delete the boot argument with `sudo nvram -d boot-args` and run `csrutil enable` in Recovery.

## Commands
- `./install.sh` runs the tests, builds, installs and restarts Finder.
- `sudo ./install-root.sh` installs the root service, restarts Finder and checks that no password was asked. If that fails it puts the earlier setup back. Run it again after every `./install.sh`.
- `sudo ./uninstall-root.sh` removes the root service. Run it before `./uninstall.sh`.
- `./uninstall.sh` removes everything and restarts Finder.
- `log show --last 10m --predicate 'subsystem == "local.finderkeys"'` shows what happened.

## Security
- The root service checks who calls it, that only root can change the module, and that `~/Library/ScriptingAdditions` is empty. A program running as you can still put its own addition in that folder between the check and the load, and so get into Finder without a password prompt. If that matters to you, do not install the root service.
- `install-root.sh` installs what was built in this folder. It cannot tell whether another program running as you changed the build, so run it right after building.

## How it works
- `Module/FinderKeys.m`: the features and the settings tab. Installed as `~/Library/ScriptingAdditions/FinderKeys.osax`.
- `Sources/`: the agent that loads the module at login and whenever Finder starts. Installed as `~/Library/Application Support/FinderKeys/FinderKeys.app`, started by `~/Library/LaunchAgents/local.finderkeys.plist`. It stops loading after Finder ends three times within 20 seconds of a load.
- `Loader/`: optional root service, installed by `install-root.sh`. The agent calls it over XPC, launchd starts it on demand and it ends after 30 idle seconds. It takes no parameters and only sends Finder the load event. It refuses other users, a module that anyone but root can change, and any addition in `~/Library/ScriptingAdditions`. With it the module lives in `/Library/ScriptingAdditions`, owned by root.
- Tabs: each tab is one of Finder's own window tabs. The window gets AppKit's "expanded" toolbar style, which puts the window buttons in a row above the toolbar, and the tab strip is a view in that row. So it is part of the window when that is minimised, zoomed or moved. Apple's tab bar is hidden, except in full screen, where it is used instead of the strip. Opening, closing and moving tabs slides them for 0.18 s (not with Reduce Motion).
- A new tab shows at once and slides in by Core Animation, because Finder is blocked for about half a second while it builds the window.
- Compact toolbar: no labels, 68 pt for tabs and toolbar together. On by default; switching it off brings the labels back.
- Back and Forward sit above the sidebar, larger than Finder's own. Hold one for the list of earlier folders.
- No glass behind the toolbar buttons (`NSToolbarItem glassBehavior`).
- Tab session: ⇧⌘T reopens closed tabs. Open tabs are saved in the `session` preference, and two seconds after loading the module adds the ones Finder did not reopen itself. Views without a folder (Recents, AirDrop, searches) are not saved.
- Settings are stored in the `local.finderkeys` preferences.

## License
MIT, see [LICENSE](LICENSE).
