import Foundation

public enum ItemDisposition: String, Codable, CaseIterable, Sendable {
    case untouched, collected, pinned, hidden
    public var title: String {
        switch self { case .untouched: "忽略"; case .collected: "收纳到抽屉"; case .pinned: "菜单栏常显"; case .hidden: "收纳到抽屉" }
    }
}

public enum ItemSide: String, Codable, CaseIterable, Sendable {
    case left, right
    public var title: String { self == .left ? "左栏" : "右栏" }
}

public enum ItemPlacement: String, Codable, CaseIterable, Sendable {
    case left, right, ignored
    public var title: String { switch self { case .left: "左栏"; case .right: "右栏"; case .ignored: "忽略" } }
}

public enum ItemDisplay: String, CaseIterable, Sendable {
    case shown, hidden
    public var title: String { self == .shown ? "菜单栏常显" : "收纳到抽屉" }
}

public enum ExpansionStyle: String, Codable, CaseIterable, Sendable {
    case left, below
    public var title: String { self == .left ? "向左展开" : "向下展开一行" }
}

public enum ExpansionBehavior: String, Codable, CaseIterable, Sendable {
    case manual, automatic, always
    public var title: String {
        switch self { case .manual: "点击展开 / 收起"; case .automatic: "悬停自动展开 / 收起"; case .always: "抽屉保持展开" }
    }
}

/// A continuous progression: transparent, clear glass, then an opaque system color.
public enum DrawerBackground {
    public static let defaultDensity = 0.65
    public static func normalized(_ value: Double) -> Double {
        value.isFinite ? min(1, max(0, value)) : defaultDensity
    }
    private static func smoothstep(_ value: Double) -> Double {
        let t = min(1, max(0, value)); return t * t * (3 - 2 * t)
    }
    public static func glassOpacity(_ density: Double) -> Double {
        smoothstep(normalized(density) / 0.65)
    }
    public static func solidOpacity(_ density: Double) -> Double {
        smoothstep((normalized(density) - 0.72) / 0.28)
    }
}

public struct Configuration: Codable, Equatable, Sendable {
    public var dispositions: [String: ItemDisposition] = [:]
    public var order: [String] = []
    public var sides: [String: ItemSide] = [:]
    public var manageSystemIcons = false
    public var ignored: [String: Bool] = [:]
    public var columnBehaviors: [String: ExpansionBehavior] = [:]
    public var style: ExpansionStyle = .below
    public var behavior: ExpansionBehavior = .manual
    public var drawerBackgroundDensity: Double = DrawerBackground.defaultDensity
    public var hoverDelay: Double = 0.25
    public var hideDelay: Double = 1.2
    public var revealOnNotification = true
    public var notificationRetractDelay: Double = 5.0
    public init() {}
    enum CodingKeys: String, CodingKey {
        case dispositions, order, sides, columnBehaviors, manageSystemIcons, ignored, style, behavior,
             drawerBackgroundDensity, hoverDelay, hideDelay, revealOnNotification, notificationRetractDelay
    }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        dispositions = try values.decodeIfPresent([String: ItemDisposition].self, forKey: .dispositions) ?? [:]
        order = try values.decodeIfPresent([String].self, forKey: .order) ?? []
        sides = try values.decodeIfPresent([String: ItemSide].self, forKey: .sides) ?? [:]
        columnBehaviors = try values.decodeIfPresent([String: ExpansionBehavior].self, forKey: .columnBehaviors) ?? [:]
        manageSystemIcons = try values.decodeIfPresent(Bool.self, forKey: .manageSystemIcons) ?? false
        ignored = try values.decodeIfPresent([String: Bool].self, forKey: .ignored) ?? [:]
        style = try values.decodeIfPresent(ExpansionStyle.self, forKey: .style) ?? .below
        behavior = try values.decodeIfPresent(ExpansionBehavior.self, forKey: .behavior) ?? .manual
        drawerBackgroundDensity = DrawerBackground.normalized(try values.decodeIfPresent(Double.self, forKey: .drawerBackgroundDensity) ?? DrawerBackground.defaultDensity)
        hoverDelay = try values.decodeIfPresent(Double.self, forKey: .hoverDelay) ?? 0.25
        hideDelay = try values.decodeIfPresent(Double.self, forKey: .hideDelay) ?? 1.2
        revealOnNotification = try values.decodeIfPresent(Bool.self, forKey: .revealOnNotification) ?? true
        notificationRetractDelay = try values.decodeIfPresent(Double.self, forKey: .notificationRetractDelay) ?? 5.0
    }
    public func behavior(for side: ItemSide) -> ExpansionBehavior { columnBehaviors[side.rawValue] ?? behavior }
    public func expansionConfiguration(for side: ItemSide) -> Configuration {
        var result = self; result.behavior = behavior(for: side); return result
    }
    public func side(for bundle: String) -> ItemSide { sides[bundle] ?? .left }

    public func storedDisposition(for id: String) -> ItemDisposition {
        let value = dispositions[id] ?? .collected
        return value == .untouched ? .collected : value
    }
    public func placement(for id: String) -> ItemPlacement {
        if ignored[id] ?? (dispositions[id] == nil || dispositions[id] == .untouched) { return .ignored }
        return side(for: id) == .left ? .left : .right
    }
    public func display(for id: String) -> ItemDisplay { storedDisposition(for: id) == .pinned ? .shown : .hidden }
    public mutating func setPlacement(_ placement: ItemPlacement, for id: String) {
        ignored[id] = placement == .ignored
        if placement != .ignored {
            sides[id] = placement == .left ? .left : .right
            if dispositions[id] == nil || dispositions[id] == .untouched { dispositions[id] = .collected }
        }
    }
    public mutating func setDisplay(_ display: ItemDisplay, for id: String) {
        dispositions[id] = display == .shown ? .pinned : .collected
    }
    public func disposition(for id: String) -> ItemDisposition {
        if SystemItemPolicy.isSystem(id) && (!manageSystemIcons || !SystemItemPolicy.isManageable(id)) { return .untouched }
        return placement(for: id) == .ignored ? .untouched : storedDisposition(for: id)
    }

    public func sorted(_ identifiers: [String]) -> [String] {
        let ranks = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: min)
        return identifiers.sorted {
            let l = ranks[$0] ?? Int.max, r = ranks[$1] ?? Int.max
            return l == r ? $0.localizedStandardCompare($1) == .orderedAscending : l < r
        }
    }

    public mutating func move(_ identifier: String, before target: String, available: [String]) {
        guard identifier != target else { return }
        var result = sorted(Array(Set(order + available)))
        guard result.contains(identifier), result.contains(target) else { return }
        result.removeAll { $0 == identifier }
        result.insert(identifier, at: result.firstIndex(of: target)!)
        order = result
    }

    public mutating func normalize() {
        drawerBackgroundDensity = DrawerBackground.normalized(drawerBackgroundDensity)
        order = order.reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
        hoverDelay = hoverDelay.isFinite ? min(2, max(0.1, hoverDelay)) : 0.25
        hideDelay = hideDelay.isFinite ? min(10, max(0.3, hideDelay)) : 1.2
        notificationRetractDelay = notificationRetractDelay.isFinite ? min(30, max(1, notificationRetractDelay)) : 5.0
    }
}

