import AppKit
import ApplicationServices
import CoreGraphics

/// Remote navigation for the foreground Douyin desktop client. Content actions remain
/// native; category and live-preview actions use the client's accessibility metadata.
@MainActor
enum DouyinFeedNavigation {
    private typealias Controls = DouyinControls
    private typealias Snapshot = DouyinControls.Snapshot
    private static let bundleID = "com.bytedance.douyin.desktop"

    private static var handling = false
    private static let arrowCodes: [RemoteKey: CGKeyCode] = [.left: 123, .right: 124, .down: 125, .up: 126]

    /// Returning false preserves the configured action (including OK on ordinary videos).
    static func handle(_ key: RemoteKey) -> Bool {
        guard key == .ok || arrowCodes[key] != nil,
              NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleID else { return false }
        guard !handling else { return true }
        handling = true
        defer { handling = false }
        do {
            let context = try Controls.context()
            if key == .up || key == .down, let code = arrowCodes[key],
               let document = Controls.primaryDocument(context.window),
               usesNativeArrows(document.page, document: document.element, window: context.window) {
                resetSelection()
                guard !isEditing(context.app) else { return false }
                try Controls.withOperation { try postKey(code, in: context, document: document.element) }
                return true
            }
            var current = try Controls.snapshot(context: context, navigationOnly: false)
            guard let page = Controls.primaryPage(current.window) else {
                throw Controls.Failure("没有找到抖音内容页面")
            }
            guard !isEditing(current.app) else { resetSelection(); return false }
            let following = categoryRouteMatches("关注", page.url)
            if following {
                if [.up, .down, .ok].contains(key) {
                    if try Controls.withOperation({ try navigateFollowedAuthors(key, in: current) }) { return true }
                    resetSelection()
                }
            } else if !isCardGrid(page, in: current) {
                resetSelection()
            }
            switch key {
            case .up, .down, .left, .right:
                let vertical = key == .up || key == .down
                // In the player Douyin owns both the video and live-room queues.
                // Only a visible directory or card grid needs remote selection.
                if isCardGrid(page, in: current) {
                    try Controls.withOperation { try moveCard(key, in: current) }
                } else if vertical || categoryRouteMatches("推荐", page.url) || categoryRouteMatches("关注", page.url) {
                    if let code = arrowCodes[key] { try Controls.withOperation { try postKey(code, in: current.context) } }
                } else {
                    return false
                }
            case .ok:
                guard !Controls.isLivePage(page) else { return false }
                let preview: Int?
                if isCardGrid(page, in: current) {
                    current = try Controls.withOperation { try readyCardSnapshot(in: current) }
                    guard let selected = selectedCard(in: current) else {
                        throw Controls.Failure("所选卡片已变化，请按上下重新选择")
                    }
                    preview = selected
                } else { preview = livePreview(in: current) }
                guard let preview else { return false }
                DouyinChannelBrowser.remember(current, page: page)
                resetSelection()
                try Controls.withOperation {
                    if isFeaturedGrid(page, in: current) { try openFeaturedCard(preview, in: current) }
                    else { try enterPreview(preview, in: current) }
                }
            default: return false
            }
        } catch {
            // Missing preview is intentionally not an error; failed recognized actions are.
            if key == .ok {
                CodexNavigation.showNotice(error.localizedDescription)
                return true
            }
            CodexNavigation.showNotice(error.localizedDescription)
        }
        return true
    }

    private struct FollowRow {
        let row: Int
        let control: Int
        let roomID: String?
    }

    private static var followedAuthorSelection: (window: AXUIElement, row: AXUIElement)?

    private static func followedAuthors(in snapshot: Snapshot) -> [FollowRow] {
        var rows: [FollowRow] = []
        if let live = DouyinChannelBrowser.followSection("正在直播", in: snapshot) {
            for row in snapshot.nodes.indices where snapshot.nodes[row].parent == live.index {
                let links = ([row] + Controls.descendants(of: row, in: snapshot)).filter {
                    let node = snapshot.nodes[$0]
                    return node.role == "AXLink" && node.url.flatMap(liveRoomID) != nil
                }
                if links.count == 1, let link = links.first {
                    rows.append(FollowRow(row: row, control: link, roomID: snapshot.nodes[link].url.flatMap(liveRoomID)))
                }
            }
        }
        if let followed = DouyinChannelBrowser.followSection("我的关注", in: snapshot) {
            for row in snapshot.nodes.indices where snapshot.nodes[row].parent == followed.index {
                let node = snapshot.nodes[row]
                if node.role == kAXGroupRole, Controls.hasPress(node.element) {
                    rows.append(FollowRow(row: row, control: row, roomID: nil))
                }
            }
        }
        return rows
    }

