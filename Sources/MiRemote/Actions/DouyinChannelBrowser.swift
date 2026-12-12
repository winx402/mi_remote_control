import AppKit
import ApplicationServices

/// Home reads mounted client lists and read-only listings. Browsing never changes
/// the native page or player. Confirming a tab or room starts navigation.
@MainActor
enum DouyinChannelBrowser {
    typealias Failure = DouyinControls.Failure
    private typealias Controls = DouyinControls
    private typealias Snapshot = Controls.Snapshot

    enum Channel: String, CaseIterable, Identifiable, Sendable {
        case featured = "精选", recommended = "推荐", following = "关注", live = "直播"
        var id: String { rawValue }
    }

    struct Room: Identifiable, Sendable {
        let id: String
        let title: String
        let subtitle: String?
        let channel: Channel
        let sourcePageURL: URL?
        let profileURL: URL?

        init(id: String, title: String, subtitle: String? = nil, channel: Channel,
             sourcePageURL: URL? = nil, profileURL: URL? = nil) {
            self.id = id
            self.title = title
            self.subtitle = subtitle
            self.channel = channel
            self.sourcePageURL = sourcePageURL
            self.profileURL = profileURL
        }
    }

    struct Listing: Sendable {
        let channel: Channel
        let rooms: [Room]
        let emptyMessage: String?
        var notice: String? = nil
    }

    private struct Candidate {
        let room: Room
        let index: Int
    }
    private static let bundleID = "com.bytedance.douyin.desktop"
    private static var opening = false
    private struct CachedListing {
        let rooms: [Room]
        let readAt: TimeInterval
    }
    private static var cachePID: pid_t?
    private static var cached: [Channel: CachedListing] = [:]

    /// Capture the native follow list while the user has it open, including
    /// mouse navigation. Merely viewing a channel in the remote never opens it.
    static func observeFollowing() async {
        var lastRead: TimeInterval = 0
        var lastPID: pid_t?
        var onFollowPage = false
        while !Task.isCancelled {
            if let context = try? Controls.context(), let page = Controls.primaryPage(context.window),
               supports(.following, page: page) {
                let now = ProcessInfo.processInfo.systemUptime
                if (!onFollowPage || lastPID != context.pid || now - lastRead > 45),
                   let snapshot = try? read(window: context.window, pid: context.pid, app: context.app),
                   let rows = try? candidates(.following, in: snapshot) {
                    resetCacheIfNeeded(pid: context.pid)
                    cached[.following] = CachedListing(rooms: rows.map(\.room), readAt: now)
                    lastRead = now
                    lastPID = context.pid
                    onFollowPage = true
                }
            } else { onFollowPage = false }
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
        }
    }

    private static func mountedWindows(app: AXUIElement, focused: AXUIElement) -> [AXUIElement] {
        let others = Controls.attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
        return [focused] + others.filter { !CFEqual($0, focused) }
    }

    /// The host can call this when a native feed is active, before entering a room.
    /// It never fetches a different native page or changes the current player.
    static func rememberMountedChannels() {
        guard let context = try? Controls.context() else { return }
        resetCacheIfNeeded(pid: context.pid)
        let windows = mountedWindows(app: context.app, focused: context.window)
        for window in windows.prefix(8) {
            guard let page = Controls.primaryPage(window),
                  Channel.allCases.contains(where: { supports($0, page: page) }),
                  let snapshot = try? read(window: window, pid: context.pid, app: context.app) else { continue }
            for channel in Channel.allCases where supports(channel, page: page) {
                guard let rows = try? candidates(channel, in: snapshot) else { continue }
                cached[channel] = CachedListing(rooms: rows.map(\.room), readAt: ProcessInfo.processInfo.systemUptime)
            }
        }
    }

    static func remember(_ snapshot: DouyinControls.Snapshot, page: DouyinControls.Page) {
        resetCacheIfNeeded(pid: snapshot.pid)
        for channel in Channel.allCases where supports(channel, page: page) {
            if let rows = try? candidates(channel, in: snapshot) {
                cached[channel] = CachedListing(rooms: rows.map(\.room), readAt: ProcessInfo.processInfo.systemUptime)
            }
        }
    }

