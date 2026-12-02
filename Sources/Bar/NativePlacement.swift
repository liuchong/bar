import AppKit
import ApplicationServices
import BarCore
import OSLog

/// Native items that may need to open a menu belong before Bar. This is a setup operation,
/// never part of opening, closing or periodically refreshing the drawer.
@MainActor
enum NativePlacement {
    private static var arranging = false
    static func releaseInput() { NativePointer.cancel() }

    @MainActor private struct SettingsFocus {
        weak var window: NSWindow?
        let owners: Set<String>
        init(owners: Set<String>) {
            let key = NSApp?.keyWindow
            window = NSApp?.isActive == true && key?.identifier?.rawValue == "Bar.Settings" ? key : nil
            self.owners = owners.union([Bundle.main.bundleIdentifier ?? "com.liuchong.bar",
                "com.apple.MenuBarAgent", "com.apple.systemuiserver", "com.apple.controlcenter"])
        }
        func restore() {
            guard let app = NSApp, let window, window.isVisible, !window.isMiniaturized, !app.isHidden,
                  !app.isActive || !window.isKeyWindow,
                  let owner = NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
                  owners.contains(owner) else { return }
            app.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            Logger(subsystem: "com.liuchong.bar", category: "Lifecycle").notice("Settings focus restored after native placement")
        }
    }

    /// Move our own entry before the preserved native band, without dragging its icons.
    static func moveEntry(before bundles: Set<String>, anchor: @escaping () -> CGRect?,
                          scan: @escaping (String) async -> [MenuItem]) async -> Bool {
        for _ in 0..<100 {
            if !arranging { break }
            try? await Task.sleep(for: .milliseconds(50))
            if Task.isCancelled { return false }
        }
        guard !arranging, !Task.isCancelled else { return false }
        arranging = true
        defer { arranging = false }
        func preserved() async -> [MenuItem] {
            var result: [MenuItem] = []
            for bundle in bundles {
                result += await scan(bundle).filter(\.isVisibleOnBar)
            }
            return result
        }
        guard let bar = anchor() else { return false }
        let displays = displayFrames()
        let items = await preserved()
        let row = items.filter { item in item.frame.width > 1 && item.frame.height > 1 &&
            abs(item.frame.midY - bar.midY) < max(item.frame.height, bar.height) &&
            displays.contains(where: { $0.contains(item.frame) && $0.contains(bar) }) }
        guard Set(row.map(\.bundle)) == bundles, let first = row.map(\.frame.minX).min() else { return false }
        if first >= bar.maxX - 1 { return true }
        guard displays.contains(where: { $0.contains(bar) }), CGPreflightPostEventAccess(),
              NSEvent.pressedMouseButtons == 0,
              NSEvent.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else { return false }
        let source = CGPoint(x: bar.midX, y: bar.midY)
        let destination = CGPoint(x: first - 8, y: bar.midY)
        guard displays.contains(where: { $0.contains(destination) }) else { return false }
        let focus = SettingsFocus(owners: [])
        let moved = await NativePointer.drag(from: source, to: destination)
        guard moved else { return false }
        defer { focus.restore() }
        // Wait up to 400ms in bounded steps for MenuBarAgent to settle after the drag.
        for _ in 0..<4 {
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled, let updated = anchor() else { return false }
            let refreshed = await preserved().filter { item in item.frame.width > 1 && item.frame.height > 1 &&
                abs(item.frame.midY - updated.midY) < max(item.frame.height, updated.height) &&
                displays.contains(where: { $0.contains(item.frame) && $0.contains(updated) }) }
            if Set(refreshed.map(\.bundle)) == Set(row.map(\.bundle)) && refreshed.allSatisfy({
                $0.frame.width > 1 && $0.frame.minX >= updated.maxX - 1
            }) {
                return true
            }
        }
        return false
    }

