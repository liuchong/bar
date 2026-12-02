import AppKit
import ApplicationServices
import BarCore

struct MenuItem: Identifiable {
    let id: String
    let bundle: String
    let appName: String
    let label: String
    let icon: NSImage
    let element: AXUIElement
    let frame: CGRect
    let pid: pid_t
    let isVisibleOnBar: Bool

    init(id: String, bundle: String, appName: String, label: String, icon: NSImage,
         element: AXUIElement, frame: CGRect, pid: pid_t, isVisibleOnBar: Bool = true) {
        self.id = id
        self.bundle = bundle
        self.appName = appName
        self.label = label
        self.icon = icon
        self.element = element
        self.frame = frame
        self.pid = pid
        self.isVisibleOnBar = isVisibleOnBar
    }

    struct Signature: Equatable {
        let id: String
        let bundle: String
        let appName: String
        let label: String
        let pid: pid_t
        let x: Int
        let y: Int
        let width: Int
        let height: Int
        let isVisibleOnBar: Bool
    }

    var signature: Signature {
        Signature(id: id, bundle: bundle, appName: appName, label: label, pid: pid,
                  x: Int(frame.minX.rounded()), y: Int(frame.minY.rounded()),
                  width: Int(frame.width.rounded()), height: Int(frame.height.rounded()),
                  isVisibleOnBar: isVisibleOnBar)
    }
}

struct CachedProcessInfo: @unchecked Sendable {
    let pid: pid_t
    let bundleID: String
    let name: String
    let icon: NSImage
    let bundleURL: URL?
    let appRootPath: String?
    let activationPolicy: NSApplication.ActivationPolicy
}

/// Caches NSRunningApplication metadata per PID to avoid repeated synchronous LaunchServices XPC.
final class ProcessMetadataCache: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [pid_t: CachedProcessInfo] = [:]

    private static func enclosingAppPath(for url: URL?) -> String? {
        guard var current = url?.standardizedFileURL else { return nil }
        var appURL: URL? = current.pathExtension == "app" ? current : nil
        var parent = current.deletingLastPathComponent()
        while parent.pathComponents.count > 1 {
            if parent.pathExtension == "app" { appURL = parent }
            current = parent
            parent = current.deletingLastPathComponent()
        }
        return appURL?.path
    }

    @discardableResult
    func ingest(_ app: NSRunningApplication) -> CachedProcessInfo? {
        let pid = app.processIdentifier
        guard pid > 0 else { return nil }
        lock.lock()
        if let existing = entries[pid] {
            lock.unlock()
            return existing
        }
        lock.unlock()
        guard let bundleID = app.bundleIdentifier, !bundleID.isEmpty else { return nil }
        let name = app.localizedName ?? bundleID
        let icon = app.icon ?? NSImage(systemSymbolName: "app", accessibilityDescription: nil) ?? NSImage()
        let url = app.bundleURL
        let info = CachedProcessInfo(
            pid: pid,
            bundleID: bundleID,
            name: name,
            icon: icon,
            bundleURL: url,
            appRootPath: Self.enclosingAppPath(for: url),
            activationPolicy: app.activationPolicy
        )
        lock.lock()
        entries[pid] = info
        lock.unlock()
        return info
    }

    func sync(runningApplications apps: [NSRunningApplication]) -> [CachedProcessInfo] {
        var livePIDs = Set<pid_t>()
        livePIDs.reserveCapacity(apps.count)
        var missing: [NSRunningApplication] = []

        lock.lock()
        for app in apps {
            let pid = app.processIdentifier
            guard pid > 0 else { continue }
            livePIDs.insert(pid)
            if entries[pid] == nil { missing.append(app) }
        }
        entries = entries.filter { livePIDs.contains($0.key) }
        lock.unlock()

        for app in missing { _ = ingest(app) }

        lock.lock()
        let snapshot = Array(entries.values)
        lock.unlock()
        return snapshot
    }

    func info(for pid: pid_t) -> CachedProcessInfo? {
        guard pid > 0 else { return nil }
        lock.lock()
        if let existing = entries[pid] {
            lock.unlock()
            return existing
        }
        lock.unlock()
        guard let app = NSRunningApplication(processIdentifier: pid) else { return nil }
        return ingest(app)
    }

    func remove(pid: pid_t) {
        lock.lock()
        entries.removeValue(forKey: pid)
        lock.unlock()
    }

    func allEntries() -> [CachedProcessInfo] {
        lock.lock()
        let result = Array(entries.values)
        lock.unlock()
        return result
    }

    func pids(forBundle bundle: String) -> [pid_t] {
        lock.lock()
        let result = entries.values.filter { $0.bundleID == bundle }.map(\.pid)
        lock.unlock()
        return result
    }

    func familyPIDs(for pid: pid_t, bundle: String) -> Set<pid_t> {
        lock.lock()
        let origin = entries[pid]
        let all = Array(entries.values)
        lock.unlock()
        var result: Set<pid_t> = [pid]
        let rootPath = origin?.appRootPath
        for entry in all {
            if entry.bundleID == bundle || entry.bundleID.hasPrefix(bundle + ".") {
                result.insert(entry.pid)
            } else if let rootPath, entry.appRootPath == rootPath {
                result.insert(entry.pid)
            }
        }
        return result
    }
}

