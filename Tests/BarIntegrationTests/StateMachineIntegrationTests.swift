import AppKit
import ApplicationServices
import Testing
import BarCore
@preconcurrency @testable import Bar

private final class FakeLease: VisibilityLeaseHandle, @unchecked Sendable {
    var invalidated = false
    var onInvalidate: (() -> Void)?
    func invalidate() {
        guard !invalidated else { return }
        invalidated = true
        onInvalidate?()
    }
}

@MainActor
private final class FakeVisibilityBackend: VisibilityServiceBackend {
    var isAvailable = true
    var nextErrors: [Error?] = []
    var activationDelayMs: UInt64 = 10
    private(set) var requests: [(bundles: Set<String>, systemItems: Set<Int>)] = []
    private(set) var leases: [FakeLease] = []
    var onActivated: ((Set<String>, Set<Int>) -> Void)?
    var onReleased: (() -> Void)?

    func activate(bundles: [String], systemItems: [Int],
                  completion: @escaping @MainActor @Sendable (VisibilityLeaseHandle?, Error?) -> Void) {
        let bundleSet = Set(bundles)
        let systemSet = Set(systemItems)
        requests.append((bundleSet, systemSet))
        let error = nextErrors.isEmpty ? nil : nextErrors.removeFirst()
        let delay = activationDelayMs
        Task { @MainActor [weak self] in
            if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
            guard let self else { return }
            if let error {
                completion(nil, error)
            } else {
                let lease = FakeLease()
                lease.onInvalidate = { [weak self] in
                    Task { @MainActor in
                        guard let self else { return }
                        if self.leases.allSatisfy(\.invalidated) {
                            self.onReleased?()
                        }
                    }
                }
                self.leases.append(lease)
                self.onActivated?(bundleSet, systemSet)
                completion(lease, nil)
            }
        }
    }
}

@MainActor
private final class FakeRuntimeBackend: MenuBarRuntimeBackend {
    var running: [String: Set<Int32>] = [:]
    var visibleItems: [MenuItem] = []
    var extras: [MenuItem] = []
    var mismatchedApps: [String] = []
    var stateTokens: [String: String] = [:]
    var pressResults: [String: AXError] = [:]
    var onPress: ((MenuItem, Bool) -> Void)?
    var onNativeClick: ((CGPoint, Bool) -> Bool)?
    var openMenuIDs = Set<String>()
    var windowInfo: [[String: Any]] = []
    var displays: [CGRect] = [CGRect(x: 0, y: 0, width: 1728, height: 1117)]
    var trusted = true
    var frontmost: (pid: pid_t, bundleID: String?)?
    var capturedRequests: [[String]] = []
    var clickedPoints: [CGPoint] = []
    var pressedIDs: [String] = []
    var captureGenerator: ((MenuItem) -> MenuBarImage)?

    func syncRunningProcesses() -> [String: Set<Int32>] { running }
    func cachedRunningProcesses() -> [String: Set<Int32>] { running }
    func visibleMenuBarItems(host: String) async -> [MenuItem] { visibleItems }
    func extrasItems(forBundles bundles: Set<String>?, host: String) async -> [MenuItem] {
        guard let bundles else { return extras }
        return extras.filter { bundles.contains($0.bundle) }
    }
    func familyPIDs(for item: MenuItem) -> Set<pid_t> { [item.pid] }
    func captureStable(_ items: [MenuItem], visibleRefresh: @escaping (String) async -> [MenuItem]) async throws -> [String: MenuBarImage] {
        capturedRequests.append(items.map(\.id))
        var result: [String: MenuBarImage] = [:]
        for item in items {
            let live = await visibleRefresh(item.bundle).first { $0.id == item.id && $0.isVisibleOnBar }
            guard let live else { continue }
            result[item.id] = captureGenerator?(live) ?? MenuBarImage(
                image: NSImage(size: live.frame.size), dark: true, width: live.frame.width
            )
        }
        return result
    }
    func press(_ item: MenuItem, right: Bool) async -> AXError {
        pressedIDs.append(item.id)
        onPress?(item, right)
        return pressResults[item.id] ?? .success
    }
    func itemStateToken(_ item: MenuItem) async -> String {
        stateTokens[item.id] ?? item.label
    }
    func hasOpenMenu(_ item: MenuItem) async -> Bool {
        openMenuIDs.contains(item.id)
    }
    func clickNative(at point: CGPoint, right: Bool) async -> Bool {
        clickedPoints.append(point)
        return onNativeClick?(point, right) ?? true
    }
    func presentationSnapshot(pids: Set<pid_t>) -> MenuPresentation {
        MenuPresentation(windowInfo: windowInfo, pids: pids)
    }
    func displayFrames() -> [CGRect] { displays }
    func isAccessibilityTrusted() -> Bool { trusted }
    func frontmostApplication() -> (pid: pid_t, bundleID: String?)? { frontmost }
    func frontmostAppMenuMaxX(on displayBounds: CGRect) -> CGFloat? { nil }
    func registrationMismatchApps(for items: [MenuItem], configuration: Configuration) -> [String] { mismatchedApps }
    func onAppLaunched(_ app: NSRunningApplication) {}
    func onAppTerminated(_ app: NSRunningApplication) {}
}

