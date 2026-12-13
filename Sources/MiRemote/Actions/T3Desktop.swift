import AppKit
import ApplicationServices

/// Short-lived handle to the T3 window that opened the remote panel. Never type
/// a prompt or create a server thread to simulate opening an empty draft.
@MainActor
final class T3Desktop {
    private let app: AXUIElement
    private let window: AXUIElement
    private let web: AXUIElement
    private let pid: pid_t

    init?() {
        guard AXIsProcessTrusted(), let front = NSWorkspace.shared.frontmostApplication,
              front.bundleIdentifier == ChatDesktop.t3.rawValue else { return nil }
        pid = front.processIdentifier
        app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.05)
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        guard let win = Self.element(app, kAXFocusedWindowAttribute),
              let area = Self.find(win, limit: 50, matching: { Self.role($0) == "AXWebArea" }).first else { return nil }
        window = win
        web = area
    }

    private var current: Bool {
        guard !Task.isCancelled, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let live = Self.element(app, kAXFocusedWindowAttribute), CFEqual(live, window),
              let owner = Self.element(web, kAXWindowAttribute), CFEqual(owner, window),
              (Self.value(window, "AXSheets") as? [AXUIElement] ?? []).isEmpty else { return false }
        return true
    }

    // A renderer may keep the same editor AX element across thread switches.
    // Pin the route as well as the window while dictation is in progress.
    static func route(containing editor: AXUIElement) -> String? {
        var node = editor
        for _ in 0..<32 {
            if role(node) == "AXWebArea" { return route(of: node) }
            guard let parent = element(node, kAXParentAttribute) else { break }
            node = parent
        }
        return nil
    }

    private var route: String? { Self.route(of: web) }

    private static func route(of web: AXUIElement) -> String? {
        let value = Self.value(web, kAXURLAttribute)
        let url = (value as? URL) ?? (value as? String).flatMap(URL.init(string:))
        return url?.fragment?.components(separatedBy: "?").first?.removingPercentEncoding
    }

    func selectedThread(environment: String) -> String? {
        guard current, let path = route?.split(separator: "/"), path.count == 2, path[0] == environment else { return nil }
        return String(path[1])
    }

    func open(_ link: URL) async -> Bool {
        guard current, let url = NSRunningApplication(processIdentifier: pid)?.bundleURL,
              link.scheme == "t3code", link.host == "threads" else { return false }
        do {
            let launched = try await NSWorkspace.shared.open([link], withApplicationAt: url, configuration: .init())
            guard launched.processIdentifier == pid, link.pathComponents.count == 3 else { return false }
            for _ in 0..<25 {
                guard current else { return false }
                if selectedThread(environment: link.pathComponents[1]) == link.pathComponents[2] { return true }
                try? await Task.sleep(for: .milliseconds(80))
            }
            return false
        } catch { return false }
    }

    private static func value(_ node: AXUIElement, _ key: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(node, key as CFString, &result) == .success else { return nil }
        return result
    }
    private static func element(_ node: AXUIElement, _ key: String) -> AXUIElement? {
        guard let raw = value(node, key), CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(raw, to: AXUIElement.self)
    }
    private static func role(_ node: AXUIElement) -> String { value(node, kAXRoleAttribute) as? String ?? "" }
    private static func label(_ node: AXUIElement) -> String {
        for key in [kAXTitleAttribute, kAXDescriptionAttribute, "AXPlaceholderValue"] {
            if let text = value(node, key) as? String, !text.isEmpty { return text }
        }
        return ""
    }
    private static func children(_ node: AXUIElement) -> [AXUIElement] {
        value(node, kAXChildrenAttribute) as? [AXUIElement] ?? []
    }

    private static func find(_ root: AXUIElement, limit: Int = 500,
                             matching: (AXUIElement) -> Bool) -> [AXUIElement] {
        let deadline = ProcessInfo.processInfo.systemUptime + 0.35
        var pending = [root], found = [AXUIElement]()
        var seen = Set<AXUIElement>()
        while let node = pending.popLast() {
            guard seen.count < limit, ProcessInfo.processInfo.systemUptime < deadline else { return [] }
            guard seen.insert(node).inserted else { continue }
            if matching(node) { found.append(node); continue }
            let role = role(node)
            if ["AXStaticText", "AXTextArea", "AXTextField", "AXLink"].contains(role) { continue }
            if role == "AXGroup", !CFEqual(root, node),
               ["Conversation", "对话", "Threads", "会话"].contains(label(node)) { continue }
            pending.append(contentsOf: children(node).reversed())
        }
        return found
    }

    private func press(_ node: AXUIElement) -> Bool {
        guard current, let owner = Self.element(node, kAXWindowAttribute), CFEqual(owner, window),
              Self.value(node, kAXEnabledAttribute) as? Bool == true, current else { return false }
        return AXUIElementPerformAction(node, kAXPressAction as CFString) == .success
    }

    private func sidebarButton(_ names: [String]) -> AXUIElement? {
        let sidebars = Self.find(web) { Self.role($0) == "AXGroup" && ["Threads", "会话"].contains(Self.label($0)) }
        guard sidebars.count == 1 else { return nil }
        let buttons = Self.find(sidebars[0]) { Self.role($0) == "AXButton" && names.contains(Self.label($0)) }
        return buttons.count == 1 ? buttons[0] : nil
    }

    func checkForUpdates() -> Bool {
        guard let button = sidebarButton(["Check for updates", "检查更新"]) else { return false }
        return press(button)
    }

    func newDraft(project: String?) async -> String? {
        guard let button = sidebarButton(["New thread", "新建会话"]), press(button) else {
            return "请展开 T3 Code 侧栏并确认可以新建会话。"
        }
        for _ in 0..<16 {
            try? await Task.sleep(for: .milliseconds(70))
            guard current else { return "T3 Code 窗口已切换。" }
            guard route?.hasPrefix("/draft/") == true else { continue }
            guard let project else { return nil }
            let pickers = Self.find(web) { node in
                guard Self.role(node) == "AXComboBox", let parent = Self.element(node, kAXParentAttribute) else { return false }
                return Self.role(parent) == "AXHeading"
            }
            guard pickers.count == 1 else { continue }
            if Self.label(pickers[0]) == project { return nil }
            guard press(pickers[0]) else { break }
            for _ in 0..<10 {
                try? await Task.sleep(for: .milliseconds(60))
                guard current else { break }
                let searches = Self.find(web) { Self.role($0) == "AXComboBox" && ["Search projects", "搜索项目"].contains(Self.label($0)) }
                guard searches.count == 1, let parent = Self.element(searches[0], kAXParentAttribute),
                      let list = Self.children(parent).first(where: { Self.role($0) == "AXListBox" }) else { continue }
                let rows = Self.find(list) { Self.label($0) == project && Self.role($0) != "AXGroup" }
                guard rows.count == 1, press(rows[0]) else { break }
                for _ in 0..<10 {
                    try? await Task.sleep(for: .milliseconds(60))
                    guard current, route?.hasPrefix("/draft/") == true else { break }
                    if Self.label(pickers[0]) == project { return nil }
                }
                break
            }
            break
        }
        return "未能确认新草稿的项目，请在 T3 Code 中选择。"
    }

    private var modelButton: AXUIElement?
    private var pickerRoute: String?
    private var pickerRoot: AXUIElement?
    private var effortRows: [AXUIElement] = []
    private var cursor = 0
    private let highlight = NavigationFocusOverlay()

    /// Depending on attachment support, T3 exposes the attachment trigger as
    /// either a regular button or a popup. Only the adjacent model popup qualifies.
    nonisolated static func modelIndex(in controls: [(role: String, label: String)]) -> Int? {
        let attachments = ["Attach files or a folder", "添加文件或文件夹", "Attach files", "添加文件",
                           "Add attachment", "Add attachments", "添加附件"]
        let matches = controls.indices.filter { index in
            let control = controls[index]
            guard ["AXButton", "AXPopUpButton"].contains(control.role), attachments.contains(control.label),
                  controls.indices.contains(index + 1) else { return false }
            let next = controls[index + 1]
            return next.role == "AXPopUpButton" && !next.label.isEmpty
                && !next.label.hasPrefix("权限") && !next.label.hasPrefix("Permissions")
        }
        return matches.count == 1 ? matches[0] + 1 : nil
    }

    func beginPicker(effort: Bool) async -> Bool {
        guard current, let route else { return false }
        let editors = Self.find(web) { Self.role($0) == "AXTextArea" && CodexConversationControls.t3Editor(Self.label($0)) }
        guard editors.count == 1 else { return false }
        var parent = Self.element(editors[0], kAXParentAttribute)
        for _ in 0..<6 {
            guard let group = parent else { return false }
            let siblings = Self.children(group)
            let controls = siblings.filter { ["AXPopUpButton", "AXButton"].contains(Self.role($0)) }
            if let index = Self.modelIndex(in: controls.map({ (Self.role($0), Self.label($0)) })) {
                let picker = controls[index]
                guard current, self.route == route, press(picker) else { return false }
                modelButton = picker
                pickerRoute = route
                break
            }
            parent = Self.element(group, kAXParentAttribute)
        }
        guard modelButton != nil else { return false }
        for _ in 0..<12 {
            try? await Task.sleep(for: .milliseconds(60))
            guard current, self.route == route else { return false }
            let searches = Self.find(web) {
                Self.role($0) == "AXComboBox" && ["Search models...", "Search models…", "搜索模型…", "搜索模型..."].contains(Self.label($0))
            }
            guard searches.count == 1, let root = Self.element(searches[0], kAXParentAttribute),
                  Self.children(root).contains(where: { Self.role($0) == "AXListBox" }) else { continue }
            pickerRoot = root
            if !effort { return true }
            let groups = Self.find(root) { Self.role($0) == "AXRadioGroup" && ["Reasoning", "推理", "思考强度", "推理强度"].contains(Self.label($0)) }
            guard groups.count == 1 else { break }
            effortRows = Self.children(groups[0]).filter { Self.role($0) == "AXRadioButton" && Self.value($0, kAXEnabledAttribute) as? Bool == true }
            guard !effortRows.isEmpty else { break }
            cursor = effortRows.firstIndex { (Self.value($0, kAXValueAttribute) as? NSNumber)?.boolValue == true } ?? 0
            return showEffort()
        }
        return false
    }

    private func showEffort() -> Bool {
        let row = effortRows[cursor]
        guard let p = Self.value(row, kAXPositionAttribute), let s = Self.value(row, kAXSizeAttribute),
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return false }
        var point = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &point), AXValueGetValue(s as! AXValue, .cgSize, &size),
              size.width > 0, size.height > 0 else { return false }
        highlight.showTarget(CGRect(origin: point, size: size))
        return true
    }

    /// The model list owns arrow navigation. Confirm only the focused option
    /// inside this exact list, never send a blind Return to the chat editor.
    func handlePicker(_ key: RemoteKey) -> Bool {
        guard current, route == pickerRoute, let root = pickerRoot,
              let list = Self.children(root).first(where: { Self.role($0) == "AXListBox" }) else { return false }
        if !effortRows.isEmpty {
            if key == .ok {
                if !press(effortRows[cursor]) { CodexNavigation.showNotice("未能选择思考强度，请在 T3 Code 中检查。") }
                return false
            }
            if key == .up || key == .left { cursor = max(0, cursor - 1) }
            if key == .down || key == .right { cursor = min(effortRows.count - 1, cursor + 1) }
            return showEffort()
        }
        guard let focus = Self.element(app, kAXFocusedUIElementAttribute),
              Self.find(list, matching: { CFEqual($0, focus) }).count == 1 else { return false }
        if key == .ok {
            if !press(focus) { CodexNavigation.showNotice("未能选择模型，请在 T3 Code 中检查。") }
            return false
        }
        guard key == .up || key == .down else { return true }
        let code: CGKeyCode = key == .up ? 126 : 125
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false), current else { return false }
        down.flags = []; up.flags = []
        down.postToPid(pid); up.postToPid(pid)
        return true
    }

    func endPicker() {
        highlight.hide()
        defer { modelButton = nil; pickerRoot = nil; effortRows = []; pickerRoute = nil }
        guard current, route == pickerRoute else { return }
        // The popup can wrap and replace the original trigger when it opens.
        if let root = pickerRoot, let parent = Self.element(root, kAXParentAttribute) {
            let triggers = Self.children(parent).filter { Self.role($0) == "AXPopUpButton" }
            if triggers.count == 1 { modelButton = triggers[0] }
        }
        if let button = modelButton, Self.value(button, kAXExpandedAttribute) as? Bool == true { _ = press(button) }
    }
}