    private static func resetCacheIfNeeded(pid: pid_t) {
        if cachePID != pid { cached.removeAll(); cachePID = pid }
    }

    /// No AXPress, focus changes, navigation, or network authentication occurs here.
    /// A missing mounted page is an unavailable inventory, not an empty account.
    static func load(_ channel: Channel) async -> Result<Listing, Failure> {
        do {
            try Task.checkCancellation()
            let context = try Controls.context()
            resetCacheIfNeeded(pid: context.pid)
            let windows = mountedWindows(app: context.app, focused: context.window)
            var rooms: [Room] = []
            var mounted = false
            var seen = Set<String>()
            for window in windows.prefix(8) {
                try Task.checkCancellation()
                try validateProcess(context.pid)
                guard let page = Controls.primaryPage(window), supports(channel, page: page) else { continue }
                let isFocusedFollowPage = channel == .following && page.url.path == "/follow" && CFEqual(window, context.window)
                let deadline = ProcessInfo.processInfo.systemUptime + (isFocusedFollowPage ? 2 : 0)
                var listed: [Candidate]?
                repeat {
                    if let snapshot = try? read(window: window, pid: context.pid, app: context.app),
                       Controls.primaryPage(window)?.url == page.url {
                        listed = try? candidates(channel, in: snapshot)
                    }
                    if listed != nil || ProcessInfo.processInfo.systemUptime >= deadline { break }
                    try await Task.sleep(for: .milliseconds(120))
                    try validateProcess(context.pid)
                } while true
                guard let listed else { continue }
                mounted = true
                for candidate in listed where seen.insert(candidate.room.id).inserted {
                    rooms.append(candidate.room)
                }
            }
            try Task.checkCancellation()
            try validateProcess(context.pid)
            var notice: String?
            if mounted {
                if channel == .following { notice = "来自抖音当前已加载的关注主播" }
                cached[channel] = CachedListing(rooms: rooms, readAt: ProcessInfo.processInfo.systemUptime)
            } else if let recent = cached[channel], ProcessInfo.processInfo.systemUptime - recent.readAt < (channel == .following ? 7_200 : 180) {
                rooms = recent.rooms
                if channel == .following {
                    let minutes = Int((ProcessInfo.processInfo.systemUptime - recent.readAt) / 60)
                    notice = minutes == 0 ? "来自刚刚打开的抖音关注列表" : "来自约 \(minutes) 分钟前打开的关注列表，开播状态以进入时为准"
                }
            }
            let nativeAge = cached[.following].map { ProcessInfo.processInfo.systemUptime - $0.readAt }
            if channel == .following, !mounted, rooms.isEmpty || (nativeAge ?? 0) > 180,
               let reading = try await DouyinFollowedLiveSource.rooms(pid: context.pid) {
                // A partial read with unresolved statuses cannot establish that
                // the previously observed native list has gone offline.
                if !reading.rooms.isEmpty || rooms.isEmpty || (!reading.partial && reading.unverifiedCount == 0) {
                    rooms = reading.rooms
                    notice = reading.notice
                }
            }
            var publicFailure = false
            if channel == .recommended || (channel == .live && rooms.isEmpty) {
                do {
                    let publicRooms = try await (channel == .recommended ? DouyinPublicLiveFeed.recommendations() : DouyinPublicLiveFeed.directory())
                    try Task.checkCancellation()
                    try validateProcess(context.pid)
                    // A native preview has no numeric room ID; keep it as its own
                    // author-bound source and de-duplicate public numeric identities.
                    var identifiers = Set(rooms.map(\.id))
                    for room in publicRooms where room.channel == channel && identifiers.insert(room.id).inserted {
                        rooms.append(room)
                    }
                } catch is CancellationError { throw CancellationError() }
                catch { publicFailure = true }
            }
            try Task.checkCancellation()
            try validateProcess(context.pid)
            let message: String?
            if !rooms.isEmpty { message = nil }
            else if publicFailure { message = "\(channel.rawValue)直播暂时读取失败，请稍后重试" }
            else if !mounted { message = "当前客户端未加载\(channel.rawValue)列表" }
            else {
                switch channel {
                case .featured: message = "当前精选页没有可确认的直播间"
                case .following: message = "当前已加载的关注列表没有可确认的直播间"
                case .recommended: message = "当前推荐页没有可确认的直播预览"
                case .live: message = "直播列表尚未加载，请稍后重试"
                }
            }
            return .success(Listing(channel: channel, rooms: rooms, emptyMessage: message, notice: notice))
        } catch is CancellationError { return .failure(Failure("直播选台已取消")) }
        catch let failure as Failure { return .failure(failure) }
        catch { return .failure(Failure(error.localizedDescription)) }
    }