    /// Pins remain native status items. Reorder only on explicit pinned configuration changes
    /// or user-triggered reorganization, using live on-screen MenuBarAgent coordinates.
    static func order(_ items: [MenuItem], side: ItemSide, preservedIDs: Set<String> = [], anchor: @escaping () -> CGRect?,
                      scan: @escaping (String) async -> [MenuItem]) async -> Set<String> {
        guard !items.isEmpty else { return [] }
        for _ in 0..<100 {
            if !arranging { break }
            try? await Task.sleep(for: .milliseconds(50))
            if Task.isCancelled { return [] }
        }
        guard !arranging else { return Set(items.map(\.bundle)) }
        arranging = true
        defer { arranging = false }

        func refreshAll() async -> [String: MenuItem] {
            var map: [String: MenuItem] = [:]
            for bundle in Set(items.map(\.bundle)) {
                for item in await scan(bundle) where item.isVisibleOnBar {
                    map[item.id] = item
                }
            }
            return map
        }

        var fresh = await refreshAll()
        let displays = displayFrames()

        func matches(_ bar: CGRect, map: [String: MenuItem]) -> Bool {
            let frames = items.compactMap { map[$0.id]?.frame }
            return frames.count == items.count && frames.allSatisfy { frame in
                frame.width > 1 && frame.height > 1 && displays.contains(where: { $0.contains(frame) && $0.contains(bar) }) &&
                abs(frame.midY - bar.midY) < max(frame.height, bar.height) &&
                (side == .left ? frame.maxX <= bar.minX + 1 : frame.minX >= bar.maxX - 1)
            } && zip(frames, frames.dropFirst()).allSatisfy { $0.midX < $1.midX }
        }

        guard let bar = anchor() else { return Set(items.map(\.bundle)) }
        if matches(bar, map: fresh) { return [] }

        let blockedPreserved = items.filter { original in
            guard preservedIDs.contains(original.id) else { return false }
            guard let item = fresh[original.id] else { return true }
            return item.frame.width <= 1 || item.frame.height <= 1 || item.frame.minX < bar.maxX - 1 ||
                abs(item.frame.midY - bar.midY) >= max(item.frame.height, bar.height) ||
                !displays.contains(where: { $0.contains(item.frame) && $0.contains(bar) })
        }
        guard blockedPreserved.isEmpty else { return Set(blockedPreserved.map(\.bundle)) }

        let focus = SettingsFocus(owners: Set(items.map(\.bundle)))
        var restoreFocus = false
        defer { if restoreFocus { focus.restore() } }

        let movable = items.filter { !preservedIDs.contains($0.id) }
        let sequence = side == .left ? movable : Array(movable.reversed())
        var failedBundles = Set<String>()

        for original in sequence {
            guard !Task.isCancelled else { return [] }
            guard let bar = anchor() else { return Set(items.map(\.bundle)) }
            let entries = await scan(original.bundle).filter(\.isVisibleOnBar)
            guard let item = entries.first(where: { $0.id == original.id }),
                  item.frame.width > 1, item.frame.height > 1,
                  displays.contains(where: { $0.contains(item.frame) && $0.contains(bar) }),
                  abs(item.frame.midY - bar.midY) < max(item.frame.height, bar.height),
                  CGPreflightPostEventAccess(), NSEvent.pressedMouseButtons == 0,
                  NSEvent.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else {
                failedBundles.insert(original.bundle)
                continue
            }
            let source = CGPoint(x: item.frame.midX, y: item.frame.midY)
            let destination = CGPoint(x: side == .left ? bar.minX - 8 : bar.maxX + 8, y: bar.midY)
            guard displays.contains(where: { $0.contains(destination) }) else {
                failedBundles.insert(original.bundle)
                continue
            }
            guard await NativePointer.drag(from: source, to: destination) else {
                restoreFocus = false
                failedBundles.insert(original.bundle)
                break
            }
            restoreFocus = true
            // Closed-loop verification: confirm the moved item settled on the target side of Bar.
            var settled = false
            for _ in 0..<4 {
                try? await Task.sleep(for: .milliseconds(80))
                guard !Task.isCancelled, let currentBar = anchor() else { break }
                if let updated = await scan(original.bundle).first(where: { $0.id == original.id && $0.isVisibleOnBar }) {
                    let onSide = side == .left ? updated.frame.maxX <= currentBar.minX + 1 : updated.frame.minX >= currentBar.maxX - 1
                    if onSide && abs(updated.frame.midX - source.x) > 1 {
                        settled = true
                        break
                    }
                }
            }
            if !settled {
                Logger(subsystem: "com.liuchong.bar", category: "Ordering").info("Single-step placement did not confirm shift for \(original.bundle, privacy: .public)")
            }
        }

        fresh = await refreshAll()
        if let bar = anchor() {
            if matches(bar, map: fresh) { return [] }
            let positions = items.enumerated().map { index, original in
                "\(index):\(fresh[original.id]?.frame.minX ?? -1):\(fresh[original.id]?.frame.width ?? 0)"
            }.joined(separator: ",")
            Logger(subsystem: "com.liuchong.bar", category: "Ordering").notice("Order mismatch \(side.rawValue, privacy: .public) bar=\(bar.minX)-\(bar.maxX) entries=\(positions, privacy: .public)")
        }
        return failedBundles.isEmpty ? Set(items.map(\.bundle)) : failedBundles
    }

    private static func displayFrames() -> [CGRect] {
        NSScreen.screens.compactMap { screen in
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            return CGDisplayBounds(id.uint32Value)
        }
    }
}
