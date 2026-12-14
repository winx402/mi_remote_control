import AppKit
import ApplicationServices

/// Dismisses individually identified live-room overlays. New targets belong here,
/// with their own identity checks and postconditions rather than a generic click.
@MainActor
enum DouyinLiveClutter {
    private typealias Snapshot = DouyinControls.Snapshot
    private typealias Failure = DouyinControls.Failure
    private static let exhibitionTitle = "点亮展馆帮主播集星"
    private struct Target { let close: Int; let content: Int }

    static func clear() -> String? {
        do {
            try DouyinControls.withOperation {
                let initial = try clutterSnapshot()
                guard let page = DouyinControls.primaryPage(initial.window),
                      DouyinControls.isLivePage(page) else {
                    throw Failure("请先进入抖音直播间")
                }
                let ready = try dismissGiftSkins(in: initial, page: page)
                try dismiss(in: ready, page: page, name: "游戏安装提示", find: gameClose)
                let current = try boundSnapshot(initial, page: page)
                try dismiss(in: current, page: page, name: "展馆提示", find: exhibitionClose)
            }
            return nil
        } catch let error as Failure { return error.message }
        catch { return "清理抖音直播杂项失败：\(error.localizedDescription)" }
    }

    private static func clutterSnapshot() throws -> Snapshot {
        try DouyinControls.snapshot(context: DouyinControls.context(), navigationOnly: false, includeGameCards: true)
    }

    private static func giftSkins(in snapshot: Snapshot, page: DouyinControls.Page) throws -> Int? {
        let root = try roomRoot(in: snapshot, page: page)
        let nodes = snapshot.nodes
        let matches = DouyinControls.descendants(of: root, in: snapshot).filter { index in
            let panel = nodes[index]
            guard panel.classes.contains("dylive-tooltip"),
                  DouyinControls.visible(panel.rect, in: snapshot) else { return false }
            let items = DouyinControls.descendants(of: index, in: snapshot)
            guard items.count <= 80, items.contains(where: { nodes[$0].role == kAXImageRole }) else { return false }
            let labels = items.compactMap { item -> String? in
                guard nodes[item].role == kAXStaticTextRole else { return nil }
                return DouyinControls.attribute(nodes[item].element, kAXValueAttribute) as? String
            }
            return labels.contains("皮肤商城") && labels.contains("默认")
        }
        guard matches.count <= 1 else { throw Failure("无法确认当前礼物皮肤面板") }
        return matches.first
    }

    private static func dismissGiftSkins(in initial: Snapshot, page: DouyinControls.Page) throws -> Snapshot {
        guard let original = try giftSkins(in: initial, page: page) else { return initial }
        let current = try boundSnapshot(initial, page: page)
        guard let panel = try giftSkins(in: current, page: page) else { return current }
        guard CFEqual(initial.nodes[original].element, current.nodes[panel].element) else {
            throw Failure("礼物皮肤面板已改变，请重试")
        }
        // A stale hover requires a fresh enter/leave pair. Never press a gift or
        // restore the pointer to the gift bar, which would reopen the panel.
        let player = try DouyinControls.player(in: current)
        _ = try DouyinControls.hover(panel, in: current)
        let settle = ProcessInfo.processInfo.systemUptime + 0.25
        while ProcessInfo.processInfo.systemUptime < settle { DouyinControls.yieldForAX(until: settle) }
        try DouyinControls.validate(current)
        guard let pointer = CGEvent(source: nil)?.location,
              current.nodes[panel].rect.contains(pointer),
              DouyinControls.primaryPage(current.window)?.url == page.url else {
            throw Failure("抖音直播间或鼠标位置已改变，请重试")
        }
        _ = try DouyinControls.hover(player, in: current)
        let deadline = ProcessInfo.processInfo.systemUptime + 1.2
        repeat {
            let fresh = try boundSnapshot(initial, page: page)
            if try giftSkins(in: fresh, page: page) == nil { return fresh }
            DouyinControls.yieldForAX(until: deadline)
        } while ProcessInfo.processInfo.systemUptime < deadline
        throw Failure("抖音尚未收起礼物皮肤面板，请重试")
    }

    private static func dismiss(in initial: Snapshot, page: DouyinControls.Page, name: String,
                                find: (Snapshot, DouyinControls.Page) throws -> Target?) throws {
        guard let original = try find(initial, page) else {
            try DouyinControls.validate(initial)
            return
        }
        // Re-resolve immediately before acting. Chromium may replace the popup or
        // navigate while AX metadata is being read; an old X must never be pressed.
        let current = try boundSnapshot(initial, page: page)
        guard let confirmed = try find(current, page) else { return }
        guard CFEqual(initial.nodes[original.close].element, current.nodes[confirmed.close].element),
              CFEqual(initial.nodes[original.content].element, current.nodes[confirmed.content].element) else {
            throw Failure("抖音\(name)已改变，请重试")
        }
        // The top bar can hide above the player while this tooltip's gift rows
        // remain visible. AXPress still addresses the exact X; never click a point
        // or use the outer popup, whose own press handler can open the gift wall.
        let content = current.nodes[confirmed.content].element
        try DouyinControls.press(confirmed.close, in: current, requireVisible: false)
        let deadline = ProcessInfo.processInfo.systemUptime + 1.2
        repeat {
            let fresh = try boundSnapshot(initial, page: page)
            let oldCardStillVisible = fresh.nodes.contains {
                CFEqual($0.element, content) && DouyinControls.visible($0.rect, in: fresh)
            }
            if try find(fresh, page) == nil, !oldCardStillVisible { return }
            DouyinControls.yieldForAX(until: deadline)
        } while ProcessInfo.processInfo.systemUptime < deadline
        throw Failure("抖音尚未确认已关闭\(name)，请重试")
    }

