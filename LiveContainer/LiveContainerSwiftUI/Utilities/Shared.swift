//
//  Shared.swift
//  LiveContainerSwiftUI
//
//  Created by s s on 2024/8/22.
//

import SwiftUI
import UniformTypeIdentifiers
import SafariServices
import Security
import Combine
import os

struct LCPath {
    public static let docPath = {
        let fm = FileManager()
        return fm.urls(for: .documentDirectory, in: .userDomainMask).last!
    }()
    public static let bundlePath = docPath.appendingPathComponent("Applications")
    public static let dataPath = docPath.appendingPathComponent("Data/Application")
    public static let appGroupPath = docPath.appendingPathComponent("Data/AppGroup")
    public static let tweakPath = docPath.appendingPathComponent("Tweaks")
    public static let stikJITDir = docPath.appendingPathComponent("StikJIT")
    public static let pairingFilePath = stikJITDir.appendingPathComponent("pairingFile.plist")
    public static let sideStorePairingFilePath = docPath.appendingPathComponent("SideStore/Documents/ALTPairingFile.mobiledevicepairing")
    
    public static let lcGroupDocPath = {
        let fm = FileManager()
        // it seems that Apple don't want to create one for us, so we just borrow our Store's
        if let appGroupPathUrl = LCSharedUtils.appGroupPath() {
            return appGroupPathUrl.appendingPathComponent("LiveContainer")
        } else if let appGroupPathUrl =
                    FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.com.SideStore.SideStore") {
            return appGroupPathUrl.appendingPathComponent("LiveContainer")
        } else {
            return docPath
        }
    }()
    public static let lcGroupBundlePath = lcGroupDocPath.appendingPathComponent("Applications")
    public static let lcGroupDataPath = lcGroupDocPath.appendingPathComponent("Data/Application")
    public static let lcGroupAppGroupPath = lcGroupDocPath.appendingPathComponent("Data/AppGroup")
    public static let lcGroupTweakPath = lcGroupDocPath.appendingPathComponent("Tweaks")
    
    public static func ensureAppGroupPaths() throws {
        let fm = FileManager()
        if !fm.fileExists(atPath: LCPath.lcGroupBundlePath.path) {
            try fm.createDirectory(at: LCPath.lcGroupBundlePath, withIntermediateDirectories: true)
        }
        if !fm.fileExists(atPath: LCPath.lcGroupDataPath.path) {
            try fm.createDirectory(at: LCPath.lcGroupDataPath, withIntermediateDirectories: true)
        }
        if !fm.fileExists(atPath: LCPath.lcGroupTweakPath.path) {
            try fm.createDirectory(at: LCPath.lcGroupTweakPath, withIntermediateDirectories: true)
        }
    }
}

class SharedModel: ObservableObject {
    @Published var selectedTab: LCTabIdentifier = .apps
    @Published var deepLink: URL?
    
    @Published var isHiddenAppUnlocked = false
    @Published var developerMode = false
    // 0 = current liveContainer is the primary one,
    // 2 = current liveContainer is not the primary one
    @Published var multiLCStatus = 0
    @Published var isJITModalOpen = false
    
    @Published var enableMultipleWindow = false

    @Published var appDataFolderNames: [String] = []
    @Published var tweakFolderNames: [String] = []
    
    @Published var apps : [LCAppModel] = [] {
        didSet { noteAppListChanged() }
    }
    @Published var arm32EmuApps : [LCAppModel] = []
    @Published var hiddenApps : [LCAppModel] = [] {
        didSet { noteAppListChanged() }
    }
    
    @Published var pidCallback : ((NSNumber, Error?) -> Void)? = nil
    
    static let isPhone: Bool = {
        UIDevice.current.userInterfaceIdiom == .phone
    }()
    
    static let isLiquidGlassEnabled: Bool = {
        if let symbol = dlsym(UnsafeMutableRawPointer(bitPattern:-2), "_UISolariumEnabled") {
            return unsafeBitCast(symbol, to: (@convention(c) () -> Bool).self)()
        }
        return false
    }()
    