public enum VisibilityPolicy {
    /// A saved collection rule must not hide a newly launched process before
    /// its status items have been discovered and prepared by the host.
    /// Auxiliary helper processes sharing a bundle identifier do not invalidate
    /// an already discovered running status-item process for that bundle.
    public static func awaitingDiscovery(running: [String: Set<Int32>], discovered: [String: Set<Int32>],
                                         configuration: Configuration) -> Set<String> {
        Set(running.compactMap { bundle, processes in
            guard configuration.disposition(for: bundle) == .collected,
                  !processes.isEmpty,
                  (discovered[bundle] ?? []).isDisjoint(with: processes) else { return nil }
            return bundle
        })
    }
    /// Restrictions operate on application identities; system controls and the host always survive.
    public static func allowed(running: Set<String>, configuration: Configuration,
                               temporary: String?, host: String, preparing: Set<String> = []) -> Set<String>? {
        let denied = Set(configuration.dispositions.keys.compactMap { bundle -> String? in
            guard running.contains(bundle), bundle != host, !bundle.hasPrefix("com.apple.") else { return nil }
            let mode = configuration.disposition(for: bundle)
            return mode == .hidden || (mode == .collected && bundle != temporary && !preparing.contains(bundle)) ? bundle : nil
        })
        guard !denied.isEmpty else { return nil }
        return running.subtracting(denied).union([host, "com.apple.MenuBarAgent",
                                                  "com.apple.controlcenter", "com.apple.systemuiserver"])
    }
}

public struct StatusItemSnapshot: Equatable, Sendable {
    public let id: String
    public let bundle: String
    public let pid: Int32
    public let label: String
    public let appName: String
    public let width: Double

    public init(id: String, bundle: String, pid: Int32, label: String, appName: String, width: Double) {
        self.id = id; self.bundle = bundle; self.pid = pid
        self.label = label; self.appName = appName; self.width = width
    }

    public var hasBadgeOrCustomStatus: Bool {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed != appName
    }

    public static func isNotificationChange(from previous: StatusItemSnapshot, to current: StatusItemSnapshot) -> Bool {
        guard previous.id == current.id, previous.pid == current.pid else { return false }
        if current.label != previous.label {
            let oldText = previous.label.trimmingCharacters(in: .whitespacesAndNewlines)
            let newText = current.label.trimmingCharacters(in: .whitespacesAndNewlines)
            if newText.isEmpty || newText == current.appName {
                return current.width - previous.width >= 2
            }
            if let oldNumber = Int(oldText), let newNumber = Int(newText) {
                return newNumber > oldNumber
            }
            return true
        }
        return current.width - previous.width >= 2
    }
}

public struct NotificationRevealState: Equatable, Sendable {
    private var snapshots: [String: StatusItemSnapshot] = [:]
    public private(set) var activeDeadlines: [String: Double] = [:]
    public init() {}