    private static func boundSnapshot(_ initial: Snapshot, page: DouyinControls.Page) throws -> Snapshot {
        try DouyinControls.validate(initial)
        let fresh = try clutterSnapshot()
        guard fresh.pid == initial.pid, CFEqual(fresh.window, initial.window),
              let currentPage = DouyinControls.primaryPage(fresh.window),
              DouyinControls.isLivePage(currentPage), currentPage.url == page.url else {
            throw Failure("抖音直播间已改变，请重试")
        }
        try DouyinControls.validate(fresh)
        return fresh
    }

    private static func roomRoot(in snapshot: Snapshot, page: DouyinControls.Page) throws -> Int {
        let pages = snapshot.nodes.indices.filter {
            snapshot.nodes[$0].role == "AXWebArea" && snapshot.nodes[$0].url == page.url
        }
        guard pages.count == 1, let root = pages.first else { throw Failure("无法确认当前直播间页面") }
        return root
    }

    private static func gameClose(in snapshot: Snapshot, page: DouyinControls.Page) throws -> Target? {
        let root = try roomRoot(in: snapshot, page: page)
        let nodes = snapshot.nodes
        let cards = DouyinControls.descendants(of: root, in: snapshot).filter {
            nodes[$0].classes.contains("game-explain-card") && DouyinControls.visible(nodes[$0].rect, in: snapshot)
        }
        guard let card = cards.first else { return nil }
        let children = DouyinControls.descendants(of: card, in: snapshot)
        // The card itself and its download CTA are also pressable. Only the
        // dedicated close-button inside the game's close container is eligible.
        let buttons = children.filter { index in
            guard nodes[index].classes.contains("close-button"), let parent = nodes[index].parent else { return false }
            return nodes[parent].classes.contains("pc-game-card-content-close")
        }
        guard cards.count == 1, buttons.count == 1, let close = buttons.first,
              children.contains(where: { nodes[$0].classes.contains("pc-game-card-content-download-button") }),
              DouyinControls.visible(nodes[close].rect, in: snapshot),
              nodes[card].rect.contains(CGPoint(x: nodes[close].rect.midX, y: nodes[close].rect.midY)),
              DouyinControls.hasPress(nodes[close].element) else {
            throw Failure("无法安全识别抖音游戏安装提示的关闭按钮")
        }
        return Target(close: close, content: card)
    }

    private static func exhibitionClose(in snapshot: Snapshot, page: DouyinControls.Page) throws -> Target? {
        // The room header can sit beside the player or move inside it in fullscreen.
        let root = try roomRoot(in: snapshot, page: page)
        let tooltips = DouyinControls.descendants(of: root, in: snapshot).filter {
            snapshot.nodes[$0].classes.contains("dylive-tooltip")
        }
        var matches: [Target] = []
        for tooltip in tooltips {
            let descendants = DouyinControls.descendants(of: tooltip, in: snapshot)
            // Read only small tooltip subtrees, never the room's chat or feed text.
            guard descendants.count <= 80 else { continue }
            let headings = descendants.filter {
                snapshot.nodes[$0].role == kAXStaticTextRole
                    && DouyinControls.attribute(snapshot.nodes[$0].element, kAXValueAttribute) as? String == exhibitionTitle
            }
            guard !headings.isEmpty else { continue }
            guard headings.count == 1, let heading = headings.first,
                  let title = snapshot.nodes[heading].parent,
                  let header = snapshot.nodes[title].parent,
                  let content = snapshot.nodes[header].parent,
                  snapshot.nodes[content].parent == tooltip,
                  snapshot.nodes[title].role == kAXGroupRole,
                  snapshot.nodes[header].role == kAXGroupRole,
                  snapshot.nodes[content].role == kAXGroupRole else {
                throw Failure("无法安全识别抖音展馆提示的关闭按钮")
            }
            guard DouyinControls.visible(snapshot.nodes[content].rect, in: snapshot) else { continue }
            // CSS-module hashes change with client updates. Bind the X to the
            // exact exhibition title and its header, excluding the gift rows.
            // The other header image is decorative and has no press action.
            let actions = DouyinControls.descendants(of: header, in: snapshot).filter {
                DouyinControls.hasPress(snapshot.nodes[$0].element)
            }
            guard actions.count == 1, let close = actions.first,
                  snapshot.nodes[close].parent == header,
                  snapshot.nodes[close].role == kAXImageRole,
                  (8...32).contains(snapshot.nodes[close].rect.width),
                  snapshot.nodes[close].rect.minX >= snapshot.nodes[title].rect.maxX,
                  snapshot.nodes[close].rect.maxX <= snapshot.nodes[content].rect.maxX + 1,
                  abs(snapshot.nodes[close].rect.midY - snapshot.nodes[header].rect.midY) <= 20 else {
                throw Failure("无法安全识别抖音展馆提示的关闭按钮")
            }
            matches.append(Target(close: close, content: content))
        }
        guard matches.count <= 1 else { throw Failure("抖音存在多个展馆提示，无法安全关闭") }
        return matches.first
    }
}