    var mainWindowOpened = false
    
    public static let keychainAccessGroupCount = 128
    
    func updateMultiLCStatus() {
        if LCUtils.appUrlScheme()?.lowercased() != "livecontainer" {
            multiLCStatus = 2
        } else {
            multiLCStatus = 0
        }
    }
    
    init() {
        updateMultiLCStatus()
    }

    // MARK: - Keep the app lists aligned with the app folders on disk
    /// Diagnostic build only: the last app-list sync (reason, duration) and the list hand-offs, shown on screen.
    @Published var appListSyncTrace = ""
    var appListNoteCount = 0

    /// Posted by `LCAppInfo.setIsHidden:` whenever the flag changed; LC's own UI and tweak modules both go through it.
    static let appHiddenFlagDidChange = Notification.Name("LCAppHiddenFlagDidChange")
    /// Posted by LCAnimeTheme right before it hands the screen back to the stock list, both with the module bundled
    /// (built-in mode) and with it injected as a tweak. Matched by name on purpose: no module, no notification.
    static let themeSettingsDidChange = Notification.Name("LCATSettingsDidChangeNotification")
    /// Posted by `LCAppInfo.save` and whenever `apps` / `hiddenApps` change. LCAnimeTheme listens for exactly this name
    /// and rescans its own list at once (install, uninstall, hide, share / unshare, JIT, containers, launch date...).
    static let appListDidChange = Notification.Name("LCAppListDidChange")
    /// Posted by LCAnimeTheme right after one of its own writes changed app data on disk (hide / unhide, JIT, tweak
    /// folder, JIT script, container binding, uninstall, custom sort order). Matched by name on purpose: no module,
    /// no notification.
    static let themeAppListDidChange = Notification.Name("LCATAppListDidChange")
    private static let appListSyncLog = Logger(subsystem: "com.kdt.livecontainer", category: "AppListSync")

    private var appListSyncObservers: [NSObjectProtocol] = []
    private var appListSyncWorkItem: DispatchWorkItem?
    /// Bundle keys found missing from disk on the previous pass; an app is removed only if it is still missing on the next pass.
    private var appListPendingRemoval = Set<String>()
    /// Set while the lists change because of something the theme module did itself, or because of a notification that
    /// follows a save which already told it; the module already knows, so it is not told again.
    private var appListChangeNotesSuppressed = false
    private var themeAppListChangeRetries = 0
    private var themeAppListChangeRetryPending = false
    /// LCAppInfo.plist mtime + size of every app last compared with disk, so a pass only parses files that changed.
    private var appInfoFileStamps: [ObjectIdentifier: (mtime: Date, size: NSNumber)] = [:]

    private static func appListKey(_ model: LCAppModel) -> String {
        // Folder names are only unique inside one app root, so prefix with the root to keep keys unique.
        return (model.appInfo.isShared ? "shared|" : "local|") + (model.appInfo.relativeBundlePath ?? "")
    }

