// FinderKeys agent: loads the FinderKeys module into Finder at login and whenever Finder starts again.
import AppKit
import os

let finderID = "com.apple.finder"
let log = Logger(subsystem: "local.finderkeys", category: "agent")

/// Loads the module and returns what went wrong. With the root service installed macOS does not ask for a password.
/// Without it the events go through osascript, because Finder refuses them with -10004 when this agent sends them itself.
func loadModule() -> String? {
    guard FileManager.default.fileExists(atPath: servicePlist) else { return run("/usr/bin/osascript", ["-e", loadScript]) }
    let c = NSXPCConnection(machServiceName: serviceName, options: .privileged)
    c.remoteObjectInterface = NSXPCInterface(with: LoaderService.self)
    c.resume()
    defer { c.invalidate() }
    var failure: String? = "no answer from the root service"
    let proxy = c.synchronousRemoteObjectProxyWithErrorHandler { failure = "root service: \($0.localizedDescription)" } as? LoaderService
    proxy?.load { failure = $0 }
    return failure
}

final class Loader {
    private var guardian = CrashGuard()
    private let queue = DispatchQueue(label: "local.finderkeys.load")

    func start() {
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [self] n in
            if isFinder(n) { load(triesLeft: 10) }
        }
        center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [self] n in
            guard isFinder(n) else { return }
            guardian.finderEnded(at: Date())
            if !guardian.allowsLoading { giveUp() }
        }
        load(triesLeft: 10)
    }

    private func isFinder(_ n: Notification) -> Bool {
        (n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier == finderID
    }

    private func load(triesLeft: Int) {
        guard guardian.allowsLoading, triesLeft > 0 else { return }
        queue.asyncAfter(deadline: .now() + 1) { [self] in
            let failure = loadModule()
            DispatchQueue.main.async { [self] in
                if let failure {
                    log.error("load failed: \(failure, privacy: .public), tries left \(triesLeft - 1)")
                    load(triesLeft: triesLeft - 1)
                } else {
                    guardian.loaded(at: Date())
                    log.notice("module loaded")
                }
            }
        }
    }

    private func giveUp() {
        log.fault("Finder ended repeatedly after loading; module off until next login")
        let a = NSAlert()
        a.messageText = "FinderKeys is off"
        a.informativeText = "Finder quit three times right after FinderKeys was loaded. FinderKeys stays off until you log in again."
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let loader = Loader()
loader.start()
app.run()