    private static func visibleFollowRowFrame(_ row: FollowRow, in snapshot: Snapshot, bounds: CGRect? = nil) -> CGRect? {
        let rect = (bounds ?? snapshot.nodes[row.row].rect).intersection(snapshot.bounds)
        guard rect.height >= 24, Controls.visible(rect, in: snapshot) else { return nil }
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(rect.midX), Float(rect.midY), &hit) == .success,
              let hit, Controls.belongs(hit, to: snapshot.nodes[row.row].element) else { return nil }
        return rect
    }

    private static func navigateFollowedAuthors(_ key: RemoteKey, in initial: Snapshot) throws -> Bool {
        var current = initial
        var rows = followedAuthors(in: current)
        if rows.isEmpty {
            // Chromium can publish the follow route before its creator lists are mounted.
            try Controls.wait("关注名单尚未加载，请在抖音展开列表后重试", in: initial, timeout: 1.2) {
                guard let fresh = try? Controls.snapshot(), CFEqual(fresh.window, initial.window),
                      let page = Controls.primaryPage(fresh.window), categoryRouteMatches("关注", page.url) else { return false }
                current = fresh
                rows = followedAuthors(in: fresh)
                return !rows.isEmpty
            }
        }
        // A creator's works can cover the list without changing the /follow route.
        let start = key == .up
            ? rows.indices.reversed().first { visibleFollowRowFrame(rows[$0], in: current) != nil }
            : rows.indices.first { visibleFollowRowFrame(rows[$0], in: current) != nil }
        guard let start else { return false }
        let selected = followedAuthorSelection.flatMap { saved -> Int? in
            guard CFEqual(saved.window, current.window) else { return nil }
            return rows.firstIndex { CFEqual(saved.row, current.nodes[$0.row].element) }
        }
        if key == .ok {
            guard let selected, visibleFollowRowFrame(rows[selected], in: current) != nil else {
                throw Controls.Failure("请先按上下选择主播")
            }
            let row = rows[selected]
            resetSelection()
            try Controls.press(row.control, in: current)
            if let roomID = row.roomID {
                try Controls.waitForPage("抖音尚未进入所选直播间，请重试", in: current, timeout: 5) {
                    liveRoomID($0.url) == roomID
                }
            }
            return true
        }

        let step = key == .up ? -1 : 1
        let next = selected.map { min(max($0 + step, 0), rows.count - 1) } ?? start
        try selectFollowedAuthor(rows[next], in: current)
        return true
    }

    private static func selectFollowedAuthor(_ row: FollowRow, in current: Snapshot) throws {
        try Controls.validate(current)
        let element = current.nodes[row.row].element
        var rect = visibleFollowRowFrame(row, in: current)
        if rect == nil {
            guard AXUIElementPerformAction(element, "AXScrollToVisible" as CFString) == .success else {
                throw Controls.Failure("抖音未能滚动到这位主播")
            }
            try Controls.wait("所选主播尚未出现在列表中", in: current, timeout: 0.7) {
                rect = visibleFollowRowFrame(row, in: current, bounds: Controls.frame(element))
                return rect != nil
            }
        }
        guard let rect else { return }
        followedAuthorSelection = (current.window, element)
        showSelection(rect, title: row.roomID == nil ? "我的关注 · 上下选主播 · OK 看作品" : "正在直播 · 上下选主播 · OK 进房")
    }

    enum ShortcutPage {
        case category(String), liveRoom, other
    }

    static func shortcutPage(timeout: TimeInterval = 0) -> ShortcutPage? {
        guard let app = NSWorkspace.shared.frontmostApplication, app.bundleIdentifier == bundleID else { return nil }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        repeat {
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else { return nil }
            if let context = try? Controls.context(), let page = Controls.primaryPage(context.window) {
                if Controls.isLivePage(page) || liveRoomID(page.url) != nil { return .liveRoom }
                if isCategoryPage(page), let category = categoryNames.first(where: { categoryRouteMatches($0, page.url) }) {
                    return .category(category)
                }
                return .other
            }
            Controls.yieldForAX(until: deadline)
        } while ProcessInfo.processInfo.systemUptime < deadline
        return nil
    }

    static func currentCategoryName() -> String? {
        guard case .category(let name) = shortcutPage() else { return nil }
        return name
    }

    /// Jump directly through the requested visible sidebar link. No intermediary route
    /// is visited. The caller owns presentation of a returned user-facing error.
    static func openCategory(named name: String) async -> String? {
        guard categoryNames.contains(name) else { return "没有找到所选抖音分类" }
        guard !handling else { return "抖音正在处理上一项操作，请稍后重试" }
        guard let app = NSWorkspace.shared.frontmostApplication, app.bundleIdentifier == bundleID else {
            return "请先切换到抖音"
        }
        let pid = app.processIdentifier
        handling = true
        defer { handling = false }
        resetSelection()
        let deadline = ProcessInfo.processInfo.systemUptime + 9
        do {
            let targetDeadline = min(deadline, ProcessInfo.processInfo.systemUptime + 2)
            var target: (Snapshot, Int)?
            var alreadySelected = false
            repeat {
                try validateCategoryRequest(pid: pid)
                if let current = try? Controls.snapshot(navigationOnly: true),
                   let page = Controls.primaryPage(current.window) {
                    guard isCategoryPage(page) else { throw Controls.Failure("请先退出直播间再选择分类") }
                    if categoryRouteMatches(name, page.url) {
                        alreadySelected = true
                        break
                    }
                    let matches = sidebarCategories(in: current).filter {
                        categoryName(current.nodes[$0].label) == name
                            && current.nodes[$0].url.map { categoryRouteMatches(name, $0) } == true
                    }
                    if matches.count == 1, let index = matches.first { target = (current, index); break }
                }
                try await Task.sleep(for: .milliseconds(50))
            } while ProcessInfo.processInfo.systemUptime < targetDeadline

            if !alreadySelected {
                guard let (current, index) = target else { throw Controls.Failure("没有找到可见的抖音\(name)分类入口") }
                // The shared synchronous lock protects only the verified press. It is
                // released before any suspension so AppKit can deliver navigation updates.
                try Controls.withOperation {
                    try validateCategoryRequest(pid: pid)
                    try Controls.press(index, in: current)
                }
            }

            var confirmed: Controls.Page?
            repeat {
                try validateCategoryRequest(pid: pid)
                if let context = try? Controls.context(), let page = Controls.primaryPage(context.window),
                   isCategoryPage(page), categoryRouteMatches(name, page.url) {
                    confirmed = page
                    break
                }
                try await Task.sleep(for: .milliseconds(50))
            } while ProcessInfo.processInfo.systemUptime < deadline
            guard let confirmed else { throw Controls.Failure("抖音尚未切换到\(name)，请重试") }

            if let current = try? Controls.snapshot(navigationOnly: true),
               current.pid == pid, Controls.primaryPage(current.window)?.url == confirmed.url {
                try Controls.validate(current)
                focusContent(confirmed, in: current)
            }

            if name == "直播" || name == "精选" {
                let cardsDeadline = min(deadline, ProcessInfo.processInfo.systemUptime + 2)
                repeat {
                    try validateCategoryRequest(pid: pid)
                    if let loaded = try? Controls.snapshot(), let page = Controls.primaryPage(loaded.window) {
                        guard isCategoryPage(page), categoryRouteMatches(name, page.url) else {
                            throw Controls.Failure("抖音页面已改变，请重新选择")
                        }
                        if isCardGrid(page, in: loaded), let first = browseCards(in: loaded).first {
                            try Controls.validate(loaded)
                            selectCard(first, in: loaded)
                            break
                        }
                        // Choosing the already active featured player is idempotent.
                        if !isCardGrid(page, in: loaded) { break }
                    }
                    try await Task.sleep(for: .milliseconds(50))
                } while ProcessInfo.processInfo.systemUptime < cardsDeadline
            }
            return nil
        } catch is CancellationError {
            return "抖音分类选择已取消"
        } catch { return error.localizedDescription }
    }

    private static func validateCategoryRequest(pid: pid_t) throws {
        try Task.checkCancellation()
        let app = NSWorkspace.shared.frontmostApplication
        guard app?.bundleIdentifier == bundleID, app?.processIdentifier == pid else {
            throw Controls.Failure("抖音前台应用已改变，请重新选择")
        }
    }

    private static func isCategoryPage(_ page: Controls.Page) -> Bool {
        ["douyin.com", "www.douyin.com", "live.douyin.com"].contains(page.url.host ?? "")
            && !Controls.isLivePage(page) && liveRoomID(page.url) == nil
    }

    private static func categoryRouteMatches(_ name: String, _ url: URL) -> Bool {
        let desktop = ["douyin.com", "www.douyin.com"].contains(url.host ?? "")
        switch name {
        case "精选": return desktop && url.path == "/jingxuan"
        case "推荐": return desktop && (url.path.isEmpty || url.path == "/")
        case "关注": return desktop && url.path == "/follow"
        case "直播": return url.host == "live.douyin.com" && (url.path.isEmpty || url.path == "/")
        default: return false
        }
    }

    /// Share room identity with Home, including client-origin routes such as /root/live/<id>.
    private static func liveRoomID(_ url: URL) -> String? { Controls.liveRoomID(url) }

    // Skip AI search, social/profile pages, and film/drama catalogs.
    private static let categoryNames: Set<String> = ["精选", "推荐", "关注", "直播"]

    private static func sidebarCategories(in snapshot: Snapshot) -> [Int] {
        snapshot.nodes.indices.filter { index in
            let node = snapshot.nodes[index]
            guard node.role == "AXLink", let url = node.url,
                  ["douyin.com", "www.douyin.com", "live.douyin.com"].contains(url.host ?? ""),
                  categoryNames.contains(categoryName(node.label)),
                  Controls.visible(node.rect, in: snapshot) else { return false }
            // Sidebar membership must agree with the actual window's leading column.
            return node.rect.midX < snapshot.bounds.minX + min(220, snapshot.bounds.width * 0.2)
        }.sorted { snapshot.nodes[$0].rect.midY < snapshot.nodes[$1].rect.midY }
    }

    private static func categoryName(_ label: String) -> String {
        label.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? label
    }

    /// The featured player can cover thousands of cards without changing /jingxuan.
    /// Check the foreground document for the player shell before traversing any grid.
    private static func usesNativeArrows(_ page: Controls.Page, document: AXUIElement, window: AXUIElement) -> Bool {
        if isLiveDirectory(page) { return false }
        // Only these two pages can have a selectable list behind a video.
        guard categoryRouteMatches("精选", page.url) || categoryRouteMatches("关注", page.url) else { return true }
        if hasModalID(page.url) { return true }
        let bounds = Controls.frame(window)
        var queue = [document]
        var offset = 0
        let deadline = ProcessInfo.processInfo.systemUptime + 0.1
        while offset < queue.count, ProcessInfo.processInfo.systemUptime < deadline {
            let element = queue[offset]
            offset += 1
            let values = Controls.attributes(element, ["AXDOMClassList", kAXChildrenAttribute])
            let classes = values[0] as? [String] ?? []
            if classes.contains("modal-video-container"),
               Controls.frame(element).intersection(bounds).height >= 250 { return true }
            if classes.contains("jingxuanVideoCard") || classes.contains("sliderVideo") { continue }
            let children = values[1] as? [AXUIElement] ?? []
            queue.append(contentsOf: children.prefix(256 - queue.count))
        }
        return false
    }

    private static func isEditing(_ app: AXUIElement) -> Bool {
        guard let raw = Controls.attribute(app, kAXFocusedUIElementAttribute),
              CFGetTypeID(raw) == AXUIElementGetTypeID() else { return false }
        let role = Controls.attribute(raw as! AXUIElement, kAXRoleAttribute) as? String ?? ""
        return [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole, "AXSearchField"].contains(role)
    }

    static func refreshRoom() -> String? {
        do {
            try Controls.withOperation {
                let snapshot = try Controls.snapshot()
                guard let page = Controls.primaryPage(snapshot.window),
                      Controls.liveRoomID(page.url) != nil else { throw Controls.Failure("请先进入抖音直播间") }
                // 抖音直播播放器的「刷新」提示标有 R。
                try postKey(15, in: snapshot.context, flags: [], requirePlayerFocus: true)
            }
            return nil
        } catch { return error.localizedDescription }
    }

    private static func postKey(_ code: CGKeyCode, in context: Controls.Context,
                                document: AXUIElement? = nil,
                                flags: CGEventFlags = [.maskSecondaryFn, .maskNumericPad],
                                requirePlayerFocus: Bool = false) throws {
        try Controls.validate(context)
        // Desktop navigation can leave focus in its about:blank shell web view.
        if let target = document ?? Controls.primaryDocument(context.window)?.element {
            AXUIElementSetAttributeValue(target, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        }
        guard let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) else {
            throw Controls.Failure("无法发送抖音导航按键")
        }
        if requirePlayerFocus, isEditing(context.app) {
            throw Controls.Failure("焦点仍在输入框，请退出输入后再刷新直播间")
        }
        down.flags = flags
        up.flags = down.flags
        try Controls.validate(context)
        down.postToPid(context.pid)
        up.postToPid(context.pid)
    }

    private static func focusContent(_ page: Controls.Page, in snapshot: Snapshot) {
        if let document = snapshot.nodes.first(where: { $0.role == "AXWebArea" && $0.url == page.url }) {
            AXUIElementSetAttributeValue(document.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        }
    }

    private struct CardSelection {
        let pid: pid_t
        let window: AXUIElement
        let identity: String
    }
    private static var cardSelection: CardSelection?
    private static let focusOverlay = NavigationFocusOverlay()
    private static var overlayGeneration: UInt64 = 0

    private static func isLiveDirectory(_ page: Controls.Page) -> Bool {
        categoryRouteMatches("直播", page.url)
    }

    private static func hasModalID(_ url: URL) -> Bool {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .contains(where: { $0.name == "modal_id" }) == true
    }

    private static func isFeaturedGrid(_ page: Controls.Page, in snapshot: Snapshot? = nil) -> Bool {
        guard page.url.path == "/jingxuan", !hasModalID(page.url) else { return false }
        // The featured player opens over the grid without changing the page URL.
        return snapshot.map { current in
            !current.nodes.contains {
                $0.classes.contains("sliderVideo") && $0.rect.height >= 250
                    && Controls.visible($0.rect, in: current)
            }
        } ?? true
    }

    private static func isCardGrid(_ page: Controls.Page, in snapshot: Snapshot) -> Bool {
        isLiveDirectory(page) || isFeaturedGrid(page, in: snapshot)
    }

    private static func browseCards(in snapshot: Snapshot) -> [Int] {
        snapshot.nodes.indices.filter { index in
            let node = snapshot.nodes[index]
            guard Controls.visible(node.rect, in: snapshot), node.rect.width >= 150,
                  node.rect.height >= 100, node.rect.intersection(snapshot.bounds).height >= 100 else { return false }
            if node.classes.contains("jingxuanVideoCard") {
                // The card can appear before Chromium publishes its cover identity.
                // Keep it out of directional selection until OK can re-resolve it.
                return Controls.hasPress(node.element) && cardIdentity(index, in: snapshot) != nil
            }
            guard node.role == "AXLink", node.classes.contains("LiveLinkA"),
                  let url = node.url, url.host == "live.douyin.com",
                  let room = url.pathComponents.last else { return false }
            return !room.isEmpty && room.allSatisfy(\.isNumber)
        }.sorted {
            let a = snapshot.nodes[$0].rect, b = snapshot.nodes[$1].rect
            if abs(a.minY - b.minY) > 20 { return a.minY < b.minY }
            return a.minX < b.minX
        }
    }

    private static func cardIdentity(_ index: Int, in snapshot: Snapshot) -> String? {
        let node = snapshot.nodes[index]
        if let url = node.url { return "live:" + url.path }
        guard node.classes.contains("jingxuanVideoCard"),
              let cover = Controls.descendants(of: index, in: snapshot).first(where: {
                  snapshot.nodes[$0].classes.contains("discover-video-card-img")
              }), let raw = Controls.attribute(snapshot.nodes[cover].element, kAXURLAttribute),
              let url = (raw as? URL) ?? (raw as? String).flatMap(URL.init(string:)) else { return nil }
        return "featured:" + url.path
    }

    private static func selectedCard(in snapshot: Snapshot) -> Int? {
        let cards = browseCards(in: snapshot)
        guard let selected = cardSelection, selected.pid == snapshot.pid,
              CFEqual(selected.window, snapshot.window) else { return cards.first }
        return cards.first { cardIdentity($0, in: snapshot) == selected.identity }
    }

    private static func readyCardSnapshot(in snapshot: Snapshot) throws -> Snapshot {
        var current = snapshot
        let deadline = ProcessInfo.processInfo.systemUptime + 1.2
        repeat {
            guard let page = Controls.primaryPage(current.window), isCardGrid(page, in: current) else {
                throw Controls.Failure("抖音页面已改变，请重新选择")
            }
            if !browseCards(in: current).isEmpty { return current }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.025))
            current = try Controls.snapshot()
        } while ProcessInfo.processInfo.systemUptime < deadline
        throw Controls.Failure("视频卡片尚未加载，请重试")
    }

    private static func moveCard(_ key: RemoteKey, in snapshot: Snapshot) throws {
        let current = try readyCardSnapshot(in: snapshot)
        let cards = browseCards(in: current).map { index in
            let node = current.nodes[index]
            return AppNavigationNode(id: index, label: node.label, role: node.role,
                                     frame: node.rect.intersection(current.bounds), kind: .button)
        }
        let selected = selectedCard(in: current)
        guard let next = AppNavigationGeometry.target(currentID: selected, direction: key, nodes: cards) else { return }
        try Controls.validate(current)
        if next == selected, key == .up || key == .down, let code = arrowCodes[key] {
            // Give the native page a chance to scroll beyond the visible rows.
            try postKey(code, in: current.context)
        } else {
            selectCard(next, in: current)
        }
    }

    private static func selectCard(_ index: Int, in snapshot: Snapshot) {
        guard let identity = cardIdentity(index, in: snapshot) else { return }
        cardSelection = CardSelection(pid: snapshot.pid, window: snapshot.window, identity: identity)
        let number = (browseCards(in: snapshot).firstIndex(of: index) ?? 0) + 1
        showSelection(snapshot.nodes[index].rect.intersection(snapshot.bounds),
                      title: "\(identity.hasPrefix("featured:") ? "精选" : "直播") \(number) · 方向键选择 · OK 进入")
    }

    private static func showSelection(_ rect: CGRect, title: String) {
        focusOverlay.showTarget(rect, title: title)
        overlayGeneration &+= 1
        let generation = overlayGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            if overlayGeneration == generation { focusOverlay.hide() }
        }
    }

    static func resetSelection() {
        overlayGeneration &+= 1
        focusOverlay.hide()
        cardSelection = nil
        followedAuthorSelection = nil
    }

    private static func livePreview(in snapshot: Snapshot) -> Int? {
        let links = snapshot.nodes.indices.filter { index in
            let node = snapshot.nodes[index]
            guard node.role == "AXLink",
                  node.classes.contains("LiveLinkA"), node.label.contains("进入直播间"),
                  Controls.visible(node.rect, in: snapshot) else { return false }
            guard node.rect.width >= 250, node.rect.height >= 24 else { return false }
            var ancestor = node.parent
            while let parent = ancestor {
                let player = snapshot.nodes[parent]
                if player.classes.contains("LivePlayer_Preview") {
                    let area = player.rect.intersection(snapshot.bounds)
                    return area.width >= 250 && area.height >= min(300, snapshot.bounds.height * 0.5)
                }
                ancestor = player.parent
            }
            return false
        }
        return links.count == 1 ? links.first : nil
    }

    private static func openFeaturedCard(_ index: Int, in snapshot: Snapshot) throws {
        try Controls.press(index, in: snapshot)
        try Controls.waitForPage("抖音尚未打开所选视频，请重试", in: snapshot, timeout: 3) {
            $0.url.path.hasPrefix("/video/") || !isFeaturedGrid($0, in: try? Controls.snapshot())
        }
    }

    private static func enterPreview(_ index: Int, in snapshot: Snapshot) throws {
        let expectedRoom = snapshot.nodes[index].url.flatMap(liveRoomID)
        try Controls.press(index, in: snapshot)
        try Controls.waitForPage("抖音尚未进入直播间，请重试", in: snapshot, timeout: 3) { page in
            if let expectedRoom { return liveRoomID(page.url) == expectedRoom }
            return Controls.isLivePage(page)
        }
    }
}
