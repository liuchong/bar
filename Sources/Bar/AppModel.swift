import AppKit
import ApplicationServices
import BarCore
import BarNative
import Combine
import ServiceManagement
import OSLog

// MARK: - Native Ordering Plan

struct NativeOrderingPlan {
    let left: [MenuItem]
    let right: [MenuItem]
    let preservedIDs: Set<String>
    var items: [MenuItem] { left + right }

    var hasManagedPins: Bool {
        !left.isEmpty || right.contains { !preservedIDs.contains($0.id) }
    }

    func preservesOrder(of previous: NativeOrderingPlan) -> Bool {
        func keys(_ items: [MenuItem]) -> [String] { items.map { "\($0.id):\($0.pid)" } }
        func isSubsequence(_ current: [String], of old: [String]) -> Bool {
            var rest = current[...]
            for value in old where rest.first == value { rest = rest.dropFirst() }
            return rest.isEmpty
        }
        return preservedIDs.isSubset(of: previous.preservedIDs) &&
            isSubsequence(keys(left), of: keys(previous.left)) &&
            isSubsequence(keys(right.filter { !preservedIDs.contains($0.id) }),
                          of: keys(previous.right.filter { !previous.preservedIDs.contains($0.id) }))
    }

    func signature(revision: Int) -> String {
        func key(_ item: MenuItem) -> String { "\(item.id):\(item.pid)" }
        let managedLeft = left.map(key).joined(separator: "|")
        let managedRight = right.filter { !preservedIDs.contains($0.id) }.map(key).joined(separator: "|")
        let preserved = right.filter { preservedIDs.contains($0.id) }.map(key).sorted().joined(separator: "|")
        return "\(revision):L[\(managedLeft)]R[\(managedRight)]P[\(preserved)]"
    }

    func managedSignature(revision: Int) -> String {
        func key(_ item: MenuItem) -> String { "\(item.id):\(item.pid)" }
        let managedLeft = left.map(key).joined(separator: "|")
        let managedRight = right.filter { !preservedIDs.contains($0.id) }.map(key).joined(separator: "|")
        return "\(revision):L[\(managedLeft)]R[\(managedRight)]"
    }
}

// MARK: - Runtime Backends

protocol VisibilityLeaseHandle: AnyObject {
    func invalidate()
}

extension BARVisibilityLease: VisibilityLeaseHandle {}

@MainActor
protocol VisibilityServiceBackend {
    var isAvailable: Bool { get }
    func activate(bundles: [String], systemItems: [Int],
                  completion: @escaping @MainActor @Sendable (VisibilityLeaseHandle?, Error?) -> Void)
}

@MainActor
final class SystemVisibilityBackend: VisibilityServiceBackend {
    var isAvailable: Bool { BARVisibilityLease.isAvailable() }

    func activate(bundles: [String], systemItems: [Int],
                  completion: @escaping @MainActor @Sendable (VisibilityLeaseHandle?, Error?) -> Void) {
        BARVisibilityLease.activate(withBundles: bundles, systemItems: systemItems.map { NSNumber(value: $0) }) { lease, error in
            Task { @MainActor in
                completion(lease, error)
            }
        }
    }
}

@MainActor
protocol MenuBarRuntimeBackend {
    func syncRunningProcesses() -> [String: Set<Int32>]
    func cachedRunningProcesses() -> [String: Set<Int32>]
    func visibleMenuBarItems(host: String) async -> [MenuItem]
    func extrasItems(forBundles bundles: Set<String>?, host: String) async -> [MenuItem]
    func familyPIDs(for item: MenuItem) -> Set<pid_t>
    func captureStable(_ items: [MenuItem], visibleRefresh: @escaping (String) async -> [MenuItem]) async throws -> [String: MenuBarImage]
    func press(_ item: MenuItem, right: Bool) async -> AXError
    func itemStateToken(_ item: MenuItem) async -> String
    func hasOpenMenu(_ item: MenuItem) async -> Bool
    func clickNative(at point: CGPoint, right: Bool) async -> Bool
    func presentationSnapshot(pids: Set<pid_t>) -> MenuPresentation
    func displayFrames() -> [CGRect]
    func isAccessibilityTrusted() -> Bool
    func frontmostApplication() -> (pid: pid_t, bundleID: String?)?
    func frontmostAppMenuMaxX(on displayBounds: CGRect) -> CGFloat?
    func registrationMismatchApps(for items: [MenuItem], configuration: Configuration) -> [String]
    func onAppLaunched(_ app: NSRunningApplication)
    func onAppTerminated(_ app: NSRunningApplication)
}

@MainActor
final class SystemMenuBarRuntime: MenuBarRuntimeBackend {
    private let metadataCache = ProcessMetadataCache()
    private let scanQueue = DispatchQueue(label: "bar.accessibility", qos: .userInitiated)
    private let lookupQueue = DispatchQueue(label: "bar.accessibility.lookup", qos: .userInitiated)
    private let actionQueue = DispatchQueue(label: "bar.menu-actions", qos: .userInitiated)
    private var syncedOnce = false

    func syncRunningProcesses() -> [String: Set<Int32>] {
        let entries = metadataCache.sync(runningApplications: NSWorkspace.shared.runningApplications)
        syncedOnce = true
        var result: [String: Set<Int32>] = [:]
        for entry in entries {
            result[entry.bundleID, default: []].insert(entry.pid)
        }
        return result
    }

    func cachedRunningProcesses() -> [String: Set<Int32>] {
        if !syncedOnce { return syncRunningProcesses() }
        let entries = metadataCache.allEntries()
        var result: [String: Set<Int32>] = [:]
        for entry in entries {
            result[entry.bundleID, default: []].insert(entry.pid)
        }
        return result
    }

    func onAppLaunched(_ app: NSRunningApplication) {
        _ = metadataCache.ingest(app)
    }

    func onAppTerminated(_ app: NSRunningApplication) {
        metadataCache.remove(pid: app.processIdentifier)
    }

    func visibleMenuBarItems(host: String) async -> [MenuItem] {
        let inputSourceNames = InputSourceMenu.names()
        let cache = metadataCache
        return await withCheckedContinuation { continuation in
            lookupQueue.async {
                let found = MenuAccessibility.visibleMenuBarItems(
                    host: host,
                    metadataCache: cache,
                    inputSourceNames: inputSourceNames
                )
                continuation.resume(returning: found)
            }
        }
    }

    func extrasItems(forBundles bundles: Set<String>?, host: String) async -> [MenuItem] {
        let allEntries = syncedOnce ? metadataCache.allEntries() : metadataCache.sync(runningApplications: NSWorkspace.shared.runningApplications)
        syncedOnce = true
        let targets: [CachedProcessInfo]
        if let bundles {
            targets = allEntries.filter { bundles.contains($0.bundleID) }
        } else {
            targets = allEntries
        }
        guard !targets.isEmpty else { return [] }
        return await withCheckedContinuation { continuation in
            scanQueue.async {
                let found = MenuAccessibility.extrasItems(for: targets, host: host)
                continuation.resume(returning: found)
            }
        }
    }