    static func openNativeChannel(_ channel: Channel) async -> String? {
        guard !opening else { return "抖音正在切换页面，请稍候" }
        opening = true
        defer { opening = false }
        do {
            try Task.checkCancellation()
            let pid = try Controls.context().pid
            if DouyinLiveOptions.isMiniWindow(),
               let error = cancellable({ DouyinLiveOptions.returnToLargeWindow() }) { return error }
            let current = try Controls.context()
            if let page = Controls.primaryPage(current.window), Controls.isLivePage(page),
               let error = cancellable({ Controls.goHome() }) { return error }
            try validateProcess(pid)
            return await DouyinFeedNavigation.openCategory(named: channel.rawValue)
        } catch is CancellationError { return "已取消切换频道" }
        catch { return error.localizedDescription }
    }

    /// Re-resolve the selected source and identity immediately before AXPress.
    /// Numeric directory/follow identities and author-bound previews are separate.
    static func open(_ room: Room) async -> String? {
        guard !opening else { return "抖音正在进入直播间，请稍候" }
        opening = true
        defer { opening = false }
        do {
            try Task.checkCancellation()
            let context = try Controls.context()
            let pid = context.pid
            if let page = Controls.primaryPage(context.window), Controls.liveRoomID(page.url) == room.id { return nil }
            rememberMountedChannels()
            if DouyinLiveOptions.isMiniWindow() {
                if let error = cancellable({ DouyinLiveOptions.returnToLargeWindow() }) { throw Failure(error) }
            }
            let current = try Controls.context()
            try validateProcess(pid)
            let page = Controls.primaryPage(current.window)
            let onSource = page.map { supports(room.channel, page: $0) } == true
            let inLiveDirectory = onSource && room.channel == .following && page?.url.host == "live.douyin.com"
            let directoryTarget = inLiveDirectory ? try nativeTarget(for: room, pid: pid) : nil
            if !onSource || (inLiveDirectory && directoryTarget == nil) {
                // Leaving the old player is deferred until the user confirms a row.
                if let error = cancellable({ Controls.goHome() }) { throw Failure(error) }
                try Task.checkCancellation()
                if room.channel != .recommended {
                    let error = await DouyinFeedNavigation.openCategory(named: room.channel.rawValue)
                    if let error, !room.id.allSatisfy(\.isNumber) { throw Failure(error) }
                }
            }
            try Task.checkCancellation()
            try validateProcess(pid)
            let preview = room.id.hasPrefix("preview:")
            let target: (snapshot: Snapshot, index: Int)
            if let native = directoryTarget {
                target = native
            } else if let native = try await waitForNativeTarget(room, pid: pid) {
                target = native
            } else if !preview, !room.id.isEmpty, room.id.allSatisfy(\.isNumber) {
                target = try await searchExactRoom(room, pid: pid)
            } else {
                throw Failure("当前页面未找到所选直播间，请刷新后重新选择")
            }
            try Task.checkCancellation()
            try cancellable {
                try Controls.withOperation {
                    try Controls.press(target.index, in: target.snapshot, requireVisible: false)
                    try Controls.waitForPage("抖音尚未确认进入所选直播间，请稍后重试",
                                             in: target.snapshot, timeout: room.channel == .following ? 8 : 5) { page in
                        if preview { return Controls.liveRoomAuthor(page) == room.title }
                        return Controls.liveRoomID(page.url) == room.id
                    }
                }
            }
            return nil
        } catch is CancellationError { return "直播选台已取消" }
        catch { return error.localizedDescription }
    }