    /// Drops apps whose bundle folder has been gone from disk for two passes in a row (uninstalled from Files or a tweak
    /// module) and moves apps whose hidden flag was flipped from outside LC into the matching list. Nothing is added
    /// here: LC's own install flow inserts new apps (see adoptAppsAddedFromDisk for the rest). Main queue only; leaves
    /// the lists alone when they already match. `reason` names the trigger that asked for the pass; it only goes to the
    /// log. `trustMissing` drops a missing folder on the first pass already, for passes asked for on purpose.
    func syncAppListsWithDisk(reason: String, trustMissing: Bool = false) {
        let started = DispatchTime.now()
        let all = apps + hiddenApps
        let visible = apps.map(Self.appListKey)
        let hidden = hiddenApps.map(Self.appListKey)
        var onDisk = Set<String>()
        for model in all {
            // A bundle path that cannot be read is never treated as "uninstalled".
            if let path: String = model.appInfo.bundlePath(), FileManager.default.fileExists(atPath: path) {
                onDisk.insert(Self.appListKey(model))
            }
        }
        let missing = Set(visible + hidden).subtracting(onDisk)
        // A pass asked for on purpose (the theme module has just deleted a bundle folder itself; the user is about to
        // install an IPA) takes a missing folder for real. The passive hooks still want to see it missing twice, so a
        // gap inside an install or a move is no uninstall.
        let confirmedMissing = trustMissing ? missing : missing.intersection(appListPendingRemoval)
        appListPendingRemoval = trustMissing ? [] : missing.subtracting(confirmedMissing)
        if !appListPendingRemoval.isEmpty {
            // Look once more before treating a brief gap inside an install or a move as an uninstall.
            scheduleAppListSync()
        }
        let hiddenFlag = Dictionary(all.map { (Self.appListKey($0), $0.appInfo.isHidden) }, uniquingKeysWith: { first, _ in first })
        let isHiddenNow: (String) -> Bool = { hiddenFlag[$0] ?? false }
        // Apps missing for the first time count as present in this pass, so only confirmed removals reach the plan.
        let plan = AppListSyncPlan.make(visible: visible, hidden: hidden, onDisk: onDisk.union(appListPendingRemoval), isHiddenNow: isHiddenNow)
        let applied = AppListSyncPlan.apply(plan: plan, visible: visible, hidden: hidden, isHiddenNow: isHiddenNow)
        let elapsedMs = Int(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000
        appListSyncTrace = "\(reason) sync \(elapsedMs)ms apps=\(all.count)"
        Self.appListSyncLog.debug("sync reason=\(reason, privacy: .public) apps=\(all.count) ms=\(elapsedMs) removed=\(plan.removed.count) moved=\(plan.moved.count) pending=\(self.appListPendingRemoval.count) applied=\(applied == nil ? "no" : "yes")")
        guard let (newVisible, newHidden) = applied else { return }
        // Confirmed uninstalled: retire the LCAppInfo of every model that described such a bundle, before the lists
        // let go of it. A view, a cache or arm32EmuApps may keep the object alive, and the same IPA installed again
        // lands at the same bundle path: looked up by that path (the built-in theme module does so), the leftover
        // passes for the new app, reports the previous install's data containers and, given a setter, saves its old
        // values into the new app's LCAppInfo.plist. A retired object remembers no container and saves nothing.
        // Memory only.
        if !plan.removed.isEmpty {
            let removedKeys = Set(plan.removed)
            var retired = Set<ObjectIdentifier>()
            for model in apps + hiddenApps + arm32EmuApps where removedKeys.contains(Self.appListKey(model)) {
                model.appInfo.autoSaveDisabled = true
                model.appInfo.containerInfo = nil
                model.appInfo.dataUUID = nil
                retired.insert(ObjectIdentifier(model))
            }
            // arm32EmuApps is not rebuilt below, so an uninstalled entry would stay there until the next launch.
            if !arm32EmuApps.isEmpty { arm32EmuApps.removeAll { retired.contains(ObjectIdentifier($0)) } }
        }
        let byKey = Dictionary(all.map { (Self.appListKey($0), $0) }, uniquingKeysWith: { first, _ in first })
        if newVisible != visible {
            apps = newVisible.compactMap { byKey[$0] }
        }
        if newHidden != hidden {
            hiddenApps = newHidden.compactMap { byKey[$0] }
        }
        // A hidden flag flipped outside LC's own UI (theme module, Files) has to reach the guest URL schemes as well,
        // exactly like changeAppVisibility does for LC's own toggle.
        for key in plan.moved {
            guard let model = byKey[key] else { continue }
            if isHiddenNow(key) {
                UserDefaults.lcShared().mutableArrayValue(forKey: "LCGuestURLSchemes")
                    .removeObjects(in: model.appInfo.urlSchemes() as! [Any])
            } else if multiLCStatus != 2 {
                if let schemes = model.appInfo.urlSchemes() { addGuestURLSchemes(schemes as! [Any]) }
            }
        }
    }

    private func addGuestURLSchemes(_ urlSchemes: [Any]) {
        let known = UserDefaults.lcShared().mutableArrayValue(forKey: "LCGuestURLSchemes")
        for scheme in urlSchemes where !known.contains(scheme) {
            known.add(scheme)
        }
    }

    /// Coalesces a burst of triggers into a single sync shortly after the last one, so in-between states of an install
    /// or a replacement can settle before anything is judged missing.
    func scheduleAppListSync() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.scheduleAppListSync() }
            return
        }
        appListSyncWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.syncAppListsWithDisk(reason: "scheduled") }
        appListSyncWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: item)
    }

    /// One sync pass right away, for the moments the stock list is about to be shown or the app has just come back.
    /// Followed by a look at the app folders for anything that appeared without LC's install flow.
    func requestAppListSync(reason: String, trustMissing: Bool = false) {
        let traceStart = CFAbsoluteTimeGetCurrent()
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.requestAppListSync(reason: reason, trustMissing: trustMissing) }
            return
        }
        appListSyncWorkItem?.cancel()
        appListSyncWorkItem = nil
        syncAppListsWithDisk(reason: reason, trustMissing: trustMissing)
        adoptAppsAddedFromDisk()
        appListSyncTrace += " total \(Int((CFAbsoluteTimeGetCurrent() - traceStart) * 1000))ms"
    }

    /// Passive hooks only: the hidden flag, the app coming back to the foreground, the theme module handing the screen
    /// back to the stock list, and the theme module announcing one of its own app-data writes. No file descriptors, no
    /// polling and no writes of its own. Main queue only; safe to call again.
    func startAppListSyncObservers() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.startAppListSyncObservers() }
            return
        }
        stopAppListSyncObservers()
        let center = NotificationCenter.default
        appListSyncObservers = [
            center.addObserver(forName: Self.appHiddenFlagDidChange, object: nil, queue: .main) { [weak self] _ in
                // The LCAppInfo.save that precedes this notification already told the theme module; the list move
                // that follows must not tell it a second time.
                self?.withAppListChangeNotesSuppressed({ self?.requestAppListSync(reason: "hiddenFlag") })
            },
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                self?.requestAppListSync(reason: "didBecomeActive")
            },
            center.addObserver(forName: Self.themeSettingsDidChange, object: nil, queue: .main) { [weak self] _ in
                self?.withAppListChangeNotesSuppressed({ self?.requestAppListSync(reason: "themeSettings") })
            },
            center.addObserver(forName: LCBuiltInModulesManager.themeModeDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
                self?.withAppListChangeNotesSuppressed({ self?.requestAppListSync(reason: "themeMode") })
            },
            // Synchronous on purpose (queue: nil): the theme module posts this from its write functions on the main
            // thread and calls its own refreshApps right after, so the stock list is already correct when that refresh
            // settles the module's "one rescan per change" bookkeeping.
            center.addObserver(forName: Self.themeAppListDidChange, object: nil, queue: nil) { [weak self] _ in
                self?.handleThemeAppListChange()
            },
        ]
    }

    /// Tells the theme module that the stock list changed (install, uninstall, hide, share / unshare, a saved property,
    /// the sort order dragged in LC's own list), so it rescans at once instead of on its next disk probe.
    func noteAppListChanged() {
        guard !appListChangeNotesSuppressed else { return }
        appListNoteCount += 1
        NotificationCenter.default.post(name: Self.appListDidChange, object: self)
    }

    private func withAppListChangeNotesSuppressed(_ body: () -> Void) {
        let wasSuppressed = appListChangeNotesSuppressed
        appListChangeNotesSuppressed = true
        body()
        appListChangeNotesSuppressed = wasSuppressed
    }

    /// The theme module has just written app data behind LC's back (its own LCAppInfo.plist writes, a bundle folder it
    /// deleted, the custom sort order). Brings the stock list and every live LCAppInfo / LCAppModel in line with the
    /// files now, so nothing depends on a theme switch or a relaunch any more: the "same IPA again" check after an
    /// uninstall from the theme, the JIT / tweak folder / JIT script toggles, hidden-flag moves, containers bound from
    /// the theme. Main thread only; nothing here is written to disk.
    func handleThemeAppListChange() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.handleThemeAppListChange() }
            return
        }
        // While LC signs a bundle, LCAppInfo.plist is rewritten from a background thread. Wait for that to finish
        // instead of merging into a dictionary the signer is editing. One retry chain at most, every 0.5 s for as long
        // as signing lasts; after 20 s go ahead anyway.
        if UserDefaults.standard.object(forKey: "SigningInProgress") != nil, themeAppListChangeRetries < 40 {
            guard !themeAppListChangeRetryPending else { return }
            themeAppListChangeRetryPending = true
            themeAppListChangeRetries += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self = self else { return }
                self.themeAppListChangeRetryPending = false
                self.handleThemeAppListChange()
            }
            return
        }
        themeAppListChangeRetries = 0
        adoptAppInfoChangesFromDisk()
        refreshMirrorsFromAppInfo()
        withAppListChangeNotesSuppressed {
            self.requestAppListSync(reason: "theme", trustMissing: true)
            self.adoptCustomSortOrderFromDefaults()
        }
    }

    /// Replaces the contents of every live LCAppInfo with what its LCAppInfo.plist holds now. Only files whose
    /// mtime / size changed since the last look are read (LCAppInfo.reloadInfoFromDisk compares and merges in place, so
    /// every LCAppModel, launch path or signer holding the object sees the new values). Never writes.
    private func adoptAppInfoChangesFromDisk() {
        var seen = Set<ObjectIdentifier>()
        for model in apps + hiddenApps + arm32EmuApps {
            let info = model.appInfo
            guard seen.insert(ObjectIdentifier(info)).inserted, !info.autoSaveDisabled,
                  let path: String = info.bundlePath() else { continue }
            let plistPath = path + "/LCAppInfo.plist"
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: plistPath),
                  let mtime = attrs[.modificationDate] as? Date,
                  let size = attrs[.size] as? NSNumber else { continue }
            let key = ObjectIdentifier(info)
            if let stamp = appInfoFileStamps[key], stamp.mtime == mtime, stamp.size == size { continue }
            appInfoFileStamps[key] = (mtime, size)
            _ = info.reloadFromDisk()
        }
        appInfoFileStamps = appInfoFileStamps.filter { seen.contains($0.key) }
    }

    /// LCAppModel copies every LCAppInfo value once, in init; the settings screen, the launch path and the list all read
    /// the copies. Values changed from the theme module are copied over here, only where they differ. Runs inside
    /// autoSaveDisabled, so the didSet write-backs of those copies write nothing. Left out on purpose: classic mode, the
    /// LC bundle id switch and SDK version spoof, whose setters do more than store a value (recompute a cache, rewrite
    /// Info.plist, parse the binary), and which nothing outside LC's own settings writes.
    private func refreshMirrorsFromAppInfo() {
        var seen = Set<LCAppModel>()
        for model in apps + hiddenApps + arm32EmuApps {
            guard seen.insert(model).inserted else { continue }
            let info = model.appInfo
            let wasDisabled = info.autoSaveDisabled
            info.autoSaveDisabled = true
            defer { info.autoSaveDisabled = wasDisabled }
            func sync<T: Equatable>(_ keyPath: ReferenceWritableKeyPath<LCAppModel, T>, _ value: T) {
                if model[keyPath: keyPath] != value { model[keyPath: keyPath] = value }
            }
            sync(\.uiIsJITNeeded, info.isJITNeeded)
            sync(\.uiHelperProcessesSupport, info.helperProcessesSupport)
            sync(\.uiIsHidden, info.isHidden)
            sync(\.uiIsLocked, info.isLocked)
            sync(\.uiIsShared, info.isShared)
            sync(\.uiSelectedLanguage, info.selectedLanguage ?? "")
            sync(\.uiTweakFolder, info.tweakFolder)
            sync(\.jitLaunchScriptJs, info.jitLaunchScriptJs)
            sync(\.uiDoSymlinkInbox, info.doSymlinkInbox)
            sync(\.uiFixFilePickerNew, info.fixFilePickerNew)
            sync(\.uiFixLocalNotification, info.fixLocalNotification)
            sync(\.uiFixBackgroundTaskIdentifiers, info.fixBackgroundTaskIdentifiers)
            sync(\.uiHideLiveContainer, info.hideLiveContainer)
            sync(\.uiTweakLoaderInjectFailed, info.info()["LCTweakLoaderCantInject"] as? Bool ?? false)
            sync(\.uiDontInjectTweakLoader, info.dontInjectTweakLoader)
            sync(\.uiDontLoadTweakLoader, info.dontLoadTweakLoader)
            sync(\.uiOrientationLock, info.orientationLock)
            sync(\.uiDontSign, info.dontSign)
            sync(\.uiSelected32BitEmulator, info.selected32BitEmulator ?? "")
            sync(\.uiRemark, info.remark ?? "")
            sync(\.uiIsMultitaskModeSpecificed, info.multitaskSpecified)
            sync(\.uiIs32bit, info.is32bit)
            // Rebuilding containers resolves bookmarks and creates folders: only when the list on disk really differs.
            if info.containerInfo != nil {
                let diskNames = (info.containerInfo as? [[String : Any]] ?? []).map { ($0["folderName"] as? String) ?? "" }
                if diskNames != model.uiContainers.map({ $0.folderName }) || model.uiDefaultDataFolder != info.dataUUID {
                    let selectedFolder = model.uiSelectedContainer?.folderName
                    let fresh = info.containers
                    model.uiContainers = fresh
                    model.uiDefaultDataFolder = info.dataUUID
                    model.uiSelectedContainer = fresh.first(where: { $0.folderName == selectedFolder })
                        ?? fresh.first(where: { $0.folderName == model.uiDefaultDataFolder })
                }
            }
        }
    }

    /// Picks up app folders that appeared without LC's install flow (copied in through Files, another tool...), the way
    /// the launch scan does: the folder must hold a readable Info.plist with a bundle identifier. Skipped while LC is
    /// signing, so a bundle that is still being installed is not grabbed from under the install flow; that flow also
    /// drops a duplicate of its own folder before appending.
    private func adoptAppsAddedFromDisk() {
        guard UserDefaults.standard.object(forKey: "SigningInProgress") == nil else { return }
        let fm = FileManager.default
        var known = Set(apps.map(Self.appListKey) + hiddenApps.map(Self.appListKey))
        var roots = [(path: LCPath.bundlePath.path, shared: false)]
        if LCPath.lcGroupDocPath != LCPath.docPath {
            roots.append((LCPath.lcGroupBundlePath.path, true))
        }
        for root in roots {
            let folders = ((try? fm.contentsOfDirectory(atPath: root.path)) ?? []).sorted()
            for folder in folders {
                guard folder.hasSuffix(".app") else { continue }
                let key = (root.shared ? "shared|" : "local|") + folder
                guard !known.contains(key), let info = LCAppInfo(bundlePath: root.path + "/" + folder),
                      info.bundleIdentifier() != nil else { continue }
                info.relativeBundlePath = folder
                info.isShared = root.shared
                let model = LCAppModel(appInfo: info)
                if info.isHidden {
                    hiddenApps.append(model)
                } else {
                    apps.append(model)
                    if multiLCStatus != 2 { addGuestURLSchemes(info.urlSchemes() as! [Any]) }
                }
                if info.is32bitEmulator { arm32EmuApps.append(model) }
                known.insert(key)
            }
        }
    }

    /// LCAppSortManager reads LCCustomSortOrder once, in init. Dragging in the theme module rewrites that key, so pick
    /// the new order up (the manager then re-sorts its lists itself).
    private func adoptCustomSortOrderFromDefaults() {
        let onDisk = LCUtils.appGroupUserDefault.array(forKey: "LCCustomSortOrder") as? [String] ?? []
        guard onDisk != LCAppSortManager.shared.customSortOrder else { return }
        LCAppSortManager.shared.customSortOrder = onDisk
    }

    private func stopAppListSyncObservers() {
        appListSyncObservers.forEach { NotificationCenter.default.removeObserver($0) }
        appListSyncObservers.removeAll()
    }
}

