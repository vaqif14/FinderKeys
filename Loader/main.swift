// FinderKeys loader: runs as root, started by launchd when the agent calls it, and ends when idle.
// macOS lets root send Finder the load event without asking for a password.
import Foundation
import os

let log = Logger(subsystem: "local.finderkeys", category: "loader")
guard CommandLine.arguments.count == 2, let installedFor = uid_t(CommandLine.arguments[1]) else { exit(64) }

final class Service: NSObject, LoaderService, NSXPCListenerDelegate {
    private let work = DispatchQueue(label: "local.finderkeys.loader")
    private var idle: DispatchWorkItem?
    private let allowed: uid_t

    init(allowed: uid_t) { self.allowed = allowed }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection c: NSXPCConnection) -> Bool {
        c.exportedInterface = NSXPCInterface(with: LoaderService.self)
        c.exportedObject = self
        c.resume()
        return true
    }

    func load(reply: @escaping (String?) -> Void) {
        let caller = NSXPCConnection.current()?.effectiveUserIdentifier ?? uid_t.max
        work.async { [self] in
            idle?.cancel()
            let failure = attempt(caller)
            if let failure { log.error("refused or failed: \(failure, privacy: .public)") } else { log.notice("load event sent") }
            reply(failure)
            endWhenIdle()
        }
    }

    func endWhenIdle() {
        let end = DispatchWorkItem { exit(0) }
        idle = end
        work.asyncAfter(deadline: .now() + 30, execute: end)
    }

    private func attempt(_ caller: uid_t) -> String? {
        var screen = stat()
        guard stat("/dev/console", &screen) == 0, let user = getpwuid(allowed) else { return "cannot tell who is at the screen" }
        let additions = String(cString: user.pointee.pw_dir) + "/Library/ScriptingAdditions"
        if let refusal = loadRefusal(caller: caller, allowed: allowed, console: screen.st_uid, module: systemModule, userAdditions: additions) { return refusal }
        return run("/bin/launchctl", ["asuser", String(allowed), "/usr/bin/osascript", "-e", loadScript], environment: ["PATH": "/usr/bin:/bin"])
    }
}

let service = Service(allowed: installedFor)
let listener = NSXPCListener(machServiceName: serviceName)
listener.delegate = service
listener.resume()
service.endWhenIdle()
dispatchMain()
