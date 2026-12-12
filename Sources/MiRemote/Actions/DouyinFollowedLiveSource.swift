import AppKit
import ApplicationServices
import Compression
import Darwin
import Foundation

/// Account membership comes only from the client's explicitly account-bound
/// following responses. Anonymous public pages only refresh those authors' status.
enum DouyinFollowedLiveSource {
    struct Reading: Sendable {
        let rooms: [DouyinChannelBrowser.Room]
        let observedAt: Date
        let partial: Bool
        let accountID: String
        let recentAccountName: String?
        var verifiedAt: Date? = nil
        var unverifiedCount: Int = 0
        var clientObservedLive = false

        var notice: String {
            let account = recentAccountName.map { "上次使用的账号『\($0)』" } ?? "当前账号"
            let stamp = observedAt.formatted(.dateTime.month().day().hour().minute())
            let state = clientObservedLive ? "客户端近期确认在播" : (verifiedAt.map {
                "\($0.formatted(.dateTime.hour().minute())) 公开核实开播状态"
            } ?? "暂未能核实当前开播状态")
            let unavailable = unverifiedCount == 0 ? "" : "；\(unverifiedCount) 个直播间状态待确认"
            return "\(account) · \(stamp) 的关注记录\(partial ? "（已加载部分关注）" : "")；\(state)\(unavailable)"
        }
    }
    private struct Author: Sendable {
        let id: String
        let name: String
        let secID: String?
        let liveID: String?
        let followed: Bool
        var observedLive = false
    }
    private struct Page: Sendable {
        let accountID: String
        let offset: String
        let source: String
        let observedAt: Date
        let hasMore: Bool
        let users: [Author]
    }
    private struct Account: Sendable {
        let id: String?
        let name: String?
        let observedAt: Date
    }
    private struct Hint: Sendable {
        let author: Author
        let observedAt: Date
    }
    private struct Inventory: Sendable {
        let accounts: [Account]
        let pages: [Page]
        let hints: [Hint]
    }
    private struct IdentityConflict: LocalizedError {
        var errorDescription: String? { "抖音账号信息冲突，暂时无法读取关注列表" }
    }
    private static let bundleID = "com.bytedance.douyin.desktop"
    private static let rosterPath = "aweme/v1/web/user/following/list"
    private static let selfPath = "aweme/v1/web/user/profile/self"
    private static let followPaths: Set<String> = ["webcast/feed/follow_top", "webcast/web/feed/follow"]
    private static let indicatorPaths: Set<String> = [
        "/webcast/mono/h5/live_pc_indicator_container_douyin/pages/index.html",
        "/obj/byte-gurd-source-gr/webcast/mono/h5/live_pc_indicator_container_douyin/pages/index.html"
    ]
    private static let entryMagic = Data([0x30, 0x5c, 0x72, 0xa7, 0x1b, 0x6d, 0xfb, 0xfc])
    private static let footerMagic = Data([0xd8, 0x41, 0x0d, 0x97, 0x45, 0x6f, 0xfa, 0xf4])

    @MainActor
    static func rooms(pid: pid_t) async throws -> Reading? {
        guard NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == bundleID,
              let launch = processLaunchDate(pid) else { return nil }
        let identity = try viewerID(pid: pid)
        let result = try await Reader.shared.read(identity: identity)
        try Task.checkCancellation()
        guard NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == bundleID,
              processLaunchDate(pid) == launch, try viewerID(pid: pid) == identity else { return nil }
        return result
    }