/// Watches MenuBarAgent via AXObserver for event-driven layout/visibility changes.
@MainActor
final class MenuBarAgentObserver {
    private var observer: AXObserver?
    private var source: CFRunLoopSource?
    private var observedElement: AXUIElement?
    private var observedPID: pid_t = 0
    private var debounceTask: Task<Void, Never>?
    private let onChange: @MainActor () -> Void

    init(onChange: @escaping @MainActor () -> Void) {
        self.onChange = onChange
    }

    func ensureAttached() {
        guard AXIsProcessTrusted() else { stop(); return }
        guard let agent = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.MenuBarAgent").first else {
            stop()
            return
        }
        let pid = agent.processIdentifier
        if pid == observedPID && observer != nil { return }
        stop()
        var created: AXObserver?
        let callback: AXObserverCallback = { _, _, _, refcon in
            guard let refcon else { return }
            let instance = Unmanaged<MenuBarAgentObserver>.fromOpaque(refcon).takeUnretainedValue()
            Task { @MainActor in instance.scheduleNotify() }
        }
        guard AXObserverCreate(pid, callback, &created) == .success, let created else { return }
        let root = AXUIElementCreateApplication(pid)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let notifications = [
            kAXLayoutChangedNotification,
            kAXCreatedNotification,
            kAXUIElementDestroyedNotification,
            kAXMovedNotification,
            kAXResizedNotification
        ]
        var subscribed = 0
        for name in notifications {
            if AXObserverAddNotification(created, root, name as CFString, refcon) == .success {
                subscribed += 1
            }
        }
        guard subscribed > 0 else { return }
        let runLoopSource = AXObserverGetRunLoopSource(created)
        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .defaultMode)
        observer = created
        source = runLoopSource
        observedElement = root
        observedPID = pid
    }

    private func scheduleNotify() {
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(160))
            guard !Task.isCancelled, let self else { return }
            self.debounceTask = nil
            self.onChange()
        }
    }

    func stop() {
        debounceTask?.cancel()
        debounceTask = nil
        if let observer, let observedElement {
            let notifications = [
                kAXLayoutChangedNotification,
                kAXCreatedNotification,
                kAXUIElementDestroyedNotification,
                kAXMovedNotification,
                kAXResizedNotification
            ]
            for name in notifications {
                AXObserverRemoveNotification(observer, observedElement, name as CFString)
            }
        }
        if let source {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .defaultMode)
        }
        observer = nil
        source = nil
        observedElement = nil
        observedPID = 0
    }
}

enum MenuAccessibility {
    static let systemHosts: Set<String> = SystemItemPolicy.hostBundles

    static func value(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success else { return nil }
        return result
    }

