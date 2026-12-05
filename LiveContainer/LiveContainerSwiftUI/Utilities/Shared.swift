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
    
    @Published var apps : [LCAppModel] = []
    @Published var arm32EmuApps : [LCAppModel] = []
    @Published var hiddenApps : [LCAppModel] = []
    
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

    /// Posted by `LCAppInfo.setIsHidden:` whenever the flag changed; LC's own UI and tweak modules both go through it.
    static let appHiddenFlagDidChange = Notification.Name("LCAppHiddenFlagDidChange")
    /// Posted by LCAnimeTheme right before it hands the screen back to the stock list, both with the module bundled
    /// (built-in mode) and with it injected as a tweak. Matched by name on purpose: no module, no notification.
    static let themeSettingsDidChange = Notification.Name("LCATSettingsDidChangeNotification")
    private static let appListSyncLog = Logger(subsystem: "com.kdt.livecontainer", category: "AppListSync")

    private var appListSyncObservers: [NSObjectProtocol] = []
    private var appListSyncWorkItem: DispatchWorkItem?
    /// Bundle keys found missing from disk on the previous pass; an app is removed only if it is still missing on the next pass.
    private var appListPendingRemoval = Set<String>()

    private static func appListKey(_ model: LCAppModel) -> String {
        // Folder names are only unique inside one app root, so prefix with the root to keep keys unique.
        return (model.appInfo.isShared ? "shared|" : "local|") + (model.appInfo.relativeBundlePath ?? "")
    }

    /// Drops apps whose bundle folder has been gone from disk for two passes in a row (uninstalled from Files or a tweak
    /// module) and moves apps whose hidden flag was flipped from outside LC into the matching list. Nothing is added
    /// here: LC's own install flow inserts new apps. Main queue only; leaves the lists alone when they already match.
    /// `reason` names the trigger that asked for the pass; it only goes to the log.
    func syncAppListsWithDisk(reason: String) {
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
        let confirmedMissing = missing.intersection(appListPendingRemoval)
        appListPendingRemoval = missing.subtracting(confirmedMissing)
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
        Self.appListSyncLog.debug("sync reason=\(reason, privacy: .public) apps=\(all.count) ms=\(elapsedMs) removed=\(plan.removed.count) moved=\(plan.moved.count) pending=\(self.appListPendingRemoval.count) applied=\(applied == nil ? "no" : "yes")")
        guard let (newVisible, newHidden) = applied else { return }
        let byKey = Dictionary(all.map { (Self.appListKey($0), $0) }, uniquingKeysWith: { first, _ in first })
        if newVisible != visible {
            apps = newVisible.compactMap { byKey[$0] }
        }
        if newHidden != hidden {
            hiddenApps = newHidden.compactMap { byKey[$0] }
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
    func requestAppListSync(reason: String) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.requestAppListSync(reason: reason) }
            return
        }
        appListSyncWorkItem?.cancel()
        appListSyncWorkItem = nil
        syncAppListsWithDisk(reason: reason)
    }

    /// Passive hooks only: the hidden flag, the app coming back to the foreground, and the theme module handing the
    /// screen back to the stock list. No file descriptors, no polling and no writes of its own. Main queue only; safe
    /// to call again.
    func startAppListSyncObservers() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.startAppListSyncObservers() }
            return
        }
        stopAppListSyncObservers()
        let center = NotificationCenter.default
        appListSyncObservers = [
            center.addObserver(forName: Self.appHiddenFlagDidChange, object: nil, queue: .main) { [weak self] _ in
                self?.requestAppListSync(reason: "hiddenFlag")
            },
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                self?.requestAppListSync(reason: "didBecomeActive")
            },
            center.addObserver(forName: Self.themeSettingsDidChange, object: nil, queue: .main) { [weak self] _ in
                self?.requestAppListSync(reason: "themeSettings")
            },
            center.addObserver(forName: LCBuiltInModulesManager.themeModeDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
                self?.requestAppListSync(reason: "themeMode")
            },
        ]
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