    @discardableResult
    public mutating func observe(_ items: [StatusItemSnapshot], preparedBundles: Set<String>,
                                 now: Double, configuration: Configuration) -> Set<String> {
        let previousByBundle = Dictionary(grouping: snapshots.values, by: \.bundle)
        var nextSnapshots: [String: StatusItemSnapshot] = [:]
        var triggered = Set<String>()
        let currentByBundle = Dictionary(grouping: items, by: \.bundle)
        for (bundle, currentItems) in currentByBundle {
            let oldItems = previousByBundle[bundle] ?? []
            let sameProcess = !oldItems.isEmpty && Set(oldItems.map(\.pid)) == Set(currentItems.map(\.pid))
            if configuration.revealOnNotification,
               configuration.disposition(for: bundle) == .collected,
               preparedBundles.contains(bundle),
               sameProcess {
                if currentItems.count > oldItems.count {
                    triggered.insert(bundle)
                } else {
                    for item in currentItems {
                        if let prev = snapshots[item.id], StatusItemSnapshot.isNotificationChange(from: prev, to: item) {
                            triggered.insert(bundle)
                        }
                    }
                }
            }
            for item in currentItems { nextSnapshots[item.id] = item }
        }
        snapshots = nextSnapshots
        if !configuration.revealOnNotification {
            activeDeadlines.removeAll()
            return []
        }
        let delay = max(1, min(30, configuration.notificationRetractDelay))
        for bundle in triggered {
            activeDeadlines[bundle] = now + delay
        }
        pruneExpired(now: now, configuration: configuration)
        return triggered
    }

    public mutating func pruneExpired(now: Double, configuration: Configuration) {
        guard configuration.revealOnNotification else {
            activeDeadlines.removeAll()
            return
        }
        activeDeadlines = activeDeadlines.filter { bundle, deadline in
            configuration.disposition(for: bundle) == .collected && deadline > now
        }
    }

    public mutating func clear(_ bundle: String) {
        activeDeadlines.removeValue(forKey: bundle)
    }

    public func activeBundles(now: Double, configuration: Configuration) -> Set<String> {
        guard configuration.revealOnNotification else { return [] }
        return Set(activeDeadlines.compactMap { bundle, deadline in
            configuration.disposition(for: bundle) == .collected && deadline > now ? bundle : nil
        })
    }

    public func nextExpiration(after now: Double) -> Double? {
        activeDeadlines.values.filter { $0 > now }.min()
    }
}

public struct ExpansionState: Sendable {
    public private(set) var expanded = false
    private var enteredAt: Double?
    private var leftAt: Double?
    private var clickCollapsed = false
    public init() {}

    public mutating func configure(_ behavior: ExpansionBehavior) {
        expanded = behavior == .always
        enteredAt = nil; leftAt = nil; clickCollapsed = false
    }

    public mutating func toggle(_ behavior: ExpansionBehavior) {
        guard behavior != .always else { expanded = true; return }
        expanded.toggle()
        clickCollapsed = !expanded
        enteredAt = nil; leftAt = nil
    }

    public mutating func close(_ behavior: ExpansionBehavior) {
        guard behavior != .always else { return }
        expanded = false; clickCollapsed = true
        enteredAt = nil; leftAt = nil
    }

    public mutating func tick(now: Double, inside: Bool, interacting: Bool, configuration: Configuration) {
        guard configuration.behavior == .automatic else { return }
        if interacting { leftAt = nil; return }
        if inside {
            leftAt = nil
            if enteredAt == nil { enteredAt = now }
            if !clickCollapsed && now - (enteredAt ?? now) >= configuration.hoverDelay { expanded = true }
        } else {
            enteredAt = nil; clickCollapsed = false
            if leftAt == nil { leftAt = now }
            if now - (leftAt ?? now) >= configuration.hideDelay { expanded = false }
        }
    }
}

public struct VisibilityRetryState: Equatable, Sendable {
    public private(set) var consecutiveFailures = 0
    public private(set) var retryAfter: Double = 0
    public init() {}

    public func isInBackoff(now: Double) -> Bool {
        consecutiveFailures > 0 && now < retryAfter
    }

    public mutating func recordFailure(now: Double) -> Double {
        consecutiveFailures += 1
        let delay: Double
        switch consecutiveFailures {
        case 1: delay = 3
        case 2: delay = 10
        default: delay = 30
        }
        retryAfter = now + delay
        return delay
    }

    public mutating func reset() {
        consecutiveFailures = 0
        retryAfter = 0
    }
}

public struct ConfigurationStore {
    public let url: URL
    public init(url: URL) { self.url = url }
    public func load() throws -> Configuration {
        guard FileManager.default.fileExists(atPath: url.path) else { return Configuration() }
        var value = try JSONDecoder().decode(Configuration.self, from: Data(contentsOf: url))
        value.normalize()
        return value
    }
    public func save(_ configuration: Configuration) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(configuration).write(to: url, options: .atomic)
    }
}