class DataManager {
    static let shared = DataManager()
    let model = SharedModel()
}

class AlertHelper<T> : ObservableObject {
    @Published var show = false
    private var result : T?
    private var c : UnsafeContinuation<Void, Never>? = nil
    
    func open() async -> T? {
        await withUnsafeContinuation { c in
            self.c = c
            Task { await MainActor.run {
                self.show = true
            }}
        }
        return self.result
    }
    
    func close(result: T?) {
        if let c {
            self.result = result
            c.resume()
            self.c = nil
        }
        DispatchQueue.main.async {
            self.show = false
        }

    }
}

typealias YesNoHelper = AlertHelper<Bool>

class InputHelper : AlertHelper<String> {
    @Published var initVal = ""
    
    func open(initVal: String) async -> String? {
        self.initVal = initVal
        return await super.open()
    }
    
    override func open() async -> String? {
        self.initVal = ""
        return await super.open()
    }
}

extension String: @retroactive Error {}
extension String: @retroactive LocalizedError {
    public var errorDescription: String? { return self }
        
    private static var enBundle : Bundle? = {
        let language = "en"
        let path = Bundle.main.path(forResource:language, ofType: "lproj")
        let bundle = Bundle(path: path!)
        return bundle
    }()
    
    var loc: String {
        let message = NSLocalizedString(self, comment: "")
        if message != self {
            return message
        }

        if let forcedString = String.enBundle?.localizedString(forKey: self, value: nil, table: nil){
            return forcedString
        }else {
            return self
        }
    }
    
