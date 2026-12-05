//
//  AppListSyncPlan.swift
//  LiveContainer
//
//  Pure planning logic that keeps the in-memory app lists aligned with the app folders on disk.
//  Foundation-only on purpose: scripts/test_applistsync.swift compiles this file with swiftc and exercises it
//  outside the app.
//

import Foundation

struct AppListSyncPlan {
    /// Bundle keys that no longer exist on disk, in list order.
    var removed: [String] = []
    /// Bundle keys whose hidden flag no longer matches the list they currently sit in, in list order.
    var moved: [String] = []
    var unchanged: Bool { removed.isEmpty && moved.isEmpty }

    /// - Parameters:
    ///   - visible: keys of the apps currently shown, in order.
    ///   - hidden: keys of the apps currently hidden, in order.
    ///   - onDisk: keys whose bundle folder still exists.
    ///   - isHiddenNow: the app's current hidden flag (the live LCAppInfo value).
    static func make(visible: [String], hidden: [String], onDisk: Set<String>, isHiddenNow: (String) -> Bool) -> AppListSyncPlan {
        var plan = AppListSyncPlan()
        plan.removed = (visible + hidden).filter { !onDisk.contains($0) }
        plan.moved = visible.filter { onDisk.contains($0) && isHiddenNow($0) } + hidden.filter { onDisk.contains($0) && !isHiddenNow($0) }
        return plan
    }

    /// Applies `plan` to the key lists. Returns nil when nothing changes, so callers skip needless @Published churn.
    /// Existing order is preserved; moved apps are appended to their new list, like LC's own changeAppVisibility does.
    static func apply(plan: AppListSyncPlan, visible: [String], hidden: [String], isHiddenNow: (String) -> Bool) -> (visible: [String], hidden: [String])? {
        guard !plan.unchanged else { return nil }
        let gone = Set(plan.removed)
        let moving = Set(plan.moved)
        var newVisible = visible.filter { !gone.contains($0) && !moving.contains($0) }
        var newHidden = hidden.filter { !gone.contains($0) && !moving.contains($0) }
        let kept = Set(newVisible).union(newHidden)
        for key in plan.moved where !kept.contains(key) {
            if isHiddenNow(key) {
                newHidden.append(key)
            } else {
                newVisible.append(key)
            }
        }
        return (newVisible, newHidden)
    }
}
