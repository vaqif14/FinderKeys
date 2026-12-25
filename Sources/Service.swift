import Foundation

/// The root service. It takes no parameters, so a caller can only ask for the one fixed thing it does.
@objc protocol LoaderService { func load(reply: @escaping (String?) -> Void) }

let serviceName = "local.finderkeys.loader"
let servicePlist = "/Library/LaunchDaemons/local.finderkeys.loader.plist"
let systemModule = "/Library/ScriptingAdditions/FinderKeys.osax"

/// Finder is named by its path on the read-only system volume, so no other app called Finder can receive the events.
/// The first event makes Finder read its list of scripting additions.
let loadScript = """
with timeout of 60 seconds
    tell application "/System/Library/CoreServices/Finder.app"
        try
            «event ascrgdut»
        end try
        «event FKeyload»
    end tell
end timeout
"""

/// Why root must not load the module now, or nil when it may.
/// Everything in the module and its folder has to belong to `owner` and be writable by nobody else. The user's own
/// additions folder has to be empty, because an addition there could answer the load event in place of the module.
func loadRefusal(caller: uid_t, allowed: uid_t, console: uid_t, module: String, userAdditions: String, owner: uid_t = 0) -> String? {
    if caller != allowed { return "caller \(caller) is not the user this was installed for" }
    if caller != console { return "caller \(caller) is not the user at the screen" }
    let fm = FileManager.default
    guard let inside = fm.enumerator(atPath: module)?.allObjects as? [String], !inside.isEmpty else { return "no module at \(module)" }
    let paths = [(module as NSString).deletingLastPathComponent, module] + inside.map { module + "/" + $0 }
    for path in paths {
        var s = stat()
        guard lstat(path, &s) == 0 else { return "cannot read \(path)" }
        let kind = s.st_mode & S_IFMT
        guard kind == S_IFDIR || kind == S_IFREG else { return "\(path) is not a plain file or folder" }
        guard s.st_uid == owner, s.st_mode & (S_IWGRP | S_IWOTH) == 0 else { return "\(path) can be changed by others" }
    }
    do {
        let others = try fm.contentsOfDirectory(atPath: userAdditions).filter { $0 != ".DS_Store" && $0 != ".localized" }
        if !others.isEmpty { return "\(userAdditions) is not empty" }
    } catch CocoaError.fileReadNoSuchFile {
    } catch { return "cannot read \(userAdditions)" }
    return nil
}

/// Runs a program and returns its error text, or nil on success.
func run(_ program: String, _ arguments: [String], environment: [String: String]? = nil) -> String? {
    let p = Process(), errors = Pipe()
    p.executableURL = URL(fileURLWithPath: program)
    p.arguments = arguments
    if let environment { p.environment = environment }
    p.standardInput = FileHandle.nullDevice
    p.standardOutput = FileHandle.nullDevice
    p.standardError = errors
    do { try p.run() } catch { return error.localizedDescription }
    let text = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    p.waitUntilExit()
    if p.terminationStatus == 0 { return nil }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? "exit status \(p.terminationStatus)" : trimmed
}