    func familyPIDs(for item: MenuItem) -> Set<pid_t> {
        var pids = metadataCache.familyPIDs(for: item.pid, bundle: item.bundle)
        for agent in NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.MenuBarAgent") {
            pids.insert(agent.processIdentifier)
        }
        if SystemItemPolicy.isSystem(item.bundle) {
            for entry in metadataCache.allEntries() where MenuAccessibility.systemHosts.contains(entry.bundleID) {
                pids.insert(entry.pid)
            }
        }
        return pids
    }

    func captureStable(_ items: [MenuItem], visibleRefresh: @escaping (String) async -> [MenuItem]) async throws -> [String: MenuBarImage] {
        try await MenuBarImages.captureStable(items, refresh: visibleRefresh)
    }

    func press(_ item: MenuItem, right: Bool) async -> AXError {
        await withCheckedContinuation { continuation in
            actionQueue.async {
                continuation.resume(returning: MenuAccessibility.press(item, right: right))
            }
        }
    }

    func itemStateToken(_ item: MenuItem) async -> String {
        await withCheckedContinuation { continuation in
            actionQueue.async {
                continuation.resume(returning: MenuAccessibility.elementStateToken(item.element))
            }
        }
    }

    func hasOpenMenu(_ item: MenuItem) async -> Bool {
        await withCheckedContinuation { continuation in
            actionQueue.async {
                continuation.resume(returning: MenuAccessibility.hasOpenMenu(item))
            }
        }
    }

    func clickNative(at point: CGPoint, right: Bool) async -> Bool {
        await NativePointer.click(at: point, right: right)
    }

    func presentationSnapshot(pids: Set<pid_t>) -> MenuPresentation {
        MenuPresentation(pids: pids)
    }

    func displayFrames() -> [CGRect] {
        NSScreen.screens.compactMap { screen in
            (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber).map {
                CGDisplayBounds($0.uint32Value)
            }
        }
    }

    func isAccessibilityTrusted() -> Bool {
        AXIsProcessTrusted()
    }

    func frontmostApplication() -> (pid: pid_t, bundleID: String?)? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        return (app.processIdentifier, app.bundleIdentifier)
    }

    func frontmostAppMenuMaxX(on displayBounds: CGRect) -> CGFloat? {
        MenuAccessibility.frontmostAppMenuMaxX(on: displayBounds)
    }

    func registrationMismatchApps(for items: [MenuItem], configuration: Configuration) -> [String] {
        let directories = FileManager.default.urls(for: .applicationDirectory, in: .localDomainMask)
        var mismatched: [String] = []
        var seen = Set<String>()
        for entry in items where configuration.disposition(for: entry.bundle) == .untouched && !entry.bundle.hasPrefix("com.apple.") {
            guard !seen.contains(entry.bundle) else { continue }
            seen.insert(entry.bundle)
            guard let info = metadataCache.info(for: entry.pid), let actual = info.bundleURL else { continue }
            let registered = NSWorkspace.shared.urlForApplication(withBundleIdentifier: entry.bundle)
            let installed = directories.contains { actual.standardizedFileURL.path.hasPrefix($0.standardizedFileURL.path + "/") }
            if !installed || actual.standardizedFileURL != registered?.standardizedFileURL {
                mismatched.append(entry.appName)
            }
        }
        return mismatched.sorted()
    }
}

// MARK: - AppModel

@MainActor
final class AppModel: ObservableObject {
    enum ScanMode {
        case full
        case visibleOnly
        case hiddenMaintenance
    }

    @Published var configuration: Configuration
    @Published var items: [MenuItem] = []
    @Published var systemItems: [MenuItem] = []
    @Published var menuImages: [String: MenuBarImage] = [:]
    @Published var imageAccess = false
    @Published var capturingImages = false
    @Published var imageMessage: String?
    @Published var trusted: Bool
    @Published var message: String?
    @Published var registrationWarning: String?
    @Published var orderingMessage: String?
    @Published var orderingVerified = false
    @Published var engineAvailable: Bool
    @Published var expanded = false
    @Published var paused = false
    @Published var launchAtLogin = SMAppService.mainApp.status == .enabled
    @Published private var resolvedMetadataVersion = 0

    var imagesDidRefresh: (() -> Void)?
    var nativeBarAnchor: (() -> CGRect?)?
    var presentationChanged: (() -> Void)?
    var beforeOpeningItem: (() -> Void)?
    var ownMenusTracking = 0

    let host = Bundle.main.bundleIdentifier ?? "com.liuchong.bar"

    private let store: ConfigurationStore
    private let visibilityBackend: VisibilityServiceBackend
    private let runtime: MenuBarRuntimeBackend
    private let imageAuthorization: @MainActor () -> Bool
    private let nowProvider: () -> Double
    private let logger = Logger(subsystem: "com.liuchong.bar", category: "Coordinator")

    // Metadata cache (loaded asynchronously off MainActor)
    private var applicationMetadata: [String: ApplicationMetadata] = [:]
    private var applicationMetadataPending = Set<String>()
    private var applicationMetadataAttempts: [String: Date] = [:]
    private var metadataTasks: [String: Task<Void, Never>] = [:]

    // Visibility lease & self-healing backoff state
    private var lease: VisibilityLeaseHandle?
    private var generation = 0
    private var lastAllowed: Set<String>?
    private var lastSystemItems: Set<Int>?
    private var acknowledgedAllowed: Set<String>?
    private var acknowledgedSystemItems: Set<Int>?
    private var visibilityRetryState = VisibilityRetryState()
    private var visibilityRetryTask: Task<Void, Never>?
    private var visibilityErrorMessage: String?
    private var visibilityWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var lastRegistrationCheckKey = ""

    // Bundle preparation & capture state
    private var initialCaptureComplete = false
    private var preparedBundles = Set<String>()
    private var preparing = Set<String>()
    private var preparationBundle: String?
    private var unplaced = Set<String>()
    private var unplacedRetryAt: [String: Date] = [:]
    private var unplacedAttempts: [String: Int] = [:]
    private var dispositionRequests: [String: Int] = [:]
    private var cleanMenuImages: [String: MenuBarImage] = [:]
    private var imageTask: Task<Void, Never>?
    private var ruleTask: Task<Void, Never>?
    private var rulePreparationMessage: String?

    // Notification pop-out state
    private var notificationRevealState = NotificationRevealState()
    private var notificationWakeTask: Task<Void, Never>?
    private var notificationCaptureTask: Task<Void, Never>?

    // Menu interaction state
    private var temporaryBundle: String?
    private var menuItem: MenuItem?
    private var openingItemID: String?
    private var openingToken = UUID()
    private var openingTask: Task<Void, Never>?
    private var menuPresentation: MenuPresentation?
    private var menuStarted = Date.distantPast
    private var menuSeen = false
    private var checkingExternalMenu = false
    private(set) var externalMenuOpen = false

    // Pinned ordering state
    private var orderingTask: Task<Void, Never>?
    private var orderingWakeTask: Task<Void, Never>?
    private var orderingNotBefore = Date.distantPast
    private var orderRevision = 0
    private var checkedOrder = ""
    private var checkedManagedOrder = ""

    // Event-driven observation & scanning state
    private var barObserver: MenuBarAgentObserver?
    private var maintenanceTimer: Timer?
    private var appearanceObserver: NSObjectProtocol?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var activeObserver: NSObjectProtocol?
    private var workspaceRevision = 0
    private var workspaceTask: Task<Void, Never>?
    private var scanTask: Task<Void, Never>?
    private var pendingScanMode: ScanMode?
    private var lastItemsSignature: [MenuItem.Signature] = []
    private var stopping = false

    var preparingRules: Bool { ruleTask != nil || !preparing.isEmpty }
    var orderingItems: Bool { orderingTask != nil }
    var menuIsActive: Bool { menuItem != nil }
    var visibilitySettled: Bool {
        initialCaptureComplete && acknowledgedAllowed == lastAllowed && acknowledgedSystemItems == lastSystemItems
    }
    var isInVisibilityBackoff: Bool {
        visibilityRetryState.isInBackoff(now: nowProvider())
    }

