import AppKit
import ApplicationServices
import os

struct SystemDialogCapture: Equatable {
    let id: UInt64
    let systemOwned: Bool

    static let keys: Set<RemoteKey> = [.up, .down, .left, .right, .ok]
}

private enum SystemDialogAccessibility {
    struct Desktop: Sendable {
        let frontPID: pid_t?
        let systemPIDs: Set<pid_t>
        let screens: [CGRect]
    }

    struct Button: @unchecked Sendable {
        let element: AXUIElement
        let title: String
        let frame: CGRect

        func matches(_ other: Self) -> Bool {
            CFEqual(element, other.element) && title == other.title && frame == other.frame
        }
    }

    // References cross the AX queue only for CFEqual and display metadata on the main actor.
    struct Dialog: @unchecked Sendable {
        let pid: pid_t
        let element: AXUIElement
        let systemOwned: Bool
        let windowLayer: Int?
        let buttons: [Button]

        func matches(_ other: Self) -> Bool { pid == other.pid && CFEqual(element, other.element) }
    }

    static func isDialog(role: String, subrole: String, modal: Bool) -> Bool {
        role == kAXSheetRole || role == kAXDialogSubrole ||
            (role == kAXWindowRole && (subrole == kAXDialogSubrole || subrole == kAXSystemDialogSubrole || modal))
    }

    private struct Inspection {
        let deadline = ProcessInfo.processInfo.systemUptime + 0.24
        var hasTime: Bool { ProcessInfo.processInfo.systemUptime < deadline }

        func attribute(_ element: AXUIElement, _ name: String, setTimeout: Bool = true) -> CFTypeRef? {
            guard hasTime else { return nil }
            if setTimeout { AXUIElementSetMessagingTimeout(element, 0.04) }
            var result: CFTypeRef?
            return AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success ? result : nil
        }

        func element(_ parent: AXUIElement, _ name: String, setTimeout: Bool = true) -> AXUIElement? {
            guard let value = attribute(parent, name, setTimeout: setTimeout),
                  CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            return (value as! AXUIElement)
        }

        func children(_ parent: AXUIElement, _ name: String = kAXChildrenAttribute) -> [AXUIElement] {
            guard hasTime else { return [] }
            AXUIElementSetMessagingTimeout(parent, 0.04)
            var result: CFArray?
            guard AXUIElementCopyAttributeValues(parent, name as CFString, 0, 48, &result) == .success else { return [] }
            return result as? [AXUIElement] ?? []
        }

        func string(_ node: AXUIElement, _ name: String) -> String { attribute(node, name) as? String ?? "" }

        func visible(_ node: AXUIElement) -> Bool {
            (attribute(node, "AXHidden") as? Bool) != true && (attribute(node, "AXVisible") as? Bool) != false
        }

        func frame(_ node: AXUIElement) -> CGRect? {
            guard let rawPosition = attribute(node, kAXPositionAttribute),
                  let rawSize = attribute(node, kAXSizeAttribute),
                  CFGetTypeID(rawPosition) == AXValueGetTypeID(), CFGetTypeID(rawSize) == AXValueGetTypeID()
            else { return nil }
            var position = CGPoint.zero, size = CGSize.zero
            guard AXValueGetValue(rawPosition as! AXValue, .cgPoint, &position),
                  AXValueGetValue(rawSize as! AXValue, .cgSize, &size),
                  position.x.isFinite, position.y.isFinite, size.width.isFinite, size.height.isFinite,
                  size.width >= 3, size.height >= 3 else { return nil }
            return CGRect(origin: position, size: size)
        }

        func hasPress(_ button: AXUIElement) -> Bool {
            guard hasTime else { return false }
            var actions: CFArray?
            return AXUIElementCopyActionNames(button, &actions) == .success &&
                (actions as? [String])?.contains(kAXPressAction) == true
        }