    func localizeWithFormat(_ arguments: CVarArg...) -> String{
        String.localizedStringWithFormat(self.loc, arguments)
    }
    
    func sanitizeNonACSII() -> String  {
        filter { $0.isASCII }
    }
}

extension UTType {
    static let ipa = UTType(filenameExtension: "ipa")!
    static let tipa = UTType(filenameExtension: "tipa")!
    static let dylib = UTType(filenameExtension: "dylib")!
    static let deb = UTType(filenameExtension: "deb")!
    static let lcFramework = UTType(filenameExtension: "framework", conformingTo: .package)!
    static let p12 = UTType(filenameExtension: "p12")!
}

extension Color {
    func readableTextColor() -> Color {
        let color = Color(.systemBackground)
        let percentage = 0.5
        
        // https://stackoverflow.com/a/78649412
        let components1 = UIColor(self).cgColor.components!
        var bgR: CGFloat = 0, bgG: CGFloat = 0, bgB: CGFloat = 0, bgA: CGFloat = 0
        UIColor(color).getRed(&bgR, green: &bgG, blue: &bgB, alpha: &bgA)
        var red = (1.0 - percentage) * components1[0] + percentage * bgR
        var green = (1.0 - percentage) * components1[1] + percentage * bgG
        var blue = (1.0 - percentage) * components1[2] + percentage * bgB
        //var alpha = (1.0 - percentage) * components1[3] + percentage * bgA
        //UIColor(mix(with: Color(.systemBackground), by: 0.5)).getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        
        let brightness = (0.2126*red + 0.7152*green + 0.0722*blue);
        let brightnessOffset = brightness < 0.5 ? 0.4 : -0.4
        red = min(Double(red) + brightnessOffset, 1.0)
        green = min(Double(green) + brightnessOffset, 1.0)
        blue = min(Double(blue) + brightnessOffset, 1.0)
        return Color(red: red, green: green, blue: blue)
    }
}