    private static func waitForNativeTarget(_ room: Room, pid: pid_t) async throws -> (Snapshot, Int)? {
        guard room.channel == .following else { return try nativeTarget(for: room, pid: pid) }
        // The follow URL is published before its account's live rows are mounted.
        // Give the exact row time to appear before falling back to search.
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        repeat {
            if let target = try nativeTarget(for: room, pid: pid) { return target }
            try await Task.sleep(for: .milliseconds(100))
        } while ProcessInfo.processInfo.systemUptime < deadline
        return nil
    }

    private static func nativeTarget(for room: Room, pid: pid_t) throws -> (Snapshot, Int)? {
        try Task.checkCancellation()
        try validateProcess(pid)
        guard let snapshot = try? Controls.snapshot(), snapshot.pid == pid,
              let candidates = try? candidates(room.channel, in: snapshot, selecting: room),
              let match = candidates.first(where: { $0.room.id == room.id }) else { return nil }
        if room.id.hasPrefix("preview:"), match.room.profileURL?.path != room.profileURL?.path {
            throw Failure("直播预览主播已变化，请重新选择")
        }
        return (snapshot, match.index)
    }

    /// Search is only a route to an exact live URL, never an identity match by name.
    /// The field is the unique header search sibling of the client's 搜索 button.
    private static func searchExactRoom(_ room: Room, pid: pid_t) async throws -> (Snapshot, Int) {
        try Task.checkCancellation()
        try validateProcess(pid)
        let snapshot = try Controls.snapshot()
        let fields = snapshot.nodes.indices.filter {
            let node = snapshot.nodes[$0]
            return node.role == kAXTextFieldRole && node.rect.minY >= snapshot.bounds.minY
                && node.rect.maxY < snapshot.bounds.minY + 70 && node.rect.width >= 180
        }
        let buttons = snapshot.nodes.indices.filter {
            let node = snapshot.nodes[$0]
            return node.role == kAXButtonRole && node.rect.maxY < snapshot.bounds.minY + 70
                && Controls.attribute(node.element, kAXTitleAttribute) as? String == "搜索"
        }
        guard fields.count == 1, buttons.count == 1, let field = fields.first, let button = buttons.first,
              let fieldParent = snapshot.nodes[field].parent,
              let searchParent = snapshot.nodes[fieldParent].parent,
              snapshot.nodes[button].parent == searchParent else {
            throw Failure("没有找到抖音顶部搜索入口，请返回客户端主页面后重试")
        }
        try cancellable {
            try Controls.withOperation {
                try Controls.validate(snapshot)
                guard AXUIElementSetAttributeValue(snapshot.nodes[field].element, kAXValueAttribute as CFString,
                                                   room.title as CFString) == .success else {
                    throw Failure("抖音搜索框当前不可用")
                }
                try Controls.press(button, in: snapshot)
            }
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 6
        repeat {
            try Task.checkCancellation()
            try validateProcess(pid)
            if let current = try? Controls.snapshot(), let page = Controls.primaryPage(current.window),
               ["douyin.com", "www.douyin.com"].contains(page.url.host ?? ""),
               page.url.pathComponents.contains("search") {
                let links = current.nodes.indices.filter {
                    let node = current.nodes[$0]
                    return node.role == "AXLink" && node.url.flatMap(Controls.liveRoomID) == room.id
                        && Controls.hasPress(node.element) && Controls.visible(node.rect, in: current)
                }
                if let link = links.first { return (current, link) }
            }
            try await Task.sleep(for: .milliseconds(80))
        } while ProcessInfo.processInfo.systemUptime < deadline
        throw Failure("抖音搜索未找到所选直播间，请刷新列表后重新选择")
    }

    private static func cancellable<T>(_ operation: () throws -> T) rethrows -> T {
        let previous = Controls.operationCancellation
        Controls.operationCancellation = { previous?() == true || Task.isCancelled }
        defer { Controls.operationCancellation = previous }
        return try operation()
    }

    private static func supports(_ channel: Channel, page: Controls.Page) -> Bool {
        guard Controls.liveRoomID(page.url) == nil else { return false }
        switch channel {
        case .featured:
            return ["douyin.com", "www.douyin.com"].contains(page.url.host ?? "") && page.url.path == "/jingxuan"
        case .recommended:
            return ["douyin.com", "www.douyin.com"].contains(page.url.host ?? "")
                && (page.url.path == "/" || page.url.path.isEmpty)
        case .following:
            return (["douyin.com", "www.douyin.com"].contains(page.url.host ?? "") && page.url.path == "/follow")
                || (page.url.host == "live.douyin.com" && page.url.path == "/")
        case .live: return page.url.host == "live.douyin.com" && page.url.path == "/"
        }
    }

    private static func candidates(_ channel: Channel, in snapshot: Snapshot, selecting room: Room? = nil) throws -> [Candidate] {
        guard let page = Controls.primaryPage(snapshot.window), supports(channel, page: page) else { return [] }
        switch channel {
        case .recommended: return previews(in: snapshot, page: page)
        case .following:
            if page.url.host == "live.douyin.com" {
                let rows = unique(snapshot.nodes.indices.compactMap { index in
                    let node = snapshot.nodes[index]
                    guard node.role == "AXLink", let url = node.url, let id = Controls.liveRoomID(url),
                          let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                          query.contains(where: { $0.name == "follow_status" && $0.value == "1" }),
                          query.contains(where: { $0.name == "web_live_page" && $0.value == "follow" }),
                          node.label.hasSuffix("头像 直播中") else { return nil }
                    let name = String(node.label.dropLast("头像 直播中".count))
                    guard !name.isEmpty else { return nil }
                    return Candidate(room: Room(id: id, title: name, channel: channel, sourcePageURL: page.url), index: index)
                })
                guard !rows.isEmpty else { throw Failure("直播广场尚未显示关注主播") }
                return rows
            }
            return try following(in: snapshot, page: page, selecting: room)
        case .featured, .live:
            return unique(snapshot.nodes.indices.compactMap { index in
                let node = snapshot.nodes[index]
                guard node.role == "AXLink", node.classes.contains("LiveLinkA"),
                      let url = node.url, let id = Controls.liveRoomID(url), !node.label.isEmpty,
                      !node.label.contains("进入直播间"), node.label.contains(" @") else { return nil }
                let profiles = Controls.descendants(of: index, in: snapshot).filter {
                    snapshot.nodes[$0].role == "AXLink" && snapshot.nodes[$0].url?.path.hasPrefix("/user/") == true
                }
                guard profiles.count == 1, let profile = profiles.first else { return nil }
                let name = snapshot.nodes[profile].label.trimmingCharacters(in: .whitespacesAndNewlines)
                let author = name.hasPrefix("@") ? String(name.dropFirst()) : name
                guard !author.isEmpty else { return nil }
                return Candidate(room: Room(id: id, title: author, subtitle: node.label, channel: channel,
                                            sourcePageURL: page.url), index: index)
            })
        }
    }

    private static func unique(_ rows: [Candidate]) -> [Candidate] {
        var seen = Set<String>()
        return rows.filter { seen.insert($0.room.id).inserted }
    }

    static func followSection(_ name: String, in snapshot: DouyinControls.Snapshot) -> (index: Int, count: Int)? {
        let prefix = name + "("
        var lists: [(Int, Int)] = []
        for list in snapshot.nodes.indices where snapshot.nodes[list].role == kAXListRole {
            var current = list
            for _ in 0..<3 {
                guard let parent = snapshot.nodes[current].parent else { break }
                if let previous = snapshot.nodes.indices.last(where: { $0 < current && snapshot.nodes[$0].parent == parent }) {
                    let texts = ([previous] + Controls.descendants(of: previous, in: snapshot)).filter {
                        snapshot.nodes[$0].role == kAXStaticTextRole
                    }
                    if texts.count == 1, let text = Controls.attribute(snapshot.nodes[texts[0]].element, kAXValueAttribute) as? String,
                       text.hasPrefix(prefix), text.hasSuffix(")"),
                       let count = Int(text.dropFirst(prefix.count).dropLast()), count >= 0 {
                        lists.append((list, count)); break
                    }
                    if texts.count == 1 { break }
                }
                current = parent
            }
        }
        return lists.count == 1 ? lists.first : nil
    }

    private static func following(in snapshot: Snapshot, page: Controls.Page, selecting room: Room?) throws -> [Candidate] {
        guard let (list, count) = followSection("正在直播", in: snapshot) else {
            throw Failure("关注页的正在直播列表尚未展开或加载完成")
        }
        let rows = Controls.descendants(of: list, in: snapshot).compactMap { index -> Candidate? in
            let node = snapshot.nodes[index]
            guard node.role == "AXLink", let id = node.url.flatMap(Controls.liveRoomID) else { return nil }
            if let room {
                // The selected ID is already known. Some native rows initially expose only LiveIcon.
                guard id == room.id else { return nil }
                return Candidate(room: room, index: index)
            }
            guard node.label.hasSuffix(" LiveIcon") else { return nil }
            let name = String(node.label.dropLast(" LiveIcon".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return nil }
            return Candidate(room: Room(id: id, title: name, channel: .following, sourcePageURL: page.url), index: index)
        }
        // The client can render only part of a longer list. Every link we
        // resolved is already inside the verified 正在直播 section.
        let loaded = unique(rows)
        guard !loaded.isEmpty || count == 0 else {
            throw Failure("关注直播列表尚未加载，请稍后重试")
        }
        return loaded
    }

    private static func previews(in snapshot: Snapshot, page: Controls.Page) -> [Candidate] {
        unique(snapshot.nodes.indices.compactMap { index in
            let node = snapshot.nodes[index]
            guard node.role == "AXLink", node.classes.contains("LiveLinkA"), node.label.contains("进入直播间"),
                  Controls.visible(node.rect, in: snapshot) else { return nil }
            var ancestor = node.parent
            while let parent = ancestor {
                if snapshot.nodes[parent].classes.contains("LivePlayer_Preview") {
                    let profiles = Controls.descendants(of: parent, in: snapshot).filter {
                        let child = snapshot.nodes[$0]
                        return child.role == "AXLink" && child.classes.contains("LiveLinkA")
                            && child.url?.path.hasPrefix("/user/") == true && child.label.hasPrefix("@")
                    }
                    guard profiles.count == 1, let profile = profiles.first, let url = snapshot.nodes[profile].url else { return nil }
                    let name = String(snapshot.nodes[profile].label.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !name.isEmpty else { return nil }
                    return Candidate(room: Room(id: "preview:" + url.path, title: name, subtitle: "推荐页正在直播",
                                                channel: .recommended, sourcePageURL: page.url, profileURL: url), index: index)
                }
                ancestor = snapshot.nodes[parent].parent
            }
            return nil
        })
    }

    private static func validateProcess(_ pid: pid_t) throws {
        try Controls.checkCancellation()
        guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleID,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            throw Failure("抖音前台应用已改变，请重新打开选台")
        }
    }

    /// The shared reader intentionally requires the focused window for actions.
    /// Inventory may inspect another already mounted window of this same process,
    /// without raising it or changing focus. No references escape into a later action.
    private static func read(window: AXUIElement, pid: pid_t, app: AXUIElement) throws -> Snapshot {
        try Task.checkCancellation()
        try validateProcess(pid)
        let snapshot = try Controls.snapshot(context: (pid, app, window), navigationOnly: false)
        try validateProcess(pid)
        return snapshot
    }
}