        func popup(in window: AXUIElement) -> AXUIElement? {
            guard (attribute(window, kAXMinimizedAttribute) as? Bool) != true else { return nil }
            var root = window
            for _ in 0..<4 {
                let advertised = children(root, "AXSheets")
                let sheets = advertised.isEmpty
                    ? children(root).filter { string($0, kAXRoleAttribute) == kAXSheetRole }
                    : advertised
                guard let sheet = sheets.reversed().first(where: { visible($0) && frame($0) != nil }),
                      !CFEqual(root, sheet) else { break }
                root = sheet
            }
            let role = string(root, kAXRoleAttribute)
            let subrole = string(root, kAXSubroleAttribute)
            let modal = role == kAXWindowRole && (attribute(root, kAXModalAttribute) as? Bool) == true
            return SystemDialogAccessibility.isDialog(role: role, subrole: subrole, modal: modal)
                && visible(root) ? root : nil
        }

        func buttons(in root: AXUIElement, bounds: CGRect, screens: [CGRect]) -> [Button] {
            let roles = [kAXButtonRole, kAXCheckBoxRole, kAXRadioButtonRole]
            let groups = [kAXGroupRole, kAXLayoutAreaRole, kAXRadioGroupRole, kAXSplitGroupRole, "AXUnknown"]
            let windowControls = [kAXCloseButtonSubrole, kAXMinimizeButtonSubrole, kAXZoomButtonSubrole, kAXFullScreenButtonSubrole]
            var found: [Button] = []
            var remaining = 90
            func visit(_ node: AXUIElement, depth: Int) {
                guard depth <= 8, remaining > 0, hasTime else { return }
                remaining -= 1
                let role = string(node, kAXRoleAttribute)
                if groups.contains(role) {
                    if visible(node) { children(node).forEach { visit($0, depth: depth + 1) } }
                    return
                }
                guard roles.contains(role), visible(node),
                      !windowControls.contains(string(node, kAXSubroleAttribute)),
                      (attribute(node, kAXEnabledAttribute) as? Bool) != false,
                      let rect = frame(node), bounds.contains(CGPoint(x: rect.midX, y: rect.midY)),
                      screens.contains(where: { $0.intersects(rect) }), hasPress(node),
                      !found.contains(where: { CFEqual($0.element, node) }) else { return }
                let title = string(node, kAXTitleAttribute)
                let label = title.isEmpty ? string(node, kAXDescriptionAttribute) : title
                found.append(Button(element: node, title: label.isEmpty ? "按钮" : label, frame: rect))
            }
            // Default/Cancel can be advertised outside AXChildren; include them exactly once.
            for name in [kAXCancelButtonAttribute, kAXDefaultButtonAttribute] {
                if let button = element(root, name) { visit(button, depth: 0) }
            }
            children(root).forEach { visit($0, depth: 0) }
            return found
        }

        func dialog(in window: AXUIElement, pid: pid_t, desktop: Desktop, layer: Int? = nil) -> Dialog? {
            guard let root = popup(in: window), let bounds = frame(root),
                  desktop.screens.contains(where: { $0.intersects(bounds) }) else { return nil }
            let systemOwned = desktop.systemPIDs.contains(pid) ||
                string(root, kAXSubroleAttribute) == kAXSystemDialogSubrole
            return Dialog(pid: pid, element: root, systemOwned: systemOwned, windowLayer: layer,
                          buttons: buttons(in: root, bounds: bounds, screens: desktop.screens))
        }