struct ImageDocument: FileDocument {
    var data: Data
    
    static var readableContentTypes: [UTType] {
        [UTType.image] // Specify that the document supports image files
    }
    
    // Initialize with data
    init(uiImage: UIImage) {
        self.data = uiImage.pngData()!
    }
    
    // Function to read the data from the file
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.data = data
    }
    
    // Write data to the file
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        return FileWrapper(regularFileWithContents: data)
    }
}


struct SiteAssociationDetailItem : Codable {
    var appID: String?
    var appIDs: [String]?
    
    func getBundleIds() -> [String] {
        var ans : [String] = []
        // get rid of developer id
        if let appID = appID, appID.count > 11 {
            let index = appID.index(appID.startIndex, offsetBy: 11)
            let modifiedString = String(appID[index...])
            ans.append(modifiedString)
        }
        if let appIDs = appIDs {
            for appID in appIDs {
                if appID.count > 11 {
                    let index = appID.index(appID.startIndex, offsetBy: 11)
                    let modifiedString = String(appID[index...])
                    ans.append(modifiedString)
                }
            }
        }
        return ans
    }
}

struct AppLinks : Codable {
    var details : [SiteAssociationDetailItem]?
}

struct SiteAssociation : Codable {
    var applinks: AppLinks?
}


struct JITStreamerEBLaunchAppResponse : Codable {
    let ok: Bool
    let launching: Bool
    let position: Int?
    let error: String?
}

