import Foundation

var failures = 0
func check(_ ok: Bool, _ name: String) { print(ok ? "PASS" : "FAIL", name); if !ok { failures += 1 } }
let t = Date(timeIntervalSince1970: 0)

var g = CrashGuard()
g.finderEnded(at: t)
check(g.strikes == 0, "Finder ending before a load is not a strike")
for i in 1...2 { g.loaded(at: t); g.finderEnded(at: t + 5); check(g.strikes == i && g.allowsLoading, "quick end \(i) still allows loading") }
g.loaded(at: t); g.finderEnded(at: t + 100)
check(g.strikes == 0, "a long run clears the strikes")
for _ in 1...3 { g.loaded(at: t); g.finderEnded(at: t + 5) }
check(!g.allowsLoading, "three quick ends stop loading")

// What root checks before it loads the module
let fm = FileManager.default, me = getuid()
let root = NSTemporaryDirectory() + "finderkeys-tests-\(getpid())"
let module = root + "/system/FinderKeys.osax", mine = root + "/user"
try fm.createDirectory(atPath: module + "/Contents", withIntermediateDirectories: true)
try fm.createDirectory(atPath: mine, withIntermediateDirectories: true)
let code = module + "/Contents/code"
fm.createFile(atPath: code, contents: Data([1]))
func mode(_ path: String, _ m: Int) { try! fm.setAttributes([.posixPermissions: m], ofItemAtPath: path) }
for p in [root + "/system", module, module + "/Contents"] { mode(p, 0o755) }
mode(code, 0o644)
func refusal(caller: uid_t = me, console: uid_t = me, module m: String = module, user: String = mine, owner: uid_t = me) -> String? {
    loadRefusal(caller: caller, allowed: me, console: console, module: m, userAdditions: user, owner: owner)
}
check(refusal() == nil, "a clean setup may load")
check(refusal(user: root + "/missing") == nil, "no additions folder of the user's own is fine")
check(refusal(caller: me + 1) != nil, "another user is refused")
check(refusal(console: me + 1) != nil, "a user who is not at the screen is refused")
check(refusal(module: root + "/none") != nil, "a missing module is refused")
check(refusal(owner: 0) != nil, "a module the user owns is refused")
mode(code, 0o664); check(refusal() != nil, "a module file others can write is refused"); mode(code, 0o644)
mode(root + "/system", 0o777); check(refusal() != nil, "a module folder others can write is refused"); mode(root + "/system", 0o755)
try fm.createSymbolicLink(atPath: module + "/link", withDestinationPath: code)
check(refusal() != nil, "a link inside the module is refused"); try fm.removeItem(atPath: module + "/link")
try fm.createDirectory(atPath: mine + "/Other.osax", withIntermediateDirectories: true)
check(refusal() != nil, "an addition in the user's folder is refused")
try fm.removeItem(atPath: root)
if failures > 0 { fatalError("\(failures) failed") }