    /// Reuse the client's pruned AX snapshot: the embedded indicator belongs to
    /// the viewer. Generic user_id, anchor_id, links and profile pages do not.
    @MainActor
    private static func viewerID(pid: pid_t) throws -> String? {
        try Task.checkCancellation()
        guard AXIsProcessTrusted(), let context = try? DouyinControls.context(), context.pid == pid,
              let snapshot = try? DouyinControls.snapshot(context: context, navigationOnly: false) else { return nil }
        var identities = Set<String>()
        for node in snapshot.nodes where node.role == "AXWebArea" {
            guard let url = node.url, url.scheme == "https",
                  ["live.douyin.com", "www.douyin.com", "lf-normal-gr-sourcecdn.bytegecko.com"].contains(url.host ?? ""),
                  indicatorPaths.contains(url.path),
                  let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { continue }
            let values = items.filter { $0.name == "user_id" }.compactMap(\.value)
            guard values.count == 1, let id = values.first, numeric(id) else { throw IdentityConflict() }
            identities.insert(id)
        }
        guard identities.count <= 1 else { throw IdentityConflict() }
        guard let current = attribute(context.app, kAXFocusedWindowAttribute), CFEqual(current, context.window) else { return nil }
        return identities.first
    }

    /// Scan once per minute, including historical records across application
    /// launches. HTTP headers and credential stores are never read.
    private static func inventory(now: Date, accountID: String? = nil) throws -> Inventory {
        let directory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/抖音/Cache/Cache_Data", isDirectory: true)
        guard let entries = try? FileManager.default.contentsOfDirectory(at: directory,
            includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
            return Inventory(accounts: [], pages: [], hints: [])
        }
        var accounts: [Account] = [], pages: [Page] = [], hints: [Hint] = []
        var recent: [URL] = [], older: [URL] = []
        for url in entries where url.lastPathComponent.hasSuffix("_0") {
            try Task.checkCancellation()
            var metadata = stat()
            guard lstat(url.path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG else { continue }
            if now.timeIntervalSince1970 - Double(metadata.st_mtimespec.tv_sec) <= 48 * 60 * 60 { recent.append(url) }
            else { older.append(url) }
        }
        func consume(_ url: URL) throws {
            try Task.checkCancellation()
            guard let (source, json) = try? response(url, paths: followPaths.union([selfPath, rosterPath])),
                  let extra = json["extra"] as? [String: Any], let stamp = extra["now"] as? Double,
                  stamp.isFinite, stamp > 0 else { return }
            let date = Date(timeIntervalSince1970: stamp / 1_000)
            guard date <= now.addingTimeInterval(60) else { return }
            let path = source.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if path == selfPath {
                let user = json["user"] as? [String: Any]
                let id = (user?["uid"] as? String).flatMap { numeric($0) ? $0 : nil }
                accounts.append(Account(id: json["status_code"] as? Int == 0 ? id : nil,
                                        name: user?["nickname"] as? String, observedAt: date))
            } else if path == rosterPath {
                if let page = readPage(source: source, json: json, date: date) { pages.append(page) }
            } else if json["status_code"] as? Int == 0 {
                let rows = (json["data"] as? [[String: Any]])
                    ?? ((json["data"] as? [String: Any])?["data"] as? [[String: Any]]) ?? []
                for row in rows where row["is_ad"] as? Bool != true && row["is_pseudo_living"] as? Bool != true {
                    // Follow feeds have no viewer ID. They can supply only room-ID
                    // hints, and must later intersect an account's own roster.
                    guard let room = (row["data"] ?? row["room"]) as? [String: Any],
                          let owner = room["owner"] as? [String: Any],
                          let id = owner["id_str"] as? String, numeric(id),
                          let name = owner["nickname"] as? String,
                          let rid = (row["web_rid"] ?? owner["web_rid"]) as? String, numeric(rid) else { continue }
                    hints.append(Hint(author: Author(id: id, name: name, secID: validSecID(owner["sec_uid"]),
                                                     liveID: rid, followed: false), observedAt: date))
                }
            }
        }
        for url in recent { try consume(url) }
        let latest = accounts.max { $0.observedAt < $1.observedAt }
        let bound = accountID ?? latest?.id
        if bound == nil || !pages.contains(where: { $0.accountID == bound && $0.offset == "0" }) {
            for url in older { try consume(url) }
        }
        return Inventory(accounts: accounts, pages: pages, hints: hints)
    }

    private static func readPage(source: URL, json: [String: Any], date: Date) -> Page? {
        guard let query = URLComponents(url: source, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        func single(_ name: String) -> String? {
            let values = query.filter { $0.name == name }.compactMap(\.value)
            return values.count == 1 ? values[0] : nil
        }
        guard let accountID = single("user_id"), numeric(accountID),
              let offset = single("offset"), !offset.isEmpty, offset.utf8.allSatisfy({ (48...57).contains($0) }),
              json["status_code"] as? Int == 0, json["myself_user_id"] as? String == accountID,
              let users = json["followings"] as? [[String: Any]] else { return nil }
        let authors = users.compactMap { user -> Author? in
            guard let id = user["uid"] as? String, numeric(id), let name = user["nickname"] as? String,
                  !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            var rid: String?, observedLive = false
            if let text = user["room_data"] as? String, let data = text.data(using: .utf8),
               let room = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               let owner = room["owner"] as? [String: Any], let value = owner["web_rid"] as? String, numeric(value) {
                rid = value
                observedLive = user["live_status"] as? Int == 1 && room["status"] as? Int == 2
            }
            return Author(id: id, name: name, secID: validSecID(user["sec_uid"]), liveID: rid,
                          followed: [1, 2].contains(user["follow_status"] as? Int ?? 0), observedLive: observedLive)
        }
        let source = (single("source_type") ?? "") + ":" + (single("is_top") ?? "")
        return Page(accountID: accountID, offset: offset, source: source, observedAt: date,
                    hasMore: (json["has_more"] as? Bool) ?? true, users: authors)
    }

    private static func validSecID(_ raw: Any?) -> String? {
        (raw as? String).flatMap { $0.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil ? $0 : nil }
    }

    private actor Reader {
        static let shared = Reader()
        private var snapshot: (date: Date, inventory: Inventory)?
        private var loading: Task<Inventory, Error>?
        private var readings: [String: (date: Date, reading: Reading)] = [:]
        private let session: URLSession

        init() {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.httpShouldSetCookies = false
            configuration.httpCookieStorage = nil
            configuration.urlCredentialStorage = nil
            configuration.urlCache = nil
            configuration.timeoutIntervalForRequest = 5
            configuration.timeoutIntervalForResource = 7
            session = URLSession(configuration: configuration)
        }

        func read(identity: String?) async throws -> Reading? {
            let now = Date()
            let inventory: Inventory
            if let snapshot, now.timeIntervalSince(snapshot.date) < 60 {
                inventory = snapshot.inventory
            } else {
                let task: Task<Inventory, Error>
                if let loading { task = loading }
                else {
                    task = Task.detached(priority: .userInitiated) { try DouyinFollowedLiveSource.inventory(now: now, accountID: identity) }
                    loading = task
                }
                do { inventory = try await task.value }
                catch { loading = nil; throw error }
                snapshot = (Date(), inventory)
                loading = nil
            }
            try Task.checkCancellation()
            let account: Account?
            if let identity {
                account = inventory.accounts.filter { $0.id == identity }.max { $0.observedAt < $1.observedAt }
            } else {
                // Latest self response wins; a later logged-out/error response
                // suppresses older identity. Never claim this is the current login.
                let latest = inventory.accounts.max { $0.observedAt < $1.observedAt }
                guard let latest, latest.id != nil,
                      Set(inventory.accounts.filter { $0.observedAt == latest.observedAt }.compactMap(\.id)).count == 1 else { return nil }
                account = latest
            }
            guard let accountID = identity ?? account?.id else { return nil }
            let cacheKey = (identity == nil ? "last:" : "current:") + accountID
            if let cached = readings[cacheKey], now.timeIntervalSince(cached.date) < 60 { return cached.reading }
            let pages = inventory.pages.filter { $0.accountID == accountID }
            guard let first = pages.filter({ $0.offset == "0" }).max(by: { $0.observedAt < $1.observedAt }) else { return nil }
            let generation = pages.filter {
                $0.source == first.source && abs($0.observedAt.timeIntervalSince(first.observedAt)) <= 120
            }.sorted { $0.observedAt > $1.observedAt }
            var authors: [String: Author] = [:], order: [String] = [], observedBy: [String: Date] = [:]
            for page in generation {
                for author in page.users where authors[author.id] == nil {
                    authors[author.id] = author
                    observedBy[author.id] = page.observedAt
                    order.append(author.id)
                }
            }
            // Historical account-bound rooms and follow-feed hints can recover a
            // stable web_rid even when the latest roster says an author was offline.
            var hints = inventory.hints
            for page in pages {
                hints.append(contentsOf: page.users.filter { $0.liveID != nil }.map { Hint(author: $0, observedAt: page.observedAt) })
            }
            var roomHints: [String: Hint] = [:]
            for hint in hints {
                guard let known = authors[hint.author.id], known.followed,
                      known.secID == nil || hint.author.secID == known.secID else { continue }
                if roomHints[known.id].map({ $0.observedAt < hint.observedAt }) ?? true { roomHints[known.id] = hint }
            }
            let candidates: [Author] = order.compactMap { id in
                guard let author = authors[id], author.followed,
                      let rid = author.liveID ?? roomHints[id]?.author.liveID else { return nil }
                return Author(id: id, name: author.name, secID: author.secID, liveID: rid, followed: true,
                              observedLive: author.observedLive)
            }
            var statuses: [String: PublicStatus] = [:]
            var freshClientIDs = Set<String>(), freshClientKnownIDs = Set<String>()
            for author in candidates {
                if let date = observedBy[author.id], now.timeIntervalSince(date) >= -60,
                   now.timeIntervalSince(date) <= 30 * 60 {
                    // live_status=1 + room_data.status=2 is authenticated client
                    // evidence. Old room-ID hints cannot turn an offline row live.
                    freshClientKnownIDs.insert(author.id)
                    statuses[author.id] = author.observedLive ? .live : .offline
                    if author.observedLive { freshClientIDs.insert(author.id) }
                }
            }
            let stale = candidates.filter { statuses[$0.id] == nil }
            // Bounded parallelism keeps refresh responsive without flooding Douyin.
            for start in stride(from: 0, to: stale.count, by: 6) {
                try Task.checkCancellation()
                let batch = Array(stale[start..<min(start + 6, stale.count)])
                let results = await withTaskGroup(of: (String, PublicStatus).self) { group in
                    for author in batch {
                        group.addTask { (author.id, await Self.verify(author, session: self.session)) }
                    }
                    var results: [(String, PublicStatus)] = []
                    for await result in group { results.append(result) }
                    return results
                }
                for (id, status) in results { statuses[id] = status }
            }
            try Task.checkCancellation()
            var seen = Set<String>(), output: [DouyinChannelBrowser.Room] = [], historical: [DouyinChannelBrowser.Room] = []
            var unknown = 0, verified = false
            for author in candidates {
                guard let rid = author.liveID, seen.insert(rid).inserted else { continue }
                let status = statuses[author.id] ?? .unknown
                if status == .offline {
                    if !freshClientKnownIDs.contains(author.id) { verified = true }
                    continue
                }
                let subtitle: String
                if status == .live {
                    if freshClientIDs.contains(author.id) { subtitle = "客户端近期确认正在直播" }
                    else { verified = true; subtitle = "公开直播间已确认正在直播" }
                } else {
                    unknown += 1
                    // Only the latest own-roster row's actual live evidence can
                    // become a labelled historical fallback. Feed hints cannot.
                    guard author.observedLive else { continue }
                    subtitle = "上次在播 · 当前状态待确认"
                }
                let room = DouyinChannelBrowser.Room(id: rid, title: author.name, subtitle: subtitle, channel: .following,
                                    sourcePageURL: URL(string: "https://www.douyin.com/follow"),
                                    profileURL: author.secID.flatMap { URL(string: "https://www.douyin.com/user/\($0)") })
                if status == .live { output.append(room) } else { historical.append(room) }
            }
            output.append(contentsOf: historical)
            let reading = Reading(rooms: output, observedAt: generation.map(\.observedAt).min() ?? first.observedAt,
                                  partial: first.hasMore, accountID: accountID,
                                  recentAccountName: identity == nil ? (account?.name ?? accountID) : nil,
                                  verifiedAt: verified ? Date() : nil, unverifiedCount: unknown,
                                  clientObservedLive: !freshClientIDs.isEmpty)
            readings[cacheKey] = (Date(), reading)
            return reading
        }

        private enum PublicStatus: Sendable { case live, offline, unknown }

        /// The public page must match the followed author's exact uid/sec_uid.
        /// Recommended cards, login state and unrelated nested room objects cannot
        /// establish either membership or status.
        private static func verify(_ author: Author, session: URLSession) async -> PublicStatus {
            guard let rid = author.liveID, let url = URL(string: "https://live.douyin.com/\(rid)") else { return .unknown }
            var request = URLRequest(url: url)
            request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 Chrome/136.0 Safari/537.36", forHTTPHeaderField: "User-Agent")
            do {
                let (data, response) = try await session.data(for: request)
                guard !Task.isCancelled, let http = response as? HTTPURLResponse, http.statusCode == 200,
                      http.url?.host == "live.douyin.com", http.url?.path == "/" + rid,
                      data.count <= 8 * 1_024 * 1_024, let html = String(data: data, encoding: .utf8) else { return .unknown }
                var rest = html[...]
                while let start = rest.range(of: "self.__pace_f.push("),
                      let end = rest[start.upperBound...].range(of: ")</script>") {
                    let payload = rest[start.upperBound..<end.lowerBound]
                    rest = rest[end.upperBound...]
                    guard payload.contains("roomStore"),
                          let chunk = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [Any],
                          let record = chunk.last as? String, let colon = record.firstIndex(of: ":"),
                          let node = try? JSONSerialization.jsonObject(with: Data(record[record.index(after: colon)...].utf8)) as? [Any],
                          let props = node.last as? [String: Any], let state = props["state"] as? [String: Any],
                          let store = state["roomStore"] as? [String: Any], let info = store["roomInfo"] as? [String: Any],
                          let room = info["room"] as? [String: Any], let owner = room["owner"] as? [String: Any],
                          owner["id_str"] as? String == author.id,
                          author.secID == nil || owner["sec_uid"] as? String == author.secID,
                          let status = room["status"] as? Int else { continue }
                    if status == 2 { return .live }
                    if status == 4 { return .offline }
                }
            } catch {}
            return .unknown
        }
    }

    /// Only explicitly allowed endpoint bodies are decoded. HTTP stream 0 is
    /// skipped, including any response headers or authentication material.
    private static func response(_ url: URL, fileSize suppliedSize: Int? = nil, paths: Set<String>) throws -> (URL, [String: Any])? {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW)
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        guard let header = try handle.read(upToCount: 24), header.count == 24,
              header.prefix(8) == entryMagic, little(header, 8, 4) == 5,
              let keyLength = little(header, 12, 4), keyLength > 0, keyLength <= 8_192,
              let keyData = try handle.read(upToCount: keyLength), keyData.count == keyLength,
              let key = String(data: keyData, encoding: .utf8),
              paths.contains(where: { key.contains("/" + $0) }),
              let start = key.range(of: "https://"),
              let source = URL(string: String(key[start.lowerBound...])), source.scheme == "https",
              ["www.douyin.com", "douyin.com", "live.douyin.com"].contains(source.host ?? ""),
              paths.contains(source.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))) else { return nil }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG else { return nil }
        let fileSize = suppliedSize ?? Int(metadata.st_size)
        guard fileSize >= 104, fileSize <= 8 * 1_024 * 1_024 else { return nil }
        let bodyStart = 24 + keyLength
        // Chromium stream 0 contains HTTP headers and is deliberately skipped.
        // Its final EOF gives the size needed to locate stream 1 without reading it.
        try handle.seek(toOffset: UInt64(fileSize - 24))
        guard let footer = try handle.read(upToCount: 24), footer.count == 24,
              footer.prefix(8) == footerMagic, let flags = little(footer, 8, 4), flags & ~3 == 0,
              let headerSize = little(footer, 16, 4), headerSize <= fileSize else { return nil }
        let hashSize = flags & 2 == 0 ? 0 : 32
        let bodyEnd = fileSize - 24 - hashSize - headerSize - 24
        guard bodyEnd > bodyStart, bodyEnd - bodyStart <= 4 * 1_024 * 1_024 else { return nil }
        // Chromium only defines stream_size for stream 0; stream 1 often
        // legitimately stores zero here. Its length comes from the outer footer.
        try handle.seek(toOffset: UInt64(bodyEnd))
        guard let bodyFooter = try handle.read(upToCount: 24), bodyFooter.count == 24,
              bodyFooter.prefix(8) == footerMagic,
              let bodyFlags = little(bodyFooter, 8, 4), bodyFlags & ~3 == 0 else { return nil }
        try Task.checkCancellation()
        try handle.seek(toOffset: UInt64(bodyStart))
        guard let compressed = try handle.read(upToCount: bodyEnd - bodyStart), compressed.count == bodyEnd - bodyStart,
              let json = decode(compressed) else { return nil }
        return (source, json)
    }

    private static func decode(_ data: Data) -> [String: Any]? {
        if let plain = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] { return plain }
        var capacity = 256 * 1_024
        while capacity <= 16 * 1_024 * 1_024 {
            if Task.isCancelled { return nil }
            var output = Data(count: capacity)
            let count = output.withUnsafeMutableBytes { target in
                data.withUnsafeBytes { source in
                    compression_decode_buffer(target.bindMemory(to: UInt8.self).baseAddress!, capacity,
                        source.bindMemory(to: UInt8.self).baseAddress!, data.count, nil, COMPRESSION_BROTLI)
                }
            }
            if count > 0 {
                output.count = count
                return (try? JSONSerialization.jsonObject(with: output)) as? [String: Any]
            }
            capacity *= 2
        }
        return nil
    }

    private static func little(_ bytes: Data, _ offset: Int, _ count: Int) -> Int? {
        guard offset >= 0, count > 0, count <= 8, offset + count <= bytes.count else { return nil }
        var value: UInt64 = 0
        for index in 0..<count { value |= UInt64(bytes[offset + index]) << (index * 8) }
        return value <= UInt64(Int.max) ? Int(value) : nil
    }
    private static func numeric(_ value: String) -> Bool {
        !value.isEmpty && value.count <= 24 && value.utf8.allSatisfy { $0 >= 48 && $0 <= 57 } && value != "0"
    }
    private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        AXUIElementSetMessagingTimeout(element, 0.025)
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }
    private static func parseURL(_ value: CFTypeRef?) -> URL? {
        (value as? URL) ?? (value as? String).flatMap(URL.init(string:))
    }
    private static func processLaunchDate(_ pid: pid_t) -> Date? {
        var info = proc_bsdinfo()
        let size = MemoryLayout<proc_bsdinfo>.size
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(size)) == size,
              info.pbi_start_tvsec > 0 else { return nil }
        return Date(timeIntervalSince1970: Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1_000_000)
    }
}