struct JITStreamerEBStatusResponse : Codable {
    let ok: Bool
    let done: Bool
    let position: Int?
    let error: String?
}

struct JITStreamerEBMountResponse : Codable {
    let ok: Bool
    let mounting: Bool
    let error: String?
}



extension NSNotification {
    static let InstallAppNotification = Notification.Name.init("InstallAppNotification")
}

public enum LCTabIdentifier: Hashable {
    case sources
    case apps
    case tweaks
    case settings
}


enum BatchMoveError: LocalizedError {
    case emptySource(URL)
    case sourceDoesNotExist(URL)
    case sourceIsNotReachable(URL, underlying: Error)
    case sourceParentIsNotWritable(URL)
    case destinationAlreadyExists(URL)
    case destinationParentDoesNotExist(URL)
    case destinationParentIsNotDirectory(URL)
    case destinationParentIsNotWritable(URL)
    case duplicateSource(URL)
    case duplicateDestination(URL)
    case sourceEqualsDestination(URL)
    case moveWouldPlaceDirectoryInsideItself(source: URL, destination: URL)
    case moveFailed(source: URL, destination: URL, underlying: Error)

    var errorDescription: String? {
        switch self {
        case .emptySource(let url):
            return "Source URL is invalid: \(url)"
        case .sourceDoesNotExist(let url):
            return "Source does not exist: \(url.path)"
        case .sourceIsNotReachable(let url, let error):
            return "Source is not reachable: \(url.path). \(error)"
        case .sourceParentIsNotWritable(let url):
            return "Source parent is not writable: : \(url.path)"
        case .destinationAlreadyExists(let url):
            return "Destination already exists: \(url.path). Delete or rename this file/folder to continue."
        case .destinationParentDoesNotExist(let url):
            return "Destination parent directory does not exist: \(url.path)"
        case .destinationParentIsNotDirectory(let url):
            return "Destination parent is not a directory: \(url.path)"
        case .destinationParentIsNotWritable(let url):
            return "Destination parent is not writable: \(url.path)"
        case .duplicateSource(let url):
            return "Duplicate source URL in move list: \(url.path)"
        case .duplicateDestination(let url):
            return "Duplicate destination URL in move list: \(url.path)"
        case .sourceEqualsDestination(let url):
            return "Source and destination are the same: \(url.path)"
        case .moveWouldPlaceDirectoryInsideItself(let source, let destination):
            return "Cannot move directory \(source.path) inside itself at \(destination.path)"
        case .moveFailed(let source, let destination, let error):
            return "Failed to move \(source.path) to \(destination.path). \(error)"
        }
    }

}
