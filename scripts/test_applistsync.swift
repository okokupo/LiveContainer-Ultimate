// Host-only tests for LiveContainer/LiveContainerSwiftUI/Utilities/AppListSyncPlan.swift.
// Build & run from the repository root (copied to main.swift so the top-level code is the executable's entry):
//   mkdir -p build/tests && cp scripts/test_applistsync.swift build/tests/main.swift &&
//   swiftc -o build/tests/applistsync-tests LiveContainer/LiveContainerSwiftUI/Utilities/AppListSyncPlan.swift build/tests/main.swift && build/tests/applistsync-tests
import Foundation

var failures = 0
func check(_ name: String, _ condition: Bool) {
    if condition { print("ok   " + name) } else { failures += 1; print("FAIL " + name) }
}

/// Returns the synced key lists, or nil when nothing should change.
func run(_ visible: [String], _ hidden: [String], _ onDisk: Set<String>, _ hiddenFlag: [String: Bool]) -> (visible: [String], hidden: [String])? {
    let isHiddenNow: (String) -> Bool = { hiddenFlag[$0] ?? false }
    let plan = AppListSyncPlan.make(visible: visible, hidden: hidden, onDisk: onDisk, isHiddenNow: isHiddenNow)
    return AppListSyncPlan.apply(plan: plan, visible: visible, hidden: hidden, isHiddenNow: isHiddenNow)
}

// A tweak module uninstalled an app: its bundle folder is deleted -> gone from the visible list, the rest keep their order.
var r = run(["A", "B", "C"], [], ["A", "C"], [:])
check("uninstalled app is removed, order kept", r?.visible == ["A", "C"] && r?.hidden == [])

// A hidden app was uninstalled -> gone from the hidden list only.
r = run(["A"], ["H", "K"], ["A", "H"], ["H": true, "K": true])
check("uninstalled hidden app is removed", r?.visible == ["A"] && r?.hidden == ["H"])

// A tweak module hid a visible app (the live LCAppInfo flag is already flipped) -> it moves to the hidden list.
r = run(["A", "B"], ["H"], ["A", "B", "H"], ["B": true, "H": true])
check("newly hidden app moves to the hidden list", r?.visible == ["A"] && r?.hidden == ["H", "B"])

// A tweak module unhid a hidden app -> it moves back to the visible list.
r = run(["A"], ["H", "B"], ["A", "B", "H"], ["H": true])
check("unhidden app moves back to the visible list", r?.visible == ["A", "B"] && r?.hidden == ["H"])

// Nothing changed -> nil, so @Published is not touched.
r = run(["A", "B"], ["H"], ["A", "B", "H"], ["H": true])
check("no change returns nil", r == nil)

// One burst: an uninstall and a hide -> both applied.
r = run(["A", "B", "C"], [], ["B", "C"], ["C": true])
check("uninstall and hide in one pass", r?.visible == ["B"] && r?.hidden == ["C"])

// Every app uninstalled -> empty lists, not nil.
r = run(["A"], [], [], [:])
check("all apps removed gives empty lists", r?.visible == [] && r?.hidden == [])

// A new folder appeared on disk -> not added here (LC's own install flow adds apps).
r = run(["A"], [], ["A", "NEW"], [:])
check("unknown on-disk app is not added", r == nil)

// A folder that is missing for the first time is reported as present by the caller -> nothing happens yet.
r = run(["A", "B"], [], ["A", "B"], [:])
check("first-time missing app passed as present is kept", r == nil)

if failures > 0 {
    print("\(failures) app list sync test(s) FAILED")
    exit(1)
}
print("all app list sync tests passed")