    static func children(_ element: AXUIElement) -> [AXUIElement] {
        value(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
    }

    static func text(_ element: AXUIElement, _ name: String) -> String {
        value(element, name) as? String ?? ""
    }

    static func frame(_ element: AXUIElement) -> CGRect {
        var point = CGPoint.zero, size = CGSize.zero
        if let raw = value(element, kAXPositionAttribute), CFGetTypeID(raw) == AXValueGetTypeID() {
            AXValueGetValue(raw as! AXValue, .cgPoint, &point)
        }
        if let raw = value(element, kAXSizeAttribute), CFGetTypeID(raw) == AXValueGetTypeID() {
            AXValueGetValue(raw as! AXValue, .cgSize, &size)
        }
        guard [point.x, point.y, size.width, size.height].allSatisfy(\.isFinite),
              abs(point.x) < 1_000_000_000, abs(point.y) < 1_000_000_000,
              size.width >= 0, size.height >= 0, size.width < 1_000_000, size.height < 1_000_000 else { return .zero }
        return CGRect(origin: point, size: size)
    }

    static func actions(_ element: AXUIElement) -> [String] {
        var names: CFArray?
        AXUIElementCopyActionNames(element, &names)
        return names as? [String] ?? []
    }

    static func pid(of element: AXUIElement) -> pid_t {
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        return pid
    }

    static func label(of element: AXUIElement, fallback: String) -> String {
        let description = [kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute, kAXHelpAttribute]
            .map { text(element, $0).components(separatedBy: .newlines).first ?? "" }
            .first { !$0.isEmpty } ?? ""
        return description.isEmpty ? fallback : description
    }

    static func elementStateToken(_ element: AXUIElement) -> String {
        AXUIElementSetMessagingTimeout(element, 0.1)
        let title = text(element, kAXTitleAttribute)
        let val = text(element, kAXValueAttribute)
        let desc = text(element, kAXDescriptionAttribute)
        let rect = frame(element)
        return "\(title)|\(val)|\(desc)|\(Int(rect.width.rounded()))"
    }

    /// Authoritative live on-screen snapshot from MenuBarAgent's AXWindow tree.
    /// Hidden applications are absent here even when their own AXExtrasMenuBar reports stale frames.
    static func visibleMenuBarItems(host: String, metadataCache: ProcessMetadataCache,
                                    inputSourceNames: Set<String> = []) -> [MenuItem] {
        guard let agent = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.MenuBarAgent").first else {
            return []
        }
        let agentPID = agent.processIdentifier
        let root = AXUIElementCreateApplication(agentPID)
        AXUIElementSetMessagingTimeout(root, 0.12)
        let windows = value(root, kAXWindowsAttribute) as? [AXUIElement] ?? []
        guard !windows.isEmpty else { return [] }

        var pending = windows
        var visited: [AXUIElement] = []
        var systemResult: [String: MenuItem] = [:]
        var appBuckets: [String: [(axID: String, element: AXUIElement, frame: CGRect, info: CachedProcessInfo, label: String)]] = [:]

        for _ in 0..<6 {
            var next: [AXUIElement] = []
            for element in pending where visited.count < 512 {
                guard !visited.contains(where: { CFEqual($0, element) }) else { continue }
                visited.append(element)
                AXUIElementSetMessagingTimeout(element, 0.08)

                let role = text(element, kAXRoleAttribute)
                let axID = text(element, kAXIdentifierAttribute)
                let leafPID = pid(of: element)
                let info = metadataCache.info(for: leafPID)
                let ownerBundle = info?.bundleID ?? ""

                // Identify system menu-bar extras directly.
                if SystemItemPolicy.isSystem(axID) {
                    let key = SystemItemPolicy.canonical(axID)
                    let knownTitle = SystemItemPolicy.title(key)
                    let itemLabel = [kAXDescriptionAttribute, kAXTitleAttribute, kAXHelpAttribute]
                        .map { text(element, $0).components(separatedBy: .newlines).first ?? "" }
                        .first { !$0.isEmpty } ?? ""
                    let title = knownTitle == key && !itemLabel.isEmpty ? itemLabel : knownTitle
                    let rect = frame(element)
                    if rect.width > 1 && rect.height > 1 {
                        systemResult[key] = MenuItem(
                            id: key, bundle: key, appName: title,
                            label: itemLabel.isEmpty ? title : itemLabel,
                            icon: NSImage(systemSymbolName: SystemItemPolicy.symbol(key), accessibilityDescription: title) ?? NSImage(),
                            element: element, frame: rect, pid: leafPID > 0 ? leafPID : agentPID,
                            isVisibleOnBar: true
                        )
                    }
                    continue
                }

                let isLeafControl = role == kAXButtonRole || role == kAXMenuBarItemRole
                if isLeafControl {
                    let rect = frame(element)
                    guard rect.width > 1 && rect.height > 1 else { continue }

                    // Direct TextInputMenuAgent identification via true owning PID.
                    if ownerBundle == "com.apple.TextInputMenuAgent" {
                        let key = SystemItemPolicy.prefix + "textinput"
                        let title = SystemItemPolicy.title(key)
                        let itemLabel = label(of: element, fallback: title)
                        systemResult[key] = MenuItem(
                            id: key, bundle: key, appName: title, label: itemLabel,
                            icon: NSImage(systemSymbolName: SystemItemPolicy.symbol(key), accessibilityDescription: title) ?? NSImage(),
                            element: element, frame: rect, pid: leafPID,
                            isVisibleOnBar: true
                        )
                        continue
                    }

                    // Fallback input-source name check when owned by MenuBarAgent itself.
                    let descLabel = [kAXDescriptionAttribute, kAXTitleAttribute, kAXHelpAttribute]
                        .map { text(element, $0).components(separatedBy: .newlines).first ?? "" }
                        .first { !$0.isEmpty } ?? ""
                    if let key = systemIdentifier(axID, label: descLabel, role: role, inputSourceNames: inputSourceNames) {
                        let knownTitle = SystemItemPolicy.title(key)
                        let title = knownTitle == key && !descLabel.isEmpty ? descLabel : knownTitle
                        systemResult[key] = MenuItem(
                            id: key, bundle: key, appName: title,
                            label: descLabel.isEmpty ? title : descLabel,
                            icon: NSImage(systemSymbolName: SystemItemPolicy.symbol(key), accessibilityDescription: title) ?? NSImage(),
                            element: element, frame: rect, pid: leafPID > 0 ? leafPID : agentPID,
                            isVisibleOnBar: true
                        )
                        continue
                    }

                    guard let info, ownerBundle != host, !systemHosts.contains(ownerBundle) else { continue }

                    if SystemItemPolicy.isSystem(ownerBundle) {
                        let known = SystemItemPolicy.title(ownerBundle)
                        let title = known == ownerBundle ? info.name : known
                        let itemLabel = label(of: element, fallback: title)
                        let icon = NSImage(systemSymbolName: SystemItemPolicy.symbol(ownerBundle), accessibilityDescription: title) ?? info.icon
                        systemResult[ownerBundle] = MenuItem(
                            id: ownerBundle, bundle: ownerBundle, appName: title, label: itemLabel,
                            icon: icon, element: element, frame: rect, pid: leafPID,
                            isVisibleOnBar: true
                        )
                    } else {
                        let itemLabel = label(of: element, fallback: info.name)
                        appBuckets[ownerBundle, default: []].append((axID, element, rect, info, itemLabel))
                    }
                    continue
                }

                next += children(element)
            }
            pending = next
            if pending.isEmpty || visited.count >= 512 { break }
        }

        var items: [MenuItem] = []
        for (bundle, bucket) in appBuckets {
            let sorted = bucket.sorted { a, b in
                if a.frame.minX != b.frame.minX { return a.frame.minX < b.frame.minX }
                return a.axID < b.axID
            }
            let useAXID = sorted.count > 1 && sorted.allSatisfy { !$0.axID.isEmpty } && Set(sorted.map(\.axID)).count == sorted.count
            for (index, entry) in sorted.enumerated() {
                let itemID = useAXID ? "\(bundle)#\(entry.axID)" : "\(bundle)#\(index)"
                items.append(MenuItem(
                    id: itemID, bundle: bundle, appName: entry.info.name, label: entry.label,
                    icon: entry.info.icon, element: entry.element, frame: entry.frame,
                    pid: entry.info.pid, isVisibleOnBar: true
                ))
            }
        }
        items += systemResult.values.sorted { $0.appName.localizedStandardCompare($1.appName) == .orderedAscending }
        return items
    }