    init(store: ConfigurationStore? = nil,
         imageAuthorization: @escaping @MainActor () -> Bool = { MenuBarImages.authorized },
         visibilityBackend: VisibilityServiceBackend? = nil,
         runtime: MenuBarRuntimeBackend? = nil,
         nowProvider: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime }) {
        self.imageAuthorization = imageAuthorization
        self.visibilityBackend = visibilityBackend ?? SystemVisibilityBackend()
        self.runtime = runtime ?? SystemMenuBarRuntime()
        self.nowProvider = nowProvider
        self.trusted = self.runtime.isAccessibilityTrusted()
        self.engineAvailable = self.visibilityBackend.isAvailable
        self.imageAccess = imageAuthorization()
        let location = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Bar/settings.json")
        self.store = store ?? ConfigurationStore(url: location)
        do { configuration = try self.store.load() }
        catch { configuration = Configuration(); message = "设置读取失败，已保持所有图标可见：\(error.localizedDescription)" }
    }

    // MARK: - Derived Views

    var collected: [MenuItem] {
        let ranks = Dictionary(configuration.sorted(Array(Set(items.map(\.bundle)))).enumerated()
            .map { ($1, $0) }, uniquingKeysWith: min)
        return items.filter { configuration.disposition(for: $0.bundle) == .collected }
            .sorted {
                let left = ranks[$0.bundle] ?? 0, right = ranks[$1.bundle] ?? 0
                return left == right ? $0.id.localizedStandardCompare($1.id) == .orderedAscending : left < right
            }
    }

    private var activeNotificationBundles: Set<String> {
        notificationRevealState.activeBundles(now: nowProvider(), configuration: configuration)
    }

    var nativePreservedItems: [MenuItem] {
        let notified = activeNotificationBundles
        return items.filter { item in
            let mode = configuration.disposition(for: item.bundle)
            return mode == .untouched || mode == .pinned || preparing.contains(item.bundle) ||
                unplaced.contains(item.bundle) || notified.contains(item.bundle)
        }
    }

    var pinned: [MenuItem] { pinned(using: configuration) }

    private func pinned(using configuration: Configuration) -> [MenuItem] {
        let ranks = Dictionary(configuration.sorted(items.map(\.bundle)).enumerated().map { ($1, $0) }, uniquingKeysWith: min)
        return items.filter { configuration.disposition(for: $0.bundle) == .pinned }.sorted {
            let a = ranks[$0.bundle] ?? 0, b = ranks[$1.bundle] ?? 0
            return a == b ? $0.id.localizedStandardCompare($1.id) == .orderedAscending : a < b
        }
    }

    func entries(on side: ItemSide) -> [DrawerEntry] {
        let selected = collected.filter { configuration.side(for: $0.bundle) == side && isHiddenForDrawer($0.bundle) }
        let ready = selected.filter { menuImages[$0.id] != nil }
        var entries = ready.map { DrawerEntry(item: $0, width: iconWidth($0)) }
        if ready.count != selected.count { entries.append(DrawerEntry(item: nil, width: 116)) }
        return entries
    }

    var drawerEntries: [DrawerEntry] { entries(on: .left) + entries(on: .right) }

    func isHiddenForDrawer(_ bundle: String) -> Bool {
        guard !paused, !isInVisibilityBackoff, !preparing.contains(bundle), !unplaced.contains(bundle),
              bundle != temporaryBundle, !activeNotificationBundles.contains(bundle) else { return false }
        return isActivelyHiddenByLease(bundle)
    }

    private func isActivelyHiddenByLease(_ bundle: String) -> Bool {
        if let number = SystemItemPolicy.identifiers[bundle] {
            return lastSystemItems?.contains(number) == false && acknowledgedSystemItems?.contains(number) == false
        }
        return lastAllowed?.contains(bundle) == false && acknowledgedAllowed?.contains(bundle) == false
    }

    func iconWidth(_ item: MenuItem) -> CGFloat {
        max(22, menuImages[item.id]?.width ?? min(32, item.frame.width))
    }

    /// Pure projection for SwiftUI; offline bundle metadata is resolved asynchronously off MainActor.
    var applications: [(id: String, name: String, icon: NSImage?, count: Int)] {
        _ = resolvedMetadataVersion
        let grouped = Dictionary(grouping: items, by: \.bundle)
        let allIDs = configuration.sorted(Array(Set(grouped.keys).union(configuration.dispositions.keys)))
            .filter { (!$0.hasPrefix("com.apple.") || SystemItemPolicy.isSystem($0)) && $0 != host }
        var missingOffline: [String] = []
        let rows: [(id: String, name: String, icon: NSImage?, count: Int)] = allIDs.map { id in
            let entries = grouped[id] ?? []
            let system = SystemItemPolicy.isSystem(id)
            if !system && entries.isEmpty && applicationMetadata[id] == nil && !applicationMetadataPending.contains(id) {
                let lastAttempt = applicationMetadataAttempts[id] ?? .distantPast
                if Date().timeIntervalSince(lastAttempt) >= 120 {
                    missingOffline.append(id)
                }
            }
            let metadata = applicationMetadata[id]
            let knownSystemTitle = SystemItemPolicy.title(id)
            let fallbackName = system ? knownSystemTitle : id
            let fallbackIcon = system ? NSImage(systemSymbolName: SystemItemPolicy.symbol(id), accessibilityDescription: nil) : nil
            return (id, entries.first?.appName ?? metadata?.name ?? fallbackName,
                    entries.first?.icon ?? metadata?.icon ?? fallbackIcon, entries.count)
        }
        if !missingOffline.isEmpty {
            DispatchQueue.main.async { [weak self] in
                self?.resolveOfflineMetadata(missingOffline)
            }
        }
        return rows
    }

    var systemApplications: [(id: String, name: String, icon: NSImage?, count: Int)] {
        let system = applications.filter { SystemItemPolicy.isSystem($0.id) }
        return system.filter { SystemItemPolicy.isManageable($0.id) } +
            system.filter { !SystemItemPolicy.isManageable($0.id) }
    }

    private func resolveOfflineMetadata(_ identifiers: [String]) {
        guard !stopping else { return }
        for id in identifiers {
            guard applicationMetadata[id] == nil, !applicationMetadataPending.contains(id) else { continue }
            applicationMetadataPending.insert(id)
            applicationMetadataAttempts[id] = Date()
            metadataTasks[id]?.cancel()
            metadataTasks[id] = Task.detached(priority: .utility) { [weak self] in
                let resolved = ApplicationMetadata.resolve(id)
                await MainActor.run { [weak self] in
                    guard let self, !self.stopping else { return }
                    self.applicationMetadataPending.remove(id)
                    self.metadataTasks.removeValue(forKey: id)
                    if let resolved {
                        self.applicationMetadata[id] = resolved
                        self.resolvedMetadataVersion += 1
                    }
                }
            }
        }
    }

    // MARK: - Lifecycle Start / Shutdown

    func start() {
        _ = runtime.syncRunningProcesses()
        barObserver = MenuBarAgentObserver { [weak self] in
            self?.scan(mode: .visibleOnly)
        }
        barObserver?.ensureAttached()
        scan(mode: .full)

        appearanceObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("AppleInterfaceThemeChangedNotification"), object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.refreshImages(force: true) }
            }

        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.syncImagePermissionIfChanged() }
            }

        // Low-frequency maintenance timer (8s): only inspects hidden collected items for
        // notification badges, backoff retries, or awaiting discovery. Zero full-system scans.
        maintenanceTimer = Timer.scheduledTimer(withTimeInterval: 8, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.runMaintenanceTick() }
        }

        let center = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(center.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            Task { @MainActor in
                if let app { self?.runtime.onAppLaunched(app) }
                if app?.bundleIdentifier == "com.apple.MenuBarAgent" { self?.barObserver?.ensureAttached() }
                self?.workspaceChanged()
            }
        })
        workspaceObservers.append(center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            Task { @MainActor in
                if let app { self?.runtime.onAppTerminated(app) }
                self?.workspaceChanged()
            }
        })
        workspaceObservers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.visibilityRetryState.reset()
                self.barObserver?.ensureAttached()
                self.workspaceChanged()
            }
        })
    }

    func shutdown() {
        stopping = true
        barObserver?.stop(); barObserver = nil
        workspaceTask?.cancel(); orderingWakeTask?.cancel()
        visibilityRetryTask?.cancel(); visibilityRetryTask = nil
        notificationWakeTask?.cancel(); notificationCaptureTask?.cancel()
        openingTask?.cancel(); openingTask = nil
        scanTask?.cancel(); scanTask = nil
        imageTask?.cancel(); imageTask = nil
        orderingTask?.cancel(); orderingTask = nil
        ruleTask?.cancel(); ruleTask = nil
        for task in metadataTasks.values { task.cancel() }
        metadataTasks.removeAll()
        NativePlacement.releaseInput()
        if let appearanceObserver { DistributedNotificationCenter.default().removeObserver(appearanceObserver) }
        if let activeObserver { NotificationCenter.default.removeObserver(activeObserver) }
        maintenanceTimer?.invalidate(); maintenanceTimer = nil
        for observer in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        workspaceObservers = []
        resumeVisibilityWaiters()
        releaseVisibility()
    }

    // MARK: - Visibility Lease Control & Self-Healing

    @discardableResult
    func beginVisibilityRequest(allowed: Set<String>, systemItems: Set<Int>) -> Int {
        generation += 1
        lastAllowed = allowed
        lastSystemItems = systemItems
        return generation
    }

    /// Publish drawer readiness only after the native service has acknowledged the restriction.
    func acknowledgeVisibility(allowed: Set<String>, systemItems: Set<Int>) {
        acknowledgedAllowed = allowed
        acknowledgedSystemItems = systemItems
        resumeVisibilityWaiters()
        presentationChanged?()
    }

    private func resumeVisibilityWaiter(_ id: UUID) {
        if let waiter = visibilityWaiters.removeValue(forKey: id) {
            waiter.resume()
        }
    }

    private func resumeVisibilityWaiters() {
        let waiters = Array(visibilityWaiters.values)
        visibilityWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func waitForVisibilitySettled(timeoutSeconds: Double = 4.5) async -> Bool {
        if visibilitySettled { return true }
        let deadline = nowProvider() + timeoutSeconds
        while !visibilitySettled && !Task.isCancelled && !stopping && nowProvider() < deadline {
            if isInVisibilityBackoff { return false }
            let waiterID = UUID()
            let slice = max(0.05, min(0.25, deadline - nowProvider()))
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if self.visibilitySettled || self.stopping || self.isInVisibilityBackoff {
                        continuation.resume()
                        return
                    }
                    self.visibilityWaiters[waiterID] = continuation
                    Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .seconds(slice))
                        self?.resumeVisibilityWaiter(waiterID)
                    }
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.resumeVisibilityWaiter(waiterID)
                }
            }
        }
        return visibilitySettled
    }

    func applyVisibility() {
        guard !stopping, initialCaptureComplete, trusted, engineAvailable, !paused else {
            releaseVisibility()
            return
        }
        let now = nowProvider()
        if visibilityRetryState.isInBackoff(now: now) {
            scheduleVisibilityRetry()
            return
        }
        notificationRevealState.pruneExpired(now: now, configuration: configuration)
        let processes = runtime.cachedRunningProcesses()
        var discovered: [String: Set<Int32>] = [:]
        for item in items { discovered[item.bundle, default: []].insert(item.pid) }
        let running = Set(processes.keys)
        let missing = VisibilityPolicy.awaitingDiscovery(running: processes, discovered: discovered, configuration: configuration)
        let notified = activeNotificationBundles
        let pending = Set(preparing.filter { !preparedBundles.contains($0) || $0 == preparationBundle })
            .union(unplaced).union(missing).union(notified)
        let temporary = pending.union(temporaryBundle.map { [$0] } ?? [])
        let systemAllowed = SystemItemPolicy.allowed(configuration: configuration, temporary: temporary)
        let applicationAllowed = VisibilityPolicy.allowed(running: running, configuration: configuration,
            temporary: temporaryBundle, host: host, preparing: pending)

        // Check registration mismatches only when untouched non-Apple membership changes, avoiding idle LaunchServices IPC.
        let untouchedKey = items.compactMap { entry -> String? in
            guard configuration.disposition(for: entry.bundle) == .untouched, !entry.bundle.hasPrefix("com.apple.") else { return nil }
            return "\(entry.bundle):\(entry.pid)"
        }.sorted().joined(separator: "|")
        if untouchedKey != lastRegistrationCheckKey {
            lastRegistrationCheckKey = untouchedKey
            let mismatched = runtime.registrationMismatchApps(for: items, configuration: configuration)
            let nextWarning = mismatched.isEmpty ? nil :
                "\(mismatched.joined(separator: "、")) 未从应用程序目录运行或登记路径不一致，系统可能无法稳定保留其“忽略”状态；建议移至应用程序目录启动。"
            if registrationWarning != nextWarning { registrationWarning = nextWarning }
        }

        guard applicationAllowed != nil || systemAllowed != Set(0..<64) else {
            releaseVisibility()
            return
        }
        let allowed = applicationAllowed ?? running.union([host, "com.apple.MenuBarAgent", "com.apple.controlcenter", "com.apple.systemuiserver"])
        guard allowed != lastAllowed || systemAllowed != lastSystemItems else { return }

        let current = beginVisibilityRequest(allowed: allowed, systemItems: systemAllowed)
        visibilityBackend.activate(bundles: allowed.sorted(), systemItems: systemAllowed.sorted()) { [weak self] newLease, error in
            guard let self else { newLease?.invalidate(); return }
            guard self.generation == current, !self.stopping else { newLease?.invalidate(); return }
            guard let newLease, error == nil else {
                let delay = self.visibilityRetryState.recordFailure(now: self.nowProvider())
                self.releaseVisibility()
                let reason = error?.localizedDescription ?? "系统服务没有响应"
                self.visibilityErrorMessage = "显隐服务暂时异常，已保持图标可见，将在 \(Int(delay)) 秒后自动重试：\(reason)"
                self.message = self.visibilityErrorMessage
                self.scheduleVisibilityRetry()
                return
            }
            self.visibilityRetryState.reset()
            self.visibilityRetryTask?.cancel(); self.visibilityRetryTask = nil
            if self.message == self.visibilityErrorMessage {
                self.message = nil
            }
            self.visibilityErrorMessage = nil
            let old = self.lease
            self.lease = newLease
            old?.invalidate()
            self.acknowledgeVisibility(allowed: allowed, systemItems: systemAllowed)
            self.reconcilePinnedOrder()
            self.scheduleRulePreparation()
        }
    }

    private func scheduleVisibilityRetry() {
        visibilityRetryTask?.cancel()
        let now = nowProvider()
        let delay = max(0.1, visibilityRetryState.retryAfter - now)
        visibilityRetryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, !self.stopping else { return }
            self.visibilityRetryTask = nil
            self.applyVisibility()
        }
    }

    func releaseVisibility() {
        generation += 1
        lease?.invalidate(); lease = nil
        lastAllowed = nil; acknowledgedAllowed = nil
        lastSystemItems = nil; acknowledgedSystemItems = nil
        resumeVisibilityWaiters()
        presentationChanged?()
    }

    // MARK: - Event-Driven Discovery & Maintenance

    func scan(mode: ScanMode = .full) {
        let permission = runtime.isAccessibilityTrusted()
        if trusted != permission {
            trusted = permission
            if !permission {
                barObserver?.stop()
                releaseVisibility()
                if !items.isEmpty { items = [] }
                if !systemItems.isEmpty { systemItems = [] }
                lastItemsSignature = []
            } else {
                barObserver?.ensureAttached()
            }
        }
        guard trusted, !stopping else { return }
        if scanTask != nil {
            if pendingScanMode == nil || mode == .full {
                pendingScanMode = mode
            }
            return
        }
        let revision = workspaceRevision
        scanTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.scanTask = nil
                if let next = self.pendingScanMode, !self.stopping {
                    self.pendingScanMode = nil
                    self.scan(mode: next)
                }
            }
            await self.performScan(mode: mode, revision: revision)
        }
    }

    private func runMaintenanceTick() {
        guard !stopping, !paused else { return }
        let permission = runtime.isAccessibilityTrusted()
        if permission != trusted {
            scan(mode: .full)
            return
        }
        guard trusted else { return }
        barObserver?.ensureAttached()

        if visibilityRetryState.consecutiveFailures > 0 && !visibilityRetryState.isInBackoff(now: nowProvider()) {
            applyVisibility()
        }

        let processes = runtime.cachedRunningProcesses()
        var discovered: [String: Set<Int32>] = [:]
        for item in items { discovered[item.bundle, default: []].insert(item.pid) }
        let awaiting = VisibilityPolicy.awaitingDiscovery(running: processes, discovered: discovered, configuration: configuration)
        let now = Date()
        let dueRetries = unplaced.filter { now >= (unplacedRetryAt[$0] ?? .distantPast) }
        let hiddenThirdParty = hiddenCollectedThirdPartyBundles()

        if !awaiting.isEmpty || !dueRetries.isEmpty {
            scan(mode: .full)
        } else if configuration.revealOnNotification && !hiddenThirdParty.isEmpty {
            scan(mode: .hiddenMaintenance)
        } else if !initialCaptureComplete {
            scan(mode: .full)
        }
    }

    private func hiddenCollectedThirdPartyBundles() -> Set<String> {
        Set(items.compactMap { item in
            guard !SystemItemPolicy.isSystem(item.bundle),
                  configuration.disposition(for: item.bundle) == .collected,
                  isActivelyHiddenByLease(item.bundle) else { return nil }
            return item.bundle
        })
    }

    private func performScan(mode: ScanMode, revision: Int) async {
        let processes: [String: Set<Int32>]
        if mode == .full {
            processes = runtime.syncRunningProcesses()
        } else {
            processes = runtime.cachedRunningProcesses()
        }
        let livePIDs = Set(processes.values.flatMap { $0 })

        let visibleItems: [MenuItem]
        let extrasItems: [MenuItem]

        switch mode {
        case .full:
            visibleItems = await runtime.visibleMenuBarItems(host: host)
            guard !Task.isCancelled, !stopping else { return }
            extrasItems = await runtime.extrasItems(forBundles: nil, host: host)
        case .visibleOnly:
            visibleItems = await runtime.visibleMenuBarItems(host: host)
            guard !Task.isCancelled, !stopping else { return }
            let hiddenBundles = hiddenCollectedThirdPartyBundles()
            extrasItems = hiddenBundles.isEmpty ? [] : await runtime.extrasItems(forBundles: hiddenBundles, host: host)
        case .hiddenMaintenance:
            let hiddenBundles = hiddenCollectedThirdPartyBundles()
            guard !hiddenBundles.isEmpty else { return }
            visibleItems = items.filter { $0.isVisibleOnBar && !hiddenBundles.contains($0.bundle) }
            extrasItems = await runtime.extrasItems(forBundles: hiddenBundles, host: host)
        }

        guard !Task.isCancelled, trusted, !stopping else { return }
        if revision != workspaceRevision && mode == .full {
            pendingScanMode = .full
            return
        }

        // Merge authoritative visible MenuBarAgent snapshot with targeted AXExtrasMenuBar items.
        var mergedByID: [String: MenuItem] = [:]
        var visibleBundles = Set<String>()
        for item in visibleItems {
            mergedByID[item.id] = item
            visibleBundles.insert(item.bundle)
        }
        for item in extrasItems {
            if mergedByID[item.id] != nil { continue }
            // Keep extras items when hidden by our lease, or during discovery before MenuBarAgent renders.
            if isActivelyHiddenByLease(item.bundle) || !visibleBundles.contains(item.bundle) {
                mergedByID[item.id] = item
            }
        }
        // System items hidden by MBAssessmentModeAssertion disappear from MenuBarAgent's AXWindow;
        // retain their last discovered record while actively hidden so they stay in the drawer.
        for previous in items where SystemItemPolicy.isSystem(previous.bundle) && mergedByID[previous.id] == nil {
            if isActivelyHiddenByLease(previous.bundle) && (previous.pid <= 0 || livePIDs.contains(previous.pid)) {
                mergedByID[previous.id] = MenuItem(
                    id: previous.id, bundle: previous.bundle, appName: previous.appName,
                    label: previous.label, icon: previous.icon, element: previous.element,
                    frame: previous.frame, pid: previous.pid, isVisibleOnBar: false
                )
            }
        }

        let merged = Array(mergedByID.values).sorted { $0.id < $1.id }
        let previousPIDByID = Dictionary(items.map { ($0.id, $0.pid) }, uniquingKeysWith: { a, _ in a })
        let newlyCollected = merged.filter {
            previousPIDByID[$0.id] != $0.pid && configuration.disposition(for: $0.bundle) == .collected
        }
        let newBundles = Set(newlyCollected.map(\.bundle))
        if !newBundles.isEmpty {
            preparedBundles.subtract(newBundles)
            unplaced.subtract(newBundles)
            preparing.formUnion(newBundles)
            for bundle in newBundles {
                dispositionRequests[bundle, default: 0] += 1
                unplacedRetryAt.removeValue(forKey: bundle)
                unplacedAttempts.removeValue(forKey: bundle)
                notificationRevealState.clear(bundle)
            }
        }

        let nextSignature = merged.map(\.signature)
        if nextSignature != lastItemsSignature {
            lastItemsSignature = nextSignature
            items = merged
            systemItems = merged.filter { SystemItemPolicy.isSystem($0.bundle) }
        }

        if initialCaptureComplete {
            let now = Date()
            for bundle in Set(merged.map(\.bundle)) where configuration.disposition(for: bundle) == .collected {
                if (!preparedBundles.contains(bundle) || unplaced.contains(bundle)),
                   !preparing.contains(bundle),
                   now >= (unplacedRetryAt[bundle] ?? .distantPast) {
                    preparing.insert(bundle)
                }
            }
        }

        // Restore clean snapshot when unread badge clears back to the default app title.
        var restoredCleanImage = false
        for item in items where configuration.disposition(for: item.bundle) == .collected {
            let idle = item.label.trimmingCharacters(in: .whitespacesAndNewlines) == item.appName
            if idle, let clean = cleanMenuImages[item.id],
               abs((menuImages[item.id]?.width ?? 0) - clean.width) >= 1 {
                menuImages[item.id] = clean
                restoredCleanImage = true
            }
        }
        if restoredCleanImage { imagesDidRefresh?() }

        let snapshots = items.map {
            StatusItemSnapshot(id: $0.id, bundle: $0.bundle, pid: $0.pid,
                               label: $0.label, appName: $0.appName, width: Double($0.frame.width))
        }
        let triggered = notificationRevealState.observe(
            snapshots,
            preparedBundles: preparedBundles,
            now: nowProvider(),
            configuration: configuration
        )

        // Ensure initial capture starts once on startup; never re-capture untouched/pinned items on a loop.
        if !initialCaptureComplete {
            refreshImages()
        }

        // Apply visibility BEFORE starting notification capture so visibilitySettled accurately
        // reflects the newly requested reveal assertion rather than the previous settled lease.
        applyVisibility()

        if !triggered.isEmpty {
            scheduleNotificationExpiration()
            captureNotificationImages(for: triggered)
        }

        if mode == .full {
            reconcilePinnedOrder()
        }
        scheduleRulePreparation()
    }

    private func workspaceChanged() {
        workspaceRevision += 1
        orderingNotBefore = Date().addingTimeInterval(0.8)
        workspaceTask?.cancel()
        workspaceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, let self, !self.stopping else { return }
            self.workspaceTask = nil
            self.scan(mode: .full)
        }
    }

    func syncImagePermissionIfChanged() {
        let previouslyAuthorized = imageAccess
        let current = imageAuthorization()
        if current != imageAccess {
            imageAccess = current
        }
        if !previouslyAuthorized && current {
            initialCaptureComplete = false
            preparedBundles = []
            releaseVisibility()
            refreshImages(force: true)
        }
    }

    // MARK: - Live Authoritative Lookup Helper

    /// Always returns items actually visible in MenuBarAgent's live AXWindow for the given bundle.
    private func liveVisibleItems(_ bundle: String) async -> [MenuItem] {
        let visible = await runtime.visibleMenuBarItems(host: host)
        return visible.filter { $0.bundle == bundle && $0.isVisibleOnBar }
    }

    private func waitForLiveVisibleItems(_ bundle: String, expectedCount: Int = 1, maxRounds: Int = 40) async -> [MenuItem] {
        var found = await liveVisibleItems(bundle)
        for _ in 0..<maxRounds {
            if !found.isEmpty, found.count >= expectedCount,
               found.allSatisfy({ canOpenOriginal($0) }) {
                return found
            }
            guard !Task.isCancelled, !stopping else { return [] }
            try? await Task.sleep(for: .milliseconds(50))
            found = await liveVisibleItems(bundle)
        }
        return found
    }

    // MARK: - Image Capture & Preparation

    private func storeCapturedImages(_ captured: [String: MenuBarImage], for candidates: [MenuItem]) {
        let byID = Dictionary(candidates.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for (id, image) in captured {
            menuImages[id] = image
            if let item = byID[id], item.label.trimmingCharacters(in: .whitespacesAndNewlines) == item.appName {
                cleanMenuImages[id] = image
            }
        }
    }

    func refreshManagedItems() {
        applicationMetadata.removeAll(); applicationMetadataAttempts.removeAll()
        unplacedRetryAt.removeAll(); unplacedAttempts.removeAll()
        visibilityRetryState.reset()
        preparing.formUnion(unplaced); unplaced.removeAll()
        syncImagePermissionIfChanged()
        scan(mode: .full)
        refreshImages(force: true)
        scheduleRulePreparation()
    }

    func requestImageAccess() {
        MenuBarImages.requestAccess()
        syncImagePermissionIfChanged()
        refreshImages(force: true)
    }

    func refreshImages(force: Bool = false) {
        let previouslyAuthorized = imageAccess
        let currentAccess = imageAuthorization()
        if currentAccess != imageAccess { imageAccess = currentAccess }
        if !previouslyAuthorized && imageAccess {
            initialCaptureComplete = false
            preparedBundles = []
            releaseVisibility()
        }
        guard !stopping, trusted, !menuIsActive, imageTask == nil, ruleTask == nil, orderingTask == nil else { return }
        if !imageAccess {
            imageMessage = "收纳和隐藏可正常使用。尚未允许屏幕录制，展开后可点击“允许图标图像…”完成授权，再显示原菜单栏图标。"
            if initialCaptureComplete { return }
        }
        // Only run initial capture or explicit forced refreshes (appearance change / user click).
        guard force || !initialCaptureComplete else { return }
        capturingImages = true
        imageTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.initialCaptureComplete = true
                self.capturingImages = false
                self.imageTask = nil
                self.applyVisibility()
                self.imagesDidRefresh?()
                self.reconcilePinnedOrder()
                self.scheduleRulePreparation()
            }
            do {
                let initialPass = !self.initialCaptureComplete && !self.paused
                let liveVisible = await self.runtime.visibleMenuBarItems(host: self.host)
                if Task.isCancelled { return }
                let collectedCandidates = liveVisible.filter {
                    self.configuration.disposition(for: $0.bundle) == .collected
                }
                if self.imageAccess {
                    // Capture collected items (or sample backdrop brightness via visible items when forcing).
                    let targets = collectedCandidates.isEmpty && force ? Array(liveVisible.prefix(1)) : collectedCandidates
                    if !targets.isEmpty {
                        let captured = try await self.runtime.captureStable(targets, visibleRefresh: self.liveVisibleItems)
                        if Task.isCancelled { return }
                        self.storeCapturedImages(captured, for: targets)
                    }
                }
                if initialPass {
                    let grouped = Dictionary(grouping: collectedCandidates, by: \.bundle)
                    for (bundle, bundleItems) in grouped {
                        let ready = !bundleItems.isEmpty && bundleItems.allSatisfy { self.canOpenOriginal($0) }
                        let hasImages = !self.imageAccess || bundleItems.allSatisfy { self.menuImages[$0.id] != nil }
                        if ready && hasImages {
                            self.preparedBundles.insert(bundle)
                            self.preparing.remove(bundle)
                            self.unplaced.remove(bundle)
                        } else {
                            self.preparing.insert(bundle)
                        }
                    }
                    let snapshots = self.items.map {
                        StatusItemSnapshot(id: $0.id, bundle: $0.bundle, pid: $0.pid,
                                           label: $0.label, appName: $0.appName, width: Double($0.frame.width))
                    }
                    _ = self.notificationRevealState.observe(
                        snapshots,
                        preparedBundles: self.preparedBundles,
                        now: self.nowProvider(),
                        configuration: self.configuration
                    )
                }
                guard self.imageAccess else { return }
                self.imageMessage = self.collected.contains(where: { self.menuImages[$0.id] == nil })
                    ? "部分图标尚无图像。可点击刷新图标重试，刷新不会影响常显区域。" : nil
            } catch {
                self.imageMessage = "无法读取菜单栏图像：\(error.localizedDescription)"
            }
        }
    }

    private func scheduleRulePreparation() {
        guard initialCaptureComplete, ruleTask == nil, orderingTask == nil, imageTask == nil,
              !preparing.isEmpty, !stopping, !paused, trusted else { return }
        ruleTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.preparationBundle = nil
                self.ruleTask = nil
                if self.imageAccess && self.collected.allSatisfy({ self.menuImages[$0.id] != nil }) {
                    self.imageMessage = nil
                }
                self.applyVisibility()
                self.presentationChanged?()
                self.reconcilePinnedOrder()
            }
            try? await Task.sleep(for: .milliseconds(160))
            for _ in 0..<80 {
                if self.ownMenusTracking == 0 && !self.menuIsActive && !self.capturingImages && self.visibilitySettled { break }
                if Task.isCancelled || self.stopping { return }
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard !Task.isCancelled, !self.stopping, self.ownMenusTracking == 0,
                  !self.menuIsActive, !self.capturingImages else { return }
            guard await self.waitForVisibilitySettled() else { return }

            while let id = self.preparing.sorted().first {
                guard !Task.isCancelled, !self.paused, !self.stopping else { return }
                guard self.configuration.disposition(for: id) == .collected else {
                    self.preparing.remove(id)
                    continue
                }
                let request = self.dispositionRequests[id] ?? 0
                self.preparationBundle = id
                self.applyVisibility()
                guard await self.waitForVisibilitySettled(), !Task.isCancelled else { return }

                // Wait until the item actually appears in MenuBarAgent's live AXWindow
                // rather than accepting stale AXExtrasMenuBar coordinates.
                let expected = max(1, self.items.filter { $0.bundle == id }.count)
                let liveItems = await self.waitForLiveVisibleItems(id, expectedCount: expected, maxRounds: 36)
                guard !Task.isCancelled, !self.stopping else { return }

                if !liveItems.isEmpty {
                    let refreshedIDs = Set(liveItems.map(\.id))
                    let updated = self.items.filter { !refreshedIDs.contains($0.id) } + liveItems
                    self.lastItemsSignature = updated.map(\.signature)
                    self.items = updated
                    self.systemItems = updated.filter { SystemItemPolicy.isSystem($0.bundle) }
                }

                let ready = !liveItems.isEmpty && liveItems.allSatisfy { self.canOpenOriginal($0) }
                var imagesReady = !self.imageAccess
                if ready, self.imageAccess,
                   let captured = try? await self.runtime.captureStable(liveItems, visibleRefresh: self.liveVisibleItems) {
                    self.storeCapturedImages(captured, for: liveItems)
                    imagesReady = liveItems.allSatisfy { captured[$0.id] != nil || self.menuImages[$0.id] != nil }
                }
                guard !Task.isCancelled, !self.stopping else { return }
                guard request == (self.dispositionRequests[id] ?? 0) else { continue }

                if ready && imagesReady {
                    self.preparedBundles.insert(id)
                    self.unplaced.remove(id)
                    self.unplacedRetryAt.removeValue(forKey: id)
                    self.unplacedAttempts.removeValue(forKey: id)
                    let snapshots = self.items.map {
                        StatusItemSnapshot(id: $0.id, bundle: $0.bundle, pid: $0.pid,
                                           label: $0.label, appName: $0.appName, width: Double($0.frame.width))
                    }
                    _ = self.notificationRevealState.observe(
                        snapshots,
                        preparedBundles: self.preparedBundles,
                        now: self.nowProvider(),
                        configuration: self.configuration
                    )
                } else {
                    if ready { self.preparedBundles.insert(id) }
                    let attempts = (self.unplacedAttempts[id] ?? 0) + 1
                    self.unplacedAttempts[id] = attempts
                    self.unplacedRetryAt[id] = Date().addingTimeInterval(min(30, Double(attempts) * 3))
                    self.unplaced.insert(id)
                    let name = liveItems.first?.appName ?? self.items.first(where: { $0.bundle == id })?.appName ?? id
                    self.rulePreparationMessage = !imagesReady
                        ? "\(name) 的图标图像尚未读取，暂时保留原生显示，稍后会自动重试。"
                        : "\(name) 尚未完成收纳准备，暂时保留原生显示，稍后会自动重试。"
                    self.message = self.rulePreparationMessage
                }
                self.preparing.remove(id)
            }
            if self.unplaced.isEmpty, self.message == self.rulePreparationMessage {
                self.message = nil
                self.rulePreparationMessage = nil
            }
        }
    }

    // MARK: - Notification Reveal Coordination

    private func scheduleNotificationExpiration() {
        notificationWakeTask?.cancel()
        let now = nowProvider()
        guard let next = notificationRevealState.nextExpiration(after: now) else {
            notificationWakeTask = nil
            return
        }
        let delay = max(0.05, next - now + 0.05)
        notificationWakeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, !self.stopping else { return }
            self.notificationWakeTask = nil
            self.notificationRevealState.pruneExpired(now: self.nowProvider(), configuration: self.configuration)
            self.applyVisibility()
            self.presentationChanged?()
            self.scheduleNotificationExpiration()
        }
    }

    private func captureNotificationImages(for bundles: Set<String>) {
        guard imageAccess, !bundles.isEmpty else { return }
        notificationCaptureTask?.cancel()
        notificationCaptureTask = Task { [weak self] in
            guard let self else { return }
            defer { self.notificationCaptureTask = nil }
            guard await self.waitForVisibilitySettled(), !Task.isCancelled, !self.stopping else { return }
            for _ in 0..<40 {
                if !self.capturingImages && !self.preparingRules { break }
                if Task.isCancelled || self.stopping { return }
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard !Task.isCancelled, self.imageAccess else { return }
            var candidates: [MenuItem] = []
            for bundle in bundles.sorted() where self.activeNotificationBundles.contains(bundle) {
                let live = await self.waitForLiveVisibleItems(bundle, expectedCount: 1, maxRounds: 24)
                candidates += live
            }
            guard !Task.isCancelled, !candidates.isEmpty,
                  let captured = try? await self.runtime.captureStable(candidates, visibleRefresh: self.liveVisibleItems),
                  !Task.isCancelled else { return }
            self.storeCapturedImages(captured, for: candidates)
            self.imagesDidRefresh?()
        }
    }

    // MARK: - Configuration & Rules Mutation

    func update(_ change: (inout Configuration) -> Void) {
        var next = configuration
        change(&next); next.normalize()
        do { try store.save(next) }
        catch { message = "无法保存设置：\(error.localizedDescription)"; return }
        let anchor = nativeBarAnchor?()
        let previousPlan = anchor.map { nativeOrderingPlan(anchor: $0) }
        if let orderingTask { orderingTask.cancel(); NativePlacement.releaseInput() }
        if openingTask != nil { openingTask?.cancel(); NativePointer.cancel() }
        configuration = next
        if menuIsActive { finishMenu() }
        if let anchor, let previousPlan, orderingTask == nil, orderingMessage == nil,
           nativeOrderingPlan(anchor: anchor).preservesOrder(of: previousPlan),
           checkedOrder == previousPlan.signature(revision: orderRevision) {
            let nextPlan = nativeOrderingPlan(anchor: anchor)
            checkedOrder = nextPlan.signature(revision: orderRevision)
            checkedManagedOrder = nextPlan.managedSignature(revision: orderRevision)
        } else {
            orderRevision += 1
            checkedOrder = ""
            checkedManagedOrder = ""
        }
        visibilityRetryState.reset()
        visibilityRetryTask?.cancel(); visibilityRetryTask = nil
        notificationRevealState.pruneExpired(now: nowProvider(), configuration: configuration)
        scheduleNotificationExpiration()
        applyVisibility()
        presentationChanged?()
        if !initialCaptureComplete { refreshImages() }
        reconcilePinnedOrder()
    }

    func setDrawerBackgroundDensity(_ value: Double) {
        var next = configuration
        next.drawerBackgroundDensity = DrawerBackground.normalized(value)
        guard next != configuration else { return }
        do { try store.save(next) }
        catch { message = "无法保存设置：\(error.localizedDescription)"; return }
        configuration = next
        presentationChanged?()
    }

    func setSide(_ bundle: String, _ side: ItemSide) {
        update { $0.sides[bundle] = side }
    }

    func setPlacement(_ id: String, _ placement: ItemPlacement) {
        changeRule(id) { $0.setPlacement(placement, for: id) }
    }

    func setItemDisplay(_ id: String, _ display: ItemDisplay) {
        changeRule(id) { $0.setDisplay(display, for: id) }
    }

    func setDisposition(_ id: String, _ mode: ItemDisposition) {
        changeRule(id) { value in
            if mode == .untouched { value.setPlacement(.ignored, for: id) }
            else { value.ignored[id] = false; value.dispositions[id] = mode }
        }
    }

    func setSystemManagement(_ enabled: Bool) {
        let affected = items.filter { SystemItemPolicy.isManageable($0.bundle) }
        if enabled {
            for item in affected where configuration.placement(for: item.bundle) != .ignored && configuration.storedDisposition(for: item.bundle) == .collected {
                preparing.insert(item.bundle)
            }
        } else {
            ruleTask?.cancel(); NativePlacement.releaseInput()
            preparing = preparing.filter { !SystemItemPolicy.isSystem($0) }
            unplaced = unplaced.filter { !SystemItemPolicy.isSystem($0) }
        }
        update { $0.manageSystemIcons = enabled }
        scheduleRulePreparation()
    }

    private func changeRule(_ id: String, _ change: (inout Configuration) -> Void) {
        guard id != host, !id.hasPrefix("com.apple.") || SystemItemPolicy.isManageable(id) else { return }
        let before = configuration.disposition(for: id)
        var next = configuration; change(&next)
        let after = next.disposition(for: id)
        dispositionRequests[id, default: 0] += 1
        if after == .collected && (before == .untouched || before == .pinned) {
            preparedBundles.remove(id)
            unplaced.remove(id); unplacedRetryAt.removeValue(forKey: id); unplacedAttempts.removeValue(forKey: id)
            preparing.insert(id)
        }
        if after != .collected {
            preparing.remove(id); unplaced.remove(id)
            unplacedRetryAt.removeValue(forKey: id); unplacedAttempts.removeValue(forKey: id)
            notificationRevealState.clear(id)
        }
        update { $0 = next }
        scheduleRulePreparation()
    }

    func canMove(_ bundle: String, direction: Int) -> Bool {
        let ids = applications.map(\.id).filter { configuration.disposition(for: $0) != .untouched && configuration.side(for: $0) == configuration.side(for: bundle) }
        guard let index = ids.firstIndex(of: bundle) else { return false }
        return ids.indices.contains(index + direction)
    }

    func move(_ bundle: String, direction: Int) {
        let ids = applications.map(\.id).filter { configuration.disposition(for: $0) != .untouched && configuration.side(for: $0) == configuration.side(for: bundle) }
        guard let current = ids.firstIndex(of: bundle), ids.indices.contains(current + direction) else { return }
        var result = applications.map(\.id)
        guard let from = result.firstIndex(of: bundle), let to = result.firstIndex(of: ids[current + direction]) else { return }
        result.swapAt(from, to)
        update { $0.order = result }
    }

    func setExpanded(_ value: Bool) {
        guard expanded != value else { return }
        expanded = value
    }

    func setPaused(_ value: Bool) {
        paused = value
        if value {
            openingTask?.cancel(); finishMenu()
            orderingTask?.cancel(); imageTask?.cancel(); ruleTask?.cancel()
            visibilityRetryTask?.cancel(); visibilityRetryTask = nil
            notificationWakeTask?.cancel(); notificationCaptureTask?.cancel()
            NativePlacement.releaseInput()
            checkedOrder = ""; checkedManagedOrder = ""
            releaseVisibility()
        } else {
            visibilityRetryState.reset()
            initialCaptureComplete = false
            preparedBundles = []
            refreshImages(force: true)
        }
    }

    func requestAccess() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        trusted = AXIsProcessTrustedWithOptions(options)
        if !trusted, let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    func setLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            launchAtLogin = SMAppService.mainApp.status == .enabled
        } catch { message = "开机启动设置失败：\(error.localizedDescription)" }
    }

    // MARK: - Pinned Native Ordering

    func nativeOrderingPlan(anchor: CGRect, using configuration: Configuration? = nil) -> NativeOrderingPlan {
        let configuration = configuration ?? self.configuration
        let ignored = items.filter {
            $0.bundle != host && $0.isVisibleOnBar &&
            configuration.disposition(for: $0.bundle) == .untouched &&
            $0.frame.width > 1 && $0.frame.height > 1 &&
            abs($0.frame.midY - anchor.midY) < max($0.frame.height, anchor.height)
        }.sorted { $0.frame.minX == $1.frame.minX ? $0.id < $1.id : $0.frame.minX < $1.frame.minX }
        let pins = pinned(using: configuration).filter(\.isVisibleOnBar)
        return NativeOrderingPlan(left: pins.filter { configuration.side(for: $0.bundle) == .left },
            right: pins.filter { configuration.side(for: $0.bundle) == .right } + ignored,
            preservedIDs: Set(ignored.map(\.id)))
    }

    func reconcilePinnedOrder(explicit: Bool = false) {
        guard !stopping, !paused, trusted, visibilitySettled, !capturingImages, !menuIsActive,
              ownMenusTracking == 0, NSEvent.pressedMouseButtons == 0,
              !preparingRules, orderingTask == nil, let anchor = nativeBarAnchor?() else { return }
        guard explicit || Date() >= orderingNotBefore else { wakeOrderingAfterSettling(); return }
        let plan = nativeOrderingPlan(anchor: anchor), revision = orderRevision
        // Only run automatic native ordering when managed pinned membership/order actually changed
        // or the user explicitly asked to reorganize. Unrelated ignored app launches never hijack the cursor.
        guard explicit || plan.hasManagedPins else { return }
        let managedSig = plan.managedSignature(revision: revision)
        let fullSig = plan.signature(revision: revision)
        if !explicit && managedSig == checkedManagedOrder { return }
        if explicit && fullSig == checkedOrder { return }
        checkedOrder = fullSig
        checkedManagedOrder = managedSig
        orderingVerified = false
        let selected = plan.items

        orderingTask = Task { [weak self] in
            guard let self else { return }
            defer { self.orderingTask = nil; self.scheduleRulePreparation() }
            let boundary = plan.right
            if boundary.contains(where: { $0.frame.minX < anchor.maxX - 1 }) {
                let moved = await NativePlacement.moveEntry(before: Set(boundary.map(\.bundle)),
                    anchor: { self.nativeBarAnchor?() }, scan: self.liveVisibleItems)
                guard !Task.isCancelled else { return }
                guard moved else {
                    self.orderingMessage = "Bar 入口尚未移动到忽略项目左侧。请关闭菜单后点击“重新整理菜单栏顺序”重试。"
                    self.presentationChanged?()
                    return
                }
            }
            var failures = Set<String>()
            failures.formUnion(await NativePlacement.order(plan.left, side: .left,
                anchor: { self.nativeBarAnchor?() }, scan: self.liveVisibleItems))
            guard !Task.isCancelled else { return }
            failures.formUnion(await NativePlacement.order(plan.right, side: .right, preservedIDs: plan.preservedIDs,
                anchor: { self.nativeBarAnchor?() }, scan: self.liveVisibleItems))
            guard !Task.isCancelled else { return }
            let liveAll = await self.runtime.visibleMenuBarItems(host: self.host)
            let liveIDs = Set(liveAll.map(\.id))
            let updated = self.items.filter { !liveIDs.contains($0.id) } + liveAll
            self.lastItemsSignature = updated.map(\.signature)
            self.items = updated
            self.systemItems = updated.filter { SystemItemPolicy.isSystem($0.bundle) }
            guard revision == self.orderRevision else {
                self.checkedOrder = ""; self.checkedManagedOrder = ""
                DispatchQueue.main.async { self.reconcilePinnedOrder() }
                return
            }
            self.orderingVerified = failures.isEmpty && !selected.isEmpty
            let failedNames = Set(selected.filter { failures.contains($0.bundle) }.map(\.appName)).sorted().joined(separator: "、")
            self.orderingMessage = failures.isEmpty ? nil : "尚未整理：\(failedNames)。请关闭菜单后点击“重新整理菜单栏顺序”重试；忽略及系统固定入口不被拖动。"
            self.presentationChanged?()
        }
    }

    func retryPinnedOrder() {
        orderRevision += 1
        checkedOrder = ""
        checkedManagedOrder = ""
        reconcilePinnedOrder(explicit: true)
    }

    private func wakeOrderingAfterSettling() {
        orderingWakeTask?.cancel()
        let delay = max(0, orderingNotBefore.timeIntervalSinceNow)
        orderingWakeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, !self.stopping else { return }
            self.orderingWakeTask = nil
            self.reconcilePinnedOrder()
        }
    }

    // MARK: - Drawer Item Activation

    func open(_ item: MenuItem, right: Bool = false) {
        guard trusted, !paused, !stopping else { return }
        // Clicking the same item while already opening is a bounce; clicking a different item switches immediately.
        if openingTask != nil {
            if openingItemID == item.id { return }
            openingTask?.cancel()
            openingTask = nil
            openingItemID = nil
            NativePointer.cancel()
        }
        if let active = menuItem {
            finishMenu()
            if active.id == item.id { return }
        }
        // User click always takes priority over background native ordering.
        if let orderingTask {
            orderingTask.cancel()
            NativePlacement.releaseInput()
        }
        let token = UUID()
        openingToken = token
        openingItemID = item.id
        openingTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.openingToken == token {
                    self.openingTask = nil
                    self.openingItemID = nil
                }
            }
            for _ in 0..<60 {
                if !self.capturingImages && !self.preparingRules && !self.orderingItems { break }
                if Task.isCancelled || self.stopping || self.openingToken != token { return }
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard !Task.isCancelled, !self.stopping, self.openingToken == token else { return }
            guard !self.capturingImages, !self.preparingRules, !self.orderingItems,
                  self.preparedBundles.contains(item.bundle) else {
                self.message = "\(item.appName) 尚未完成收纳准备，暂时保留原生显示。请点击刷新图标后重试。"
                self.unplaced.insert(item.bundle)
                self.applyVisibility()
                return
            }
            self.beforeOpeningItem?()
            self.menuItem = item; self.menuSeen = false
            self.temporaryBundle = item.bundle
            self.applyVisibility()
            let settled = await self.waitForVisibilitySettled()
            guard !Task.isCancelled, !self.stopping, self.openingToken == token else { return }
            guard settled else { self.finishMenu(); return }

            // Wait for the icon to ACTUALLY appear on screen in MenuBarAgent's live AXWindow.
            var liveMatch: MenuItem?
            for _ in 0..<40 {
                let visible = await self.liveVisibleItems(item.bundle)
                guard !Task.isCancelled, !self.stopping, self.openingToken == token else { return }
                if let candidate = visible.first(where: { $0.id == item.id }) ?? (visible.count == 1 ? visible.first : nil),
                   self.canOpenOriginal(candidate) {
                    liveMatch = candidate
                    break
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard !Task.isCancelled, !self.stopping, self.openingToken == token else { return }
            guard let fresh = liveMatch else {
                self.message = "\(item.appName) 的原生图标尚未恢复到安全位置，请刷新图标后重试。"
                self.finishMenu(); return
            }

            self.menuItem = fresh; self.menuStarted = Date()
            let pids = self.runtime.familyPIDs(for: fresh)
            let baseline = self.runtime.presentationSnapshot(pids: pids)
            let foreground = self.runtime.frontmostApplication()?.pid
            let beforeState = await self.runtime.itemStateToken(fresh)
            guard !Task.isCancelled, !self.stopping, self.openingToken == token else { return }
            self.menuPresentation = baseline

            let axError = await self.runtime.press(fresh, right: right)
            guard !Task.isCancelled, !self.stopping, self.openingToken == token else { return }
            var responded = await self.waitForPresentation(fresh, familyPIDs: pids, baseline: baseline,
                                                           foreground: foreground, beforeState: beforeState)
            if !responded, !Task.isCancelled, !self.stopping, self.openingToken == token {
                // Re-query MenuBarAgent for the latest verified on-screen center before physical click fallback.
                let refreshed = await self.liveVisibleItems(item.bundle)
                if let original = refreshed.first(where: { $0.id == fresh.id }) ?? (refreshed.count == 1 ? refreshed.first : nil),
                   self.canOpenOriginal(original) {
                    let clicked = await self.runtime.clickNative(at: CGPoint(x: original.frame.midX, y: original.frame.midY), right: right)
                    if clicked {
                        responded = await self.waitForPresentation(original, familyPIDs: pids, baseline: baseline,
                                                                   foreground: foreground, beforeState: beforeState)
                    }
                }
            }
            guard !Task.isCancelled, !self.stopping, self.openingToken == token else { return }
            self.logger.notice("Menu action bundle=\(fresh.bundle, privacy: .public) AX=\(axError.rawValue) responded=\(responded)")
            if responded {
                self.menuSeen = true
            } else {
                self.message = "未能打开 \(item.appName) 的菜单。请点击刷新图标后重试。"
                self.finishMenu()
            }
        }
    }

    func frontmostAppMenuMaxX(on displayBounds: CGRect) -> CGFloat? {
        runtime.frontmostAppMenuMaxX(on: displayBounds)
    }

    private func canOpenOriginal(_ item: MenuItem) -> Bool {
        guard item.isVisibleOnBar, let anchor = nativeBarAnchor?() else { return false }
        return StableMenuBar.canInteract(originals: [item.frame], anchor: anchor, displays: runtime.displayFrames())
    }

    private func waitForPresentation(_ item: MenuItem, familyPIDs: Set<pid_t>,
                                     baseline: MenuPresentation, foreground: pid_t?,
                                     beforeState: String) async -> Bool {
        for _ in 0..<5 {
            guard !Task.isCancelled, !stopping else { return false }
            if await runtime.hasOpenMenu(item) { return true }
            if runtime.presentationSnapshot(pids: familyPIDs).hasNewPresentation(comparedTo: baseline) { return true }
            if let front = runtime.frontmostApplication(), front.pid != foreground {
                if familyPIDs.contains(front.pid) { return true }
                if let frontBundle = front.bundleID, item.bundle.hasPrefix(frontBundle + ".") { return true }
            }
            let currentState = await runtime.itemStateToken(item)
            if !beforeState.isEmpty && currentState != beforeState { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    func pollMenu(pointerInBar: Bool) {
        guard let item = menuItem, openingTask == nil else { return }
        let pids = runtime.familyPIDs(for: item)
        let presented = menuPresentation.map {
            runtime.presentationSnapshot(pids: pids).hasNewTransientPresentation(comparedTo: $0)
        } == true
        menuSeen = menuSeen || presented
        if !presented && (menuSeen || (Date().timeIntervalSince(menuStarted) > 2 && !pointerInBar)) {
            finishMenu()
        }
    }

    func pollExternalMenus() {
        guard trusted, !checkingExternalMenu, menuItem == nil else { return }
        checkingExternalMenu = true
        let candidates = collected.filter(\.isVisibleOnBar)
        guard !candidates.isEmpty else {
            checkingExternalMenu = false
            externalMenuOpen = false
            return
        }
        Task { [weak self] in
            guard let self else { return }
            var open = false
            for candidate in candidates {
                if await self.runtime.hasOpenMenu(candidate) { open = true; break }
            }
            self.checkingExternalMenu = false
            self.externalMenuOpen = open
        }
    }

    private func finishMenu() {
        menuItem = nil
        temporaryBundle = nil
        menuPresentation = nil
        applyVisibility()
        presentationChanged?()
    }
}