private func makeItem(id: String, bundle: String, pid: pid_t, frame: CGRect, label: String? = nil,
                      appName: String? = nil, visible: Bool = true) -> MenuItem {
    MenuItem(id: id, bundle: bundle, appName: appName ?? bundle, label: label ?? appName ?? bundle,
             icon: NSImage(), element: AXUIElementCreateApplication(pid), frame: frame, pid: pid,
             isVisibleOnBar: visible)
}

@Suite("Coordinator state machine and live MenuBarAgent verification")
struct StateMachineIntegrationTests {
    @Test @MainActor func openWaitsForLiveMenuBarAgentCoordinateInsteadOfClickingStaleExtrasFrame() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ConfigurationStore(url: directory.appendingPathComponent("settings.json"))
        var config = Configuration()
        config.setPlacement(.left, for: "app.chat")
        config.setDisplay(.hidden, for: "app.chat")
        try store.save(config)

        let visibility = FakeVisibilityBackend()
        let runtime = FakeRuntimeBackend()
        let anchor = CGRect(x: 1200, y: 4, width: 24, height: 24)
        let liveFrame = CGRect(x: 1120, y: 4, width: 32, height: 24)
        let staleFrame = CGRect(x: 1458, y: 4, width: 32, height: 24)

        runtime.running = ["app.chat": [101], "app.keep": [202]]
        let initialChat = makeItem(id: "app.chat#0", bundle: "app.chat", pid: 101, frame: liveFrame, visible: true)
        runtime.visibleItems = [initialChat]
        runtime.extras = [makeItem(id: "app.chat#0", bundle: "app.chat", pid: 101, frame: staleFrame, visible: false)]