    /// Queries AXExtrasMenuBar for specific running processes (used for hidden items' status/badge
    /// inspection or cold discovery, never blindly scanning all processes on a 2-second loop).
    static func extrasItems(for processes: [CachedProcessInfo], host: String) -> [MenuItem] {
        var items: [MenuItem] = []
        let selfPID = ProcessInfo.processInfo.processIdentifier
        for info in processes where info.pid != selfPID && info.activationPolicy != .prohibited {
            let bundle = info.bundleID
            guard bundle != host, !bundle.hasPrefix("com.apple."), !systemHosts.contains(bundle) else { continue }
            let root = AXUIElementCreateApplication(info.pid)
            AXUIElementSetMessagingTimeout(root, 0.12)
            guard let raw = value(root, "AXExtrasMenuBar"), CFGetTypeID(raw) == AXUIElementGetTypeID() else { continue }
            let bar = raw as! AXUIElement
            let rawChildren = children(bar)
            var resolved: [(axID: String, element: AXUIElement, frame: CGRect, label: String)] = []
            for container in rawChildren {
                let element = actions(container).isEmpty ? (children(container).first ?? container) : container
                AXUIElementSetMessagingTimeout(element, 0.12)
                let axID = text(element, kAXIdentifierAttribute)
                resolved.append((axID, element, frame(element), label(of: element, fallback: info.name)))
            }
            let useAXID = resolved.count > 1 && resolved.allSatisfy { !$0.axID.isEmpty } && Set(resolved.map(\.axID)).count == resolved.count
            for (index, entry) in resolved.enumerated() {
                let itemID = useAXID ? "\(bundle)#\(entry.axID)" : "\(bundle)#\(index)"
                items.append(MenuItem(
                    id: itemID, bundle: bundle, appName: info.name, label: entry.label,
                    icon: info.icon, element: entry.element, frame: entry.frame,
                    pid: info.pid, isVisibleOnBar: false
                ))
            }
        }
        return items
    }

