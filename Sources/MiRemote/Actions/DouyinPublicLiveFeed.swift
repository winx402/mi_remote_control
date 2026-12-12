import Foundation

/// Public, read-only Douyin listings. These requests do not share the desktop
/// client's cookies, credentials, viewing history or currently playing room.
actor DouyinPublicLiveFeed {
    private typealias Room = DouyinChannelBrowser.Room
    private typealias Channel = DouyinChannelBrowser.Channel
    private static let shared = DouyinPublicLiveFeed()
    private let session: URLSession
    private var cached: [Channel: (date: ContinuousClock.Instant, rooms: [Room])] = [:]

    private init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 6
        configuration.timeoutIntervalForResource = 10
        session = URLSession(configuration: configuration)
    }

    static func recommendations() async throws -> [DouyinChannelBrowser.Room] {
        try await shared.rooms(in: .recommended)
    }

    static func directory() async throws -> [DouyinChannelBrowser.Room] {
        try await shared.rooms(in: .live)
    }

    private func rooms(in channel: Channel) async throws -> [Room] {
        try Task.checkCancellation()
        if let hit = cached[channel], hit.date.duration(to: .now) < .seconds(60) { return hit.rooms }
        let rooms: [Room]
        switch channel {
        case .recommended:
            rooms = try await recommendationRooms()
        case .live:
            rooms = try await directoryRooms()
        case .featured, .following:
            return []
        }
        try Task.checkCancellation()
        guard !rooms.isEmpty else { throw URLError(.cannotParseResponse) }
        cached[channel] = (.now, rooms)
        return rooms
    }

    private func fetch(_ url: URL, referer: String) async throws -> Data {
        var request = URLRequest(url: url)
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 Chrome/136.0 Safari/537.36", forHTTPHeaderField: "User-Agent")
        request.setValue(referer, forHTTPHeaderField: "Referer")
        let (data, response) = try await session.data(for: request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.url?.scheme == "https", http.url?.host == "live.douyin.com",
              data.count <= 8 * 1024 * 1024 else { throw URLError(.badServerResponse) }
        return data
    }

    // Feed parameters used by the desktop site's live recommendation cards.
    private func recommendationRooms() async throws -> [Room] {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "live.douyin.com"
        components.path = "/webcast/feed/"
        let source = "web_homepage_hot_web_live_card"
        let parameters = ["aid": "6383", "app_name": "douyin_web", "live_id": "1",
                          "device_platform": "web", "language": "zh-CN", "enter_from": "web_homepage_hot",
                          "channel": "channel_pc_web", "request_tag_from": "web", "need_map": "1",
                          "liveid": "1", "is_draw": "1", "inner_from_drawer": "0", "custom_count": "50",
                          "action": "load_more", "action_type": "loadmore", "enter_source": source,
                          "source_key": source, "is_ssr": "true", "maxtime": "0"]
        components.queryItems = parameters.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = components.url else { throw URLError(.badURL) }
        let data = try await fetch(url, referer: "https://www.douyin.com/")
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["status_code"] as? Int == 0, let rows = json["data"] as? [[String: Any]] else {
            throw URLError(.cannotParseResponse)
        }
        return Self.distinct(rows.compactMap { row in
            guard row["type"] as? Int == 1, row["is_ad"] as? Bool != true,
                  row["is_pseudo_living"] as? Bool != true else { return nil }
            return Self.room(row, bodyKey: "data", channel: .recommended, source: "公开直播推荐")
        })
    }

    /// The live square's official category pages include the rendered room cards
    /// in their server response. Interleave sections so one category doesn't fill the list.
    private func directoryRooms() async throws -> [Room] {
        let sections = [("4_103", "游戏"), ("4_102", "音乐"), ("4_101", "聊天")]
        let batches = try await withThrowingTaskGroup(of: (Int, [Room]).self) { tasks in
            for (index, section) in sections.enumerated() {
                tasks.addTask {
                    do {
                        let url = URL(string: "https://live.douyin.com/categorynew/")!.appendingPathComponent(section.0)
                        let data = try await self.fetch(url, referer: "https://live.douyin.com/")
                        return (index, Self.directoryCards(data, section: section.1))
                    } catch {
                        try Task.checkCancellation()
                        return (index, [])
                    }
                }
            }
            var batches = Array(repeating: [Room](), count: sections.count)
            for try await (index, rooms) in tasks { batches[index] = rooms }
            return batches
        }
        var result: [Room] = []
        for offset in 0..<(batches.map(\.count).max() ?? 0) {
            for batch in batches where batch.indices.contains(offset) { result.append(batch[offset]) }
        }
        return Self.distinct(result)
    }

    private static func directoryCards(_ data: Data, section: String) -> [Room] {
        guard let html = String(data: data, encoding: .utf8) else { return [] }
        var rest = html[...]
        while let start = rest.range(of: "self.__pace_f.push("),
              let end = rest[start.upperBound...].range(of: ")</script>") {
            let payload = rest[start.upperBound..<end.lowerBound]
            rest = rest[end.upperBound...]
            guard payload.contains("roomsData"),
                  let chunk = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [Any],
                  let record = chunk.last as? String, let colon = record.firstIndex(of: ":"),
                  let node = try? JSONSerialization.jsonObject(with: Data(record[record.index(after: colon)...].utf8)) as? [Any],
                  let props = node.last as? [String: Any], let listing = props["roomsData"] as? [String: Any],
                  let rows = listing["data"] as? [[String: Any]] else { continue }
            return rows.compactMap { room($0, bodyKey: "room", channel: .live, source: "直播广场 · " + section) }
        }
        return []
    }

    private static func room(_ row: [String: Any], bodyKey: String, channel: Channel, source: String) -> Room? {
        guard let id = row["web_rid"] as? String, !id.isEmpty, id.count <= 24,
              id.utf8.allSatisfy({ (48...57).contains($0) }),
              let body = row[bodyKey] as? [String: Any], body["status"] as? Int != 4,
              let owner = body["owner"] as? [String: Any], let nickname = owner["nickname"] as? String else { return nil }
        let name = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        let title = (body["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return Room(id: id, title: name, subtitle: title.isEmpty ? source : "\(source) · \(title)", channel: channel)
    }

    private static func distinct(_ rooms: [Room]) -> [Room] {
        var seen = Set<String>()
        return rooms.filter { seen.insert($0.id).inserted }
    }
}