        visibility.onActivated = { allowed, _ in
            if allowed.contains("app.chat") {
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(120))
                    runtime.visibleItems = [makeItem(id: "app.chat#0", bundle: "app.chat", pid: 101, frame: liveFrame, visible: true)]
                }
            } else {
                runtime.visibleItems = []
            }
        }
        visibility.onReleased = {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(120))
                runtime.visibleItems = [makeItem(id: "app.chat#0", bundle: "app.chat", pid: 101, frame: liveFrame, visible: true)]
            }
        }

        // AXPress reports success without opening a window; physical fallback opens a popup window.
        runtime.onNativeClick = { point, _ in
            runtime.windowInfo = [[
                kCGWindowOwnerPID as String: pid_t(101),
                kCGWindowNumber as String: CGWindowID(777),
                kCGWindowLayer as String: 101,
                kCGWindowBounds as String: CGRect(x: point.x, y: 34, width: 200, height: 220).dictionaryRepresentation
            ]]
            return true
        }

        let model = AppModel(store: store, imageAuthorization: { true }, visibilityBackend: visibility, runtime: runtime)
        model.nativeBarAnchor = { anchor }
        defer { model.shutdown() }

        model.scan(mode: .full)
        for _ in 0..<60 where !model.isHiddenForDrawer("app.chat") {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(model.isHiddenForDrawer("app.chat"))
        #expect(runtime.visibleItems.isEmpty)

        // Click the collected item in the drawer.
        let collectedItem = try #require(model.items.first { $0.bundle == "app.chat" })
        model.open(collectedItem)
        for _ in 0..<80 where runtime.clickedPoints.isEmpty {
            try await Task.sleep(for: .milliseconds(25))
        }
        let clicked = try #require(runtime.clickedPoints.first)
        // Must hit the live MenuBarAgent center (1136, 16), never the stale AXExtrasMenuBar center (1474, 16).
        #expect(abs(clicked.x - liveFrame.midX) < 1)
        #expect(abs(clicked.x - staleFrame.midX) > 100)
    }

    @Test @MainActor func transientVisibilityFailureRecoversAutomaticallyAfterBackoff() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ConfigurationStore(url: directory.appendingPathComponent("settings.json"))
        var config = Configuration()
        config.setPlacement(.left, for: "app.mail")
        config.setDisplay(.hidden, for: "app.mail")
        try store.save(config)

        let visibility = FakeVisibilityBackend()
        visibility.nextErrors = [NSError(domain: "Bar.Visibility", code: 3, userInfo: [NSLocalizedDescriptionKey: "超时"])]
        let runtime = FakeRuntimeBackend()
        runtime.running = ["app.mail": [301], "app.keep": [302]]
        runtime.visibleItems = [makeItem(id: "app.mail#0", bundle: "app.mail", pid: 301, frame: CGRect(x: 1100, y: 4, width: 24, height: 24), visible: true)]

        var clock: Double = 100
        let model = AppModel(store: store, imageAuthorization: { false }, visibilityBackend: visibility, runtime: runtime, nowProvider: { clock })
        model.nativeBarAnchor = { CGRect(x: 1200, y: 4, width: 24, height: 24) }
        defer { model.shutdown() }

        model.scan(mode: .full)
        for _ in 0..<60 where !model.isInVisibilityBackoff {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(model.isInVisibilityBackoff)
        #expect(model.message != nil)
        #expect(!model.isHiddenForDrawer("app.mail"))

        // Advance logical clock past the 3s backoff and trigger retry.
        clock += 4
        model.applyVisibility()
        for _ in 0..<60 where !model.isHiddenForDrawer("app.mail") {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!model.isInVisibilityBackoff)
        #expect(model.isHiddenForDrawer("app.mail"))
        #expect(model.message == nil)
    }

    @Test @MainActor func unregisteredIgnoredAppShowsWarningWithoutBreakingCollectedItems() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ConfigurationStore(url: directory.appendingPathComponent("settings.json"))
        var config = Configuration()
        config.setPlacement(.left, for: "app.collected")
        config.setDisplay(.hidden, for: "app.collected")
        try store.save(config)

        let visibility = FakeVisibilityBackend()
        let runtime = FakeRuntimeBackend()
        runtime.running = ["app.collected": [401], "app.dev.ignored": [402]]
        runtime.visibleItems = [
            makeItem(id: "app.collected#0", bundle: "app.collected", pid: 401, frame: CGRect(x: 1100, y: 4, width: 24, height: 24), visible: true),
            makeItem(id: "app.dev.ignored#0", bundle: "app.dev.ignored", pid: 402, frame: CGRect(x: 1300, y: 4, width: 24, height: 24), appName: "DevTool", visible: true)
        ]
        runtime.mismatchedApps = ["DevTool"]

        let model = AppModel(store: store, imageAuthorization: { false }, visibilityBackend: visibility, runtime: runtime)
        model.nativeBarAnchor = { CGRect(x: 1200, y: 4, width: 24, height: 24) }
        defer { model.shutdown() }

        model.scan(mode: .full)
        for _ in 0..<60 where !model.isHiddenForDrawer("app.collected") {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(model.isHiddenForDrawer("app.collected"))
        #expect(model.registrationWarning?.contains("DevTool") == true)
    }

    @Test @MainActor func toggleStatusItemStateChangeAvoidsRedundantPhysicalDoubleClick() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ConfigurationStore(url: directory.appendingPathComponent("settings.json"))
        var config = Configuration()
        config.setPlacement(.left, for: "app.toggle")
        config.setDisplay(.hidden, for: "app.toggle")
        try store.save(config)

        let visibility = FakeVisibilityBackend()
        let runtime = FakeRuntimeBackend()
        let frame = CGRect(x: 1120, y: 4, width: 24, height: 24)
        runtime.running = ["app.toggle": [501], "app.keep": [502]]
        runtime.visibleItems = [makeItem(id: "app.toggle#0", bundle: "app.toggle", pid: 501, frame: frame, visible: true)]
        runtime.extras = [makeItem(id: "app.toggle#0", bundle: "app.toggle", pid: 501, frame: frame, visible: false)]
        runtime.stateTokens["app.toggle#0"] = "off"
        runtime.onPress = { item, _ in
            runtime.stateTokens[item.id] = "on"
        }
        visibility.onActivated = { allowed, _ in
            runtime.visibleItems = allowed.contains("app.toggle")
                ? [makeItem(id: "app.toggle#0", bundle: "app.toggle", pid: 501, frame: frame, visible: true)]
                : []
        }
        visibility.onReleased = {
            runtime.visibleItems = [makeItem(id: "app.toggle#0", bundle: "app.toggle", pid: 501, frame: frame, visible: true)]
        }

        let model = AppModel(store: store, imageAuthorization: { false }, visibilityBackend: visibility, runtime: runtime)
        model.nativeBarAnchor = { CGRect(x: 1200, y: 4, width: 24, height: 24) }
        defer { model.shutdown() }

        model.scan(mode: .full)
        for _ in 0..<60 where !model.isHiddenForDrawer("app.toggle") {
            try await Task.sleep(for: .milliseconds(20))
        }
        let item = try #require(model.items.first { $0.bundle == "app.toggle" })
        model.open(item)
        for _ in 0..<60 where runtime.pressedIDs.isEmpty {
            try await Task.sleep(for: .milliseconds(20))
        }
        try await Task.sleep(for: .milliseconds(200))
        #expect(runtime.pressedIDs == ["app.toggle#0"])
        #expect(runtime.clickedPoints.isEmpty)
        #expect(model.message == nil)
    }

    @Test @MainActor func notificationRevealWaitsForLeaseAndMenuBarAgentBeforeCapturingBadge() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ConfigurationStore(url: directory.appendingPathComponent("settings.json"))
        var config = Configuration()
        config.setPlacement(.left, for: "app.lark")
        config.setDisplay(.hidden, for: "app.lark")
        config.revealOnNotification = true
        config.notificationRetractDelay = 2.0
        try store.save(config)

        let visibility = FakeVisibilityBackend()
        visibility.activationDelayMs = 40
        let runtime = FakeRuntimeBackend()
        let initialFrame = CGRect(x: 1120, y: 4, width: 32, height: 24)
        let badgeFrame = CGRect(x: 1100, y: 4, width: 48, height: 24)
        runtime.running = ["app.lark": [601], "app.keep": [602]]
        runtime.visibleItems = [makeItem(id: "app.lark#0", bundle: "app.lark", pid: 601, frame: initialFrame, label: "Lark", appName: "Lark", visible: true)]
        runtime.extras = [makeItem(id: "app.lark#0", bundle: "app.lark", pid: 601, frame: initialFrame, label: "Lark", appName: "Lark", visible: false)]

        var badgeRevealed = false
        visibility.onActivated = { allowed, _ in
            if allowed.contains("app.lark") {
                badgeRevealed = true
                runtime.visibleItems = [makeItem(id: "app.lark#0", bundle: "app.lark", pid: 601, frame: badgeFrame, label: "1", appName: "Lark", visible: true)]
            } else {
                runtime.visibleItems = []
            }
        }
        visibility.onReleased = {
            badgeRevealed = true
            runtime.visibleItems = [makeItem(id: "app.lark#0", bundle: "app.lark", pid: 601, frame: badgeFrame, label: "1", appName: "Lark", visible: true)]
        }

        var clock: Double = 50
        let model = AppModel(store: store, imageAuthorization: { true }, visibilityBackend: visibility, runtime: runtime, nowProvider: { clock })
        model.nativeBarAnchor = { CGRect(x: 1200, y: 4, width: 24, height: 24) }
        defer { model.shutdown() }

        model.scan(mode: .full)
        for _ in 0..<80 where !model.isHiddenForDrawer("app.lark") {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(model.isHiddenForDrawer("app.lark"))
        #expect(model.menuImages["app.lark#0"]?.width == 32)

        // Simulate unread badge arriving while hidden.
        clock = 55
        runtime.extras = [makeItem(id: "app.lark#0", bundle: "app.lark", pid: 601, frame: badgeFrame, label: "1", appName: "Lark", visible: false)]
        model.scan(mode: .hiddenMaintenance)
        for _ in 0..<80 where (model.menuImages["app.lark#0"]?.width ?? 0) != 48 {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(badgeRevealed)
        #expect(model.menuImages["app.lark#0"]?.width == 48)
        #expect(!model.isHiddenForDrawer("app.lark"))
    }

    @Test @MainActor func unhiddenAppThatDestroysItsStatusIconIsRemovedWhileHiddenSystemItemPersists() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ConfigurationStore(url: directory.appendingPathComponent("settings.json"))
        var config = Configuration()
        config.manageSystemIcons = true
        config.setPlacement(.left, for: "com.apple.menuextra.wifi")
        config.setDisplay(.hidden, for: "com.apple.menuextra.wifi")
        try store.save(config)

        let visibility = FakeVisibilityBackend()
        let runtime = FakeRuntimeBackend()
        runtime.running = ["app.ghost": [701], "com.apple.MenuBarAgent": [10]]
        let wifi = makeItem(id: "com.apple.menuextra.wifi", bundle: "com.apple.menuextra.wifi", pid: 10,
                            frame: CGRect(x: 1120, y: 4, width: 22, height: 24), appName: "Wi-Fi", visible: true)
        let ghost = makeItem(id: "app.ghost#0", bundle: "app.ghost", pid: 701,
                             frame: CGRect(x: 1300, y: 4, width: 24, height: 24), appName: "Ghost", visible: true)
        runtime.visibleItems = [wifi, ghost]
        visibility.onActivated = { _, sys in
            if !sys.contains(6) {
                runtime.visibleItems.removeAll { $0.bundle == "com.apple.menuextra.wifi" }
            }
        }

        let model = AppModel(store: store, imageAuthorization: { false }, visibilityBackend: visibility, runtime: runtime)
        model.nativeBarAnchor = { CGRect(x: 1200, y: 4, width: 24, height: 24) }
        defer { model.shutdown() }

        model.scan(mode: .full)
        for _ in 0..<60 where !model.isHiddenForDrawer("com.apple.menuextra.wifi") {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(model.isHiddenForDrawer("com.apple.menuextra.wifi"))
        #expect(model.items.contains { $0.bundle == "app.ghost" })

        // Ghost app keeps running (pid 701 alive) but removes its status item; Wi-Fi remains hidden by lease.
        runtime.visibleItems = []
        runtime.extras = []
        model.scan(mode: .full)
        for _ in 0..<40 where model.items.contains(where: { $0.bundle == "app.ghost" }) {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!model.items.contains { $0.bundle == "app.ghost" })
        #expect(model.items.contains { $0.bundle == "com.apple.menuextra.wifi" && !$0.isVisibleOnBar })
        #expect(model.isHiddenForDrawer("com.apple.menuextra.wifi"))
    }

    @Test @MainActor func rapidlyClickingSecondDrawerItemSwitchesCleanlyWithoutDroppingClick() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ConfigurationStore(url: directory.appendingPathComponent("settings.json"))
        var config = Configuration()
        config.setPlacement(.left, for: "app.first")
        config.setDisplay(.hidden, for: "app.first")
        config.setPlacement(.left, for: "app.second")
        config.setDisplay(.hidden, for: "app.second")
        try store.save(config)

        let visibility = FakeVisibilityBackend()
        visibility.activationDelayMs = 40
        let runtime = FakeRuntimeBackend()
        let firstFrame = CGRect(x: 1120, y: 4, width: 24, height: 24)
        let secondFrame = CGRect(x: 1080, y: 4, width: 24, height: 24)
        runtime.running = ["app.first": [801], "app.second": [802], "app.keep": [803]]
        runtime.visibleItems = [
            makeItem(id: "app.first#0", bundle: "app.first", pid: 801, frame: firstFrame, visible: true),
            makeItem(id: "app.second#0", bundle: "app.second", pid: 802, frame: secondFrame, visible: true)
        ]
        runtime.extras = [
            makeItem(id: "app.first#0", bundle: "app.first", pid: 801, frame: firstFrame, visible: false),
            makeItem(id: "app.second#0", bundle: "app.second", pid: 802, frame: secondFrame, visible: false)
        ]
        runtime.onPress = { item, _ in
            runtime.openMenuIDs.insert(item.id)
        }
        visibility.onActivated = { allowed, _ in
            var visible: [MenuItem] = []
            if allowed.contains("app.first") {
                visible.append(makeItem(id: "app.first#0", bundle: "app.first", pid: 801, frame: firstFrame, visible: true))
            }
            if allowed.contains("app.second") {
                visible.append(makeItem(id: "app.second#0", bundle: "app.second", pid: 802, frame: secondFrame, visible: true))
            }
            runtime.visibleItems = visible
        }

        let model = AppModel(store: store, imageAuthorization: { false }, visibilityBackend: visibility, runtime: runtime)
        model.nativeBarAnchor = { CGRect(x: 1200, y: 4, width: 24, height: 24) }
        defer { model.shutdown() }

        model.scan(mode: .full)
        for _ in 0..<80 where !model.isHiddenForDrawer("app.first") || !model.isHiddenForDrawer("app.second") {
            try await Task.sleep(for: .milliseconds(20))
        }
        let first = try #require(model.items.first { $0.bundle == "app.first" })
        let second = try #require(model.items.first { $0.bundle == "app.second" })
        model.open(first)
        // Immediately switch to the second item while the first is still revealing.
        try await Task.sleep(for: .milliseconds(10))
        model.open(second)
        for _ in 0..<80 where !runtime.pressedIDs.contains("app.second#0") {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(runtime.pressedIDs.contains("app.second#0"))
    }
}
