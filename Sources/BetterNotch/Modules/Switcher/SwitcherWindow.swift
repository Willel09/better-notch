import AppKit
import ApplicationServices

struct SwitcherWindow: Identifiable {
    enum ID: Hashable, Sendable {
        case window(CGWindowID)
        case accessibility(SwitcherAXWindow.ID)
    }

    let id: ID
    let pid: pid_t
    let frame: CGRect
    let isOnScreen: Bool
    let appName: String
    let icon: NSImage?
    var title: String
    var minimized: Bool

    var windowID: CGWindowID? {
        if case .window(let number) = id { return number }
        return nil
    }

    var displayTitle: String { title.isEmpty ? appName : title }

    init(axWindow: SwitcherAXWindow, app: NSRunningApplication) {
        id = .accessibility(axWindow.id)
        pid = axWindow.id.pid
        frame = axWindow.frame ?? .null
        isOnScreen = false
        appName = app.localizedName ?? "Window"
        icon = app.icon
        title = axWindow.title
        minimized = axWindow.minimized
    }

    private init(number: CGWindowID, pid: pid_t, frame: CGRect, isOnScreen: Bool, title: String,
                 owner: String?, app: NSRunningApplication) {
        id = .window(number)
        self.pid = pid
        self.frame = frame
        self.isOnScreen = isOnScreen
        appName = app.localizedName ?? owner ?? "Window"
        icon = app.icon
        self.title = title
        minimized = false
    }

    static func hasUsableSize(_ frame: CGRect) -> Bool {
        frame.width >= 100 && frame.height >= 70
    }

    static func list(allSpaces: Bool, apps: [pid_t: NSRunningApplication]) -> [Self] {
        let scope: CGWindowListOption = allSpaces ? .optionAll : .optionOnScreenOnly
        let list = CGWindowListCopyWindowInfo([scope, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.compactMap { info in
            guard info[kCGWindowLayer as String] as? Int == 0,
                  let number = info[kCGWindowNumber as String] as? CGWindowID,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t, let app = apps[pid],
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds),
                  hasUsableSize(frame) else { return nil }
            return Self(number: number, pid: pid, frame: frame,
                        isOnScreen: !allSpaces || (info[kCGWindowIsOnscreen as String] as? Bool == true),
                        title: info[kCGWindowName as String] as? String ?? "",
                        owner: info[kCGWindowOwnerName as String] as? String, app: app)
        }
    }
}

struct SwitcherAXWindow: Sendable {
    struct ID: Hashable, Sendable {
        let pid: pid_t
        let index: Int
    }

    let id: ID
    let title: String
    let frame: CGRect?
    let minimized: Bool
}

enum SwitcherAccessibility {
    static func list(pids: [pid_t]) async -> [pid_t: [SwitcherAXWindow]] {
        var result: [pid_t: [SwitcherAXWindow]] = [:]
        for start in stride(from: 0, to: pids.count, by: 8) {
            guard !Task.isCancelled else { break }
            await withTaskGroup(of: (pid_t, [SwitcherAXWindow]).self) { group in
                for pid in pids[start..<min(start + 8, pids.count)] {
                    group.addTask { (pid, snapshots(pid: pid, app: appElement(pid)).map(\.window)) }
                }
                for await (pid, windows) in group { result[pid] = windows }
            }
        }
        return result
    }

    static func matches(title: String, frame: CGRect, in windows: [SwitcherAXWindow]) -> [SwitcherAXWindow] {
        let ranked = windows.compactMap { window -> (window: SwitcherAXWindow, score: Int, distance: CGFloat)? in
            let titleMatches = !title.isEmpty && title == window.title
            let distance: CGFloat
            if let other = window.frame, !frame.isNull {
                distance = abs(other.minX - frame.minX) + abs(other.minY - frame.minY)
                    + abs(other.width - frame.width) + abs(other.height - frame.height)
            } else {
                distance = .infinity
            }
            let frameMatches = distance <= 12
            guard titleMatches || frameMatches else { return nil }
            let score = (frameMatches ? 2 : 0) + (titleMatches ? 1 : 0)
            return (window, score, distance)
        }
        return ranked.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.distance < rhs.distance
        }.map(\.window)
    }

    static func activate(pid: pid_t, title: String, frame: CGRect, id: SwitcherWindow.ID, needsActivation: Bool) {
        guard !Task.isCancelled else { return }
        let app = appElement(pid)
        let candidates = snapshots(pid: pid, app: app)
        let ranked = matches(title: title, frame: frame, in: candidates.map(\.window))
        let first = ranked.first
        let best: SwitcherAXWindow.ID?
        if case .accessibility(let original) = id,
           let previous = candidates.first(where: { $0.window.id == original })?.window,
           (previous.title == first?.title && previous.frame == first?.frame
            || (first == nil && title.isEmpty && frame.isNull && previous.title.isEmpty && previous.frame == nil)) {
            best = original
        } else {
            best = first?.id
        }
        guard !Task.isCancelled else { return }
        if needsActivation {
            AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        }
        guard let match = candidates.first(where: { $0.window.id == best }), !Task.isCancelled else { return }
        if match.window.minimized {
            AXUIElementSetAttributeValue(match.element, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }
        AXUIElementPerformAction(match.element, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(match.element, kAXMainAttribute as CFString, kCFBooleanTrue)
    }

    private static func appElement(_ pid: pid_t) -> AXUIElement {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        return app
    }

    private static func snapshots(pid: pid_t, app: AXUIElement) -> [(element: AXUIElement, window: SwitcherAXWindow)] {
        guard !Task.isCancelled,
              let elements = attribute(kAXWindowsAttribute, of: app) as? [AXUIElement] else { return [] }
        return elements.enumerated().compactMap { index, element in
            guard !Task.isCancelled else { return nil }
            let keys = [kAXTitleAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXMinimizedAttribute]
            var raw: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(element, keys as CFArray, [], &raw) == .success,
                  let attributes = raw as? [Any], attributes.count == keys.count else { return nil }
            var position = CGPoint.zero
            var size = CGSize.zero
            let hasPosition = readValue(attributes[1] as CFTypeRef, type: .cgPoint, into: &position)
            let hasSize = readValue(attributes[2] as CFTypeRef, type: .cgSize, into: &size)
            let frame = hasPosition && hasSize ? CGRect(origin: position, size: size) : nil
            let window = SwitcherAXWindow(id: .init(pid: pid, index: index),
                                          title: attributes[0] as? String ?? "",
                                          frame: frame, minimized: attributes[3] as? Bool ?? false)
            return (element, window)
        }
    }

    private static func readValue<T>(_ value: CFTypeRef, type: AXValueType, into result: inout T) -> Bool {
        guard CFGetTypeID(value) == AXValueGetTypeID() else { return false }
        let axValue = unsafeDowncast(value, to: AXValue.self)
        return withUnsafeMutablePointer(to: &result) { AXValueGetValue(axValue, type, $0) }
    }

    private static func attribute(_ name: String, of element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }
}
