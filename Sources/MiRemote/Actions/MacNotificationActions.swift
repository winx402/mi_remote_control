import AppKit
import ApplicationServices

enum MacNotificationActions {
    private static let bundleID = "com.apple.notificationcenterui"
    private static let queue = DispatchQueue(label: "com.miremote.clear-notifications", qos: .userInitiated)

    static func clear(completion: @escaping @MainActor @Sendable (Result<Void, ComputerPower.Failure>) -> Void) {
        queue.async {
            let result = dismissCurrentAlerts()
            DispatchQueue.main.async { completion(result) }
        }
    }

    private static func dismissCurrentAlerts() -> Result<Void, ComputerPower.Failure> {
        guard AXIsProcessTrusted() else {
            return .failure(.message("请在系统设置中允许 MiRemote 使用辅助功能，再清除通知。"))
        }
        guard let process = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .first(where: { !$0.isTerminated }) else {
            return .failure(.message("macOS 通知中心不可用。"))
        }
        let app = AXUIElementCreateApplication(process.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.08)
        let deadline = ProcessInfo.processInfo.systemUptime + 4
        var attempted = Set<String>()
        var attemptedElements: [AXUIElement] = []
        var idlePasses = 0
        while ProcessInfo.processInfo.systemUptime < deadline {
            guard let alerts = currentAlerts(in: app, until: deadline) else {
                return .failure(.message("无法读取当前的 macOS 通知。"))
            }
            if alerts.isEmpty { return .success(()) }
            var sent = false
            for alert in alerts where ProcessInfo.processInfo.systemUptime < deadline {
                guard let action = dismissalAction(on: alert) else { continue }
                if let id = attribute(alert, kAXIdentifierAttribute) as? String, !id.isEmpty {
                    guard attempted.insert(id).inserted else { continue }
                } else {
                    guard !attemptedElements.contains(where: { CFEqual($0, alert) }) else { continue }
                    attemptedElements.append(alert)
                }
                sent = AXUIElementPerformAction(alert, action as CFString) == .success || sent
            }
            // Recheck after the dismissal animation or when another alert appears in a stack.
            idlePasses = sent ? 0 : idlePasses + 1
            if idlePasses == 4 { break }
            Thread.sleep(forTimeInterval: 0.10)
        }
        return .failure(.message("还有通知未关闭，请稍后再试。"))
    }

    static func currentAlerts(in app: AXUIElement, until deadline: TimeInterval) -> [AXUIElement]? {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value)
        if result == .noValue { return [] }
        guard result == .success, let windows = value as? [AXUIElement] else { return nil }
        var pending = windows
        var alerts: [AXUIElement] = []
        var visited = 0
        while let node = pending.popLast() {
            guard visited < 512, ProcessInfo.processInfo.systemUptime < deadline else { return nil }
            visited += 1
            if attribute(node, kAXSubroleAttribute) as? String == "AXNotificationCenterAlert" {
                alerts.append(node)
                continue
            }
            // Widgets share the process but are never targets of the notification action.
            if let id = attribute(node, kAXIdentifierAttribute) as? String,
               id.hasPrefix("widget-local:") || id == "widgets-overlay-view" { continue }
            pending.append(contentsOf: attribute(node, kAXChildrenAttribute) as? [AXUIElement] ?? [])
        }
        return alerts
    }

    static func dismissalAction(on alert: AXUIElement) -> String? {
        var names: CFArray?
        guard AXUIElementCopyActionNames(alert, &names) == .success, let actions = names as? [String] else { return nil }
        if let standard = ["AXDismiss", "AXClose"].first(where: actions.contains) { return standard }
        // App actions such as Reply and Mark as Completed share this list.
        // Match only the native dismissal description and never press the card.
        let closeNames: Set<String> = ["关闭", "關閉", "清除", "清除通知", "关闭通知", "關閉通知",
                                       "close", "dismiss", "clear", "dismiss notification", "clear notification"]
        let dismiss = actions.filter { action in
            guard action.hasPrefix("Name:") else { return false }
            let name = action.dropFirst("Name:".count).prefix { !$0.isNewline }
            guard closeNames.contains(name.lowercased()) else { return false }
            var description: CFString?
            guard AXUIElementCopyActionDescription(alert, action as CFString, &description) == .success,
                  let description = description as String? else { return false }
            return closeNames.contains(description.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        }
        return dismiss.count == 1 ? dismiss.first : nil
    }

    private static func attribute(_ node: AXUIElement, _ name: String) -> CFTypeRef? {
        AXUIElementSetMessagingTimeout(node, 0.08)
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(node, name as CFString, &value) == .success ? value : nil
    }
}