        /// Some system agents keep the original application focused. Match a visible,
        /// frontmost agent window by PID and bounds before examining its AX role.
        func floatingSystemDialog(_ desktop: Desktop) -> Dialog? {
            guard !desktop.systemPIDs.isEmpty, hasTime,
                  let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                    as? [[String: Any]] else { return nil }
            for row in windows.prefix(32) {
                guard let pid = (row[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                      let layer = (row[kCGWindowLayer as String] as? NSNumber)?.intValue else { continue }
                guard desktop.systemPIDs.contains(pid), hasTime else {
                    if pid == desktop.frontPID && layer == 0 { break }
                    continue
                }
                guard let rawBounds = row[kCGWindowBounds as String] as? NSDictionary,
                      let visibleFrame = CGRect(dictionaryRepresentation: rawBounds),
                      visibleFrame.width >= 60, visibleFrame.height >= 40,
                      layer <= CGWindowLevelForKey(.screenSaverWindow),
                      ((row[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1) > 0 else { continue }
                let app = AXUIElementCreateApplication(pid)
                for window in children(app, kAXWindowsAttribute) {
                    guard let bounds = frame(window), SystemDialogAccessibility.matchesWindow(bounds, visibleFrame)
                    else { continue }
                    if let dialog = dialog(in: window, pid: pid, desktop: desktop, layer: layer) { return dialog }
                }
                if pid == desktop.frontPID && layer == 0 { break }
            }
            return nil
        }
    }

    static func matchesWindow(_ accessibility: CGRect, _ windowServer: CGRect) -> Bool {
        // Window Server includes the drop shadow for agents such as loginwindow;
        // AX describes the inner bounds. Their centers must still coincide.
        abs(accessibility.midX - windowServer.midX) <= 3 && abs(accessibility.midY - windowServer.midY) <= 3
            && (-3...192).contains(windowServer.width - accessibility.width)
            && (-3...192).contains(windowServer.height - accessibility.height)
    }

    static func inspect(_ desktop: Desktop) -> Dialog? {
        guard AXIsProcessTrusted() else { return nil }
        let inspection = Inspection()
        // Do not change the process-wide AX messaging timeout used by other features.
        if let dialog = inspection.floatingSystemDialog(desktop) { return dialog }
        let system = AXUIElementCreateSystemWide()
        let focused = inspection.element(system, kAXFocusedApplicationAttribute, setTimeout: false)
        var pid: pid_t = 0
        if let focused, AXUIElementGetPid(focused, &pid) == .success,
           let window = inspection.element(focused, kAXFocusedWindowAttribute) {
            return inspection.dialog(in: window, pid: pid, desktop: desktop)
        }
        guard pid == 0 || desktop.frontPID == pid, let front = desktop.frontPID else { return nil }
        let app = AXUIElementCreateApplication(front)
        guard let window = inspection.element(app, kAXFocusedWindowAttribute) else { return nil }
        return inspection.dialog(in: window, pid: front, desktop: desktop)
    }

    private static func buttonRows(_ frames: [CGRect]) -> [[Int]] {
        var rows: [[Int]] = []
        for index in frames.indices.sorted(by: { (frames[$0].midY, $0) < (frames[$1].midY, $1) }) {
            if let first = rows.last?.first, sameRow(frames[first], frames[index]) {
                rows[rows.count - 1].append(index)
            } else {
                rows.append([index])
            }
        }
        return rows.map { row in row.sorted { (frames[$0].midX, $0) < (frames[$1].midX, $1) } }
    }

    private static func sameRow(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.midY - b.midY) <= min(12, a.height / 2, b.height / 2)
    }

    static func samePosition(_ a: CGRect, _ b: CGRect) -> Bool {
        sameRow(a, b) && abs(a.midX - b.midX) <= 3
    }

    static func nextIndex(_ current: Int?, direction: RemoteKey, frames: [CGRect]) -> Int? {
        let horizontal = direction == .left || direction == .right
        guard !frames.isEmpty, horizontal || direction == .up || direction == .down else { return nil }
        if frames.count == 1 { return current == 0 ? nil : 0 }
        let rows = buttonRows(frames)
        let backwards = direction == .left || direction == .up

        // AX occasionally reports overlapping controls whose horizontal order cannot
        // be recovered from position. Keep sequential navigation for those layouts.
        if rows.contains(where: { row in
            zip(row, row.dropFirst()).contains { samePosition(frames[$0], frames[$1]) }
        }) {
            let ordered = rows.flatMap { $0 }
            guard let position = ordered.firstIndex(where: { $0 == current }) else {
                return backwards ? ordered.first : ordered.last
            }
            let offset = backwards ? ordered.count - 1 : 1
            return ordered[(position + offset) % ordered.count]
        }

        guard let current, let rowIndex = rows.firstIndex(where: { $0.contains(current) }) else {
            if horizontal {
                guard let row = rows.first(where: { $0.count > 1 }) else { return nil }
                return backwards ? row.first : row.last
            }
            guard rows.count > 1 else { return nil }
            return backwards ? rows.first?.first : rows.last?.first
        }
        let step = backwards ? -1 : 1
        if horizontal {
            let row = rows[rowIndex]
            guard let column = row.firstIndex(of: current), row.indices.contains(column + step) else { return nil }
            return row[column + step]
        }
        guard rows.indices.contains(rowIndex + step) else { return nil }
        let x = frames[current].midX
        return rows[rowIndex + step].min { abs(frames[$0].midX - x) < abs(frames[$1].midX - x) }
    }
}

@MainActor
final class SystemDialogNavigation {
    private typealias AX = SystemDialogAccessibility
    var onCaptureChanged: ((SystemDialogCapture?) -> Void)?
    var isActive: Bool { dialog != nil }

    private let highlight = NavigationFocusOverlay()
    private let queue = DispatchQueue(label: "com.miremote.system-dialog", qos: .userInitiated)
    private let intent = OSAllocatedUnfairLock(initialState: UInt64(0))
    private var dialog: AX.Dialog?
    private var selected: AX.Button?
    private var timer: Timer?
    private var observer: NSObjectProtocol?
    private var isRefreshing = false
    private var enabled = false
    private var generation: UInt64 = 0
    private var revision: UInt64 = 0

    private static let systemAgents: Set<String> = [
        "com.apple.CoreServicesUIAgent", "com.apple.SecurityAgent", "com.apple.UserNotificationCenter",
        "com.apple.UserNotificationCenterAgent", "com.apple.loginwindow", "com.apple.systemuiserver",
    ]

    func setEnabled(_ value: Bool) {
        guard enabled != value else { return }
        enabled = value
        generation &+= 1
        if value {
            observer = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.invalidate() }
            }
            let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
            timer.tolerance = 0.05
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
            refresh()
        } else {
            timer?.invalidate()
            timer = nil
            if let observer { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
            observer = nil
            receive(nil)
            highlight.stop()
        }
    }

    func invalidate() {
        generation &+= 1
        receive(nil)
        refresh()
    }

    private func desktop() -> AX.Desktop {
        let workspace = NSWorkspace.shared
        let agents = workspace.runningApplications.filter {
            guard let id = $0.bundleIdentifier, let path = $0.bundleURL?.path else { return false }
            return Self.systemAgents.contains(id) && path.hasPrefix("/System/Library/")
        }
        return AX.Desktop(frontPID: workspace.frontmostApplication?.processIdentifier,
                          systemPIDs: Set(agents.map(\.processIdentifier)),
                          screens: NavigationFocusOverlay.axScreenFrames)
    }

    private func refresh() {
        guard enabled, !isRefreshing else { return }
        isRefreshing = true
        let desktop = desktop(), generation = generation
        queue.async { [weak self] in
            let latest = AX.inspect(desktop)
            DispatchQueue.main.async {
                guard let self else { return }
                self.isRefreshing = false
                guard self.enabled, self.generation == generation else { self.refresh(); return }
                self.receive(latest)
            }
        }
    }

    private func receive(_ latest: AX.Dialog?) {
        let unchanged = latest.flatMap { current in dialog.map { $0.matches(current) } } == true
        let previous = dialog
        dialog = latest
        if !unchanged {
            clearSelection()
            if previous != nil || latest != nil {
                revision &+= 1
                onCaptureChanged?(latest.map { SystemDialogCapture(id: revision, systemOwned: $0.systemOwned) })
            }
        } else if let selected, latest?.buttons.contains(where: { $0.matches(selected) }) != true {
            clearSelection()
        }
    }

    private func clearSelection() {
        intent.withLock { $0 &+= 1 }
        selected = nil
        highlight.hide()
    }

    func handle(_ key: RemoteKey, captureID: UInt64) {
        guard enabled, captureID == revision, let dialog else { return }
        if key == .ok {
            guard let selected else { return }
            clearSelection()
            let desktop = desktop()
            let intent = intent
            let revision = intent.withLock { $0 }
            let deadline = ProcessInfo.processInfo.systemUptime + 0.55
            queue.async {
                guard intent.withLock({ $0 }) == revision,
                      let actual = AX.inspect(desktop), actual.matches(dialog),
                      let button = actual.buttons.first(where: { $0.matches(selected) }),
                      ProcessInfo.processInfo.systemUptime < deadline,
                      intent.withLock({ $0 }) == revision else { return }
                AXUIElementPerformAction(button.element, kAXPressAction as CFString)
            }
            return
        }
        let index = dialog.buttons.firstIndex { button in selected.map { $0.matches(button) } ?? false }
        guard let next = AX.nextIndex(index, direction: key, frames: dialog.buttons.map(\.frame)) else { return }
        clearSelection()
        let button = dialog.buttons[next]
        selected = button
        let level = NSWindow.Level(rawValue: max(NSWindow.Level.popUpMenu.rawValue, (dialog.windowLayer ?? 0) + 1))
        highlight.showDialogTarget(button.frame, level: level)
    }

    nonisolated static func selfCheck() -> Bool {
        let lowerRight = CGRect(x: 70, y: 40, width: 20, height: 14)
        let upperRight = CGRect(x: 70, y: 0, width: 20, height: 14)
        let upperLeft = CGRect(x: 4, y: 3, width: 25, height: 14)
        let vertical = [lowerRight, upperLeft, CGRect(x: 78, y: 70, width: 20, height: 14)]
        let horizontal = [upperRight, upperLeft]
        let grid = [lowerRight, upperLeft, upperRight]
        let ambiguous = [upperLeft, upperLeft, upperLeft]
        return AX.isDialog(role: "AXWindow", subrole: "AXSystemDialog", modal: false)
            && AX.isDialog(role: "AXWindow", subrole: "AXDialog", modal: false)
            && AX.isDialog(role: "AXWindow", subrole: "", modal: true)
            && AX.isDialog(role: "AXSheet", subrole: "", modal: false)
            && !AX.isDialog(role: "AXWindow", subrole: "AXStandardWindow", modal: false)
            && !AX.isDialog(role: "AXGroup", subrole: "", modal: true)
            && AX.matchesWindow(CGRect(x: 830, y: 215, width: 260, height: 310),
                                CGRect(x: 755, y: 140, width: 410, height: 460))
            && !AX.matchesWindow(CGRect(x: 810, y: 215, width: 260, height: 310),
                                 CGRect(x: 755, y: 140, width: 410, height: 460))
            && AX.nextIndex(nil, direction: .up, frames: vertical) == 1
            && AX.nextIndex(nil, direction: .down, frames: vertical) == 2
            && AX.nextIndex(2, direction: .up, frames: vertical) == 0
            && AX.nextIndex(0, direction: .down, frames: vertical) == 2
            && AX.nextIndex(0, direction: .left, frames: vertical) == nil
            && AX.nextIndex(0, direction: .right, frames: vertical) == nil
            && AX.nextIndex(2, direction: .down, frames: vertical) == nil
            && AX.nextIndex(nil, direction: .left, frames: horizontal) == 1
            && AX.nextIndex(1, direction: .right, frames: horizontal) == 0
            && AX.nextIndex(0, direction: .up, frames: horizontal) == nil
            && AX.nextIndex(nil, direction: .down, frames: horizontal) == nil
            && AX.nextIndex(2, direction: .down, frames: grid) == 0
            && AX.nextIndex(0, direction: .up, frames: grid) == 2
            && AX.nextIndex(1, direction: .right, frames: grid) == 2
            && AX.nextIndex(0, direction: .right, frames: grid) == nil
            && AX.nextIndex(1, direction: .up, frames: ambiguous) == 0
            && AX.nextIndex(1, direction: .down, frames: ambiguous) == 2
            && AX.nextIndex(1, direction: .left, frames: ambiguous) == 0
            && AX.nextIndex(1, direction: .right, frames: ambiguous) == 2
            && AX.nextIndex(nil, direction: .up, frames: [upperLeft]) == 0
            && AX.nextIndex(nil, direction: .left, frames: []) == nil
    }
}