    /// Legacy compatibility entry for targeted per-app lookup.
    static func scan(_ apps: [NSRunningApplication]) -> [MenuItem] {
        let cache = ProcessMetadataCache()
        let infos = cache.sync(runningApplications: apps)
        return extrasItems(for: infos, host: Bundle.main.bundleIdentifier ?? "com.liuchong.bar")
    }

    /// System controls have individual identities even though they share one owning process.
    static func systemIdentifier(_ id: String, label: String, role: String, inputSourceNames: Set<String>) -> String? {
        if SystemItemPolicy.isSystem(id) { return SystemItemPolicy.canonical(id) }
        if [kAXButtonRole, kAXMenuBarItemRole].contains(role), !label.isEmpty, inputSourceNames.contains(label) {
            return SystemItemPolicy.prefix + "textinput"
        }
        return nil
    }

    static func systemItems(_ apps: [NSRunningApplication], inputSourceNames: Set<String> = []) -> [MenuItem] {
        let cache = ProcessMetadataCache()
        _ = cache.sync(runningApplications: apps)
        let host = Bundle.main.bundleIdentifier ?? "com.liuchong.bar"
        return visibleMenuBarItems(host: host, metadataCache: cache, inputSourceNames: inputSourceNames)
            .filter { SystemItemPolicy.isSystem($0.bundle) }
    }

    /// Returns the rightmost edge of the frontmost app's left-side menu bar titles on the given screen,
    /// so leftward drawer expansion never covers active application menus.
    static func frontmostAppMenuMaxX(on screenBounds: CGRect) -> CGFloat? {
        guard let front = NSWorkspace.shared.frontmostApplication else { return nil }
        let root = AXUIElementCreateApplication(front.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.08)
        guard let raw = value(root, kAXMenuBarAttribute), CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        let bar = raw as! AXUIElement
        var maxX: CGFloat?
        for item in children(bar) {
            let rect = frame(item)
            guard rect.width > 1, rect.height > 1,
                  rect.minX >= screenBounds.minX - 2,
                  rect.maxX <= screenBounds.maxX else { continue }
            maxX = max(maxX ?? rect.maxX, rect.maxX)
        }
        return maxX
    }

    static func press(_ item: MenuItem, right: Bool) -> AXError {
        AXUIElementSetMessagingTimeout(item.element, 0.15)
        let action = right && actions(item.element).contains(kAXShowMenuAction) ? kAXShowMenuAction : kAXPressAction
        return AXUIElementPerformAction(item.element, action as CFString)
    }

    static func hasOpenMenu(_ item: MenuItem) -> Bool {
        children(item.element).contains {
            text($0, kAXRoleAttribute) == kAXMenuRole && frame($0).width > 0
        }
    }
}
