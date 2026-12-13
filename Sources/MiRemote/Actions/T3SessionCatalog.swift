import Foundation
import SQLite3

/// T3 Code 0.1.16. Use only the local shell projection, never the message tables,
/// credentials or a running server connection. Bind links to this snapshot's environment.
struct T3SessionCatalog: Sendable {
    var snapshot = CodexSessions.Snapshot()
    var environment = ""

    static func load(directory: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".t3/userdata")) -> Self {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard let environment = try? String(contentsOf: directory.appendingPathComponent("environment-id"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
              validID(environment),
              sqlite3_open_v2(directory.appendingPathComponent("statev2.sqlite").path, &db,
                              SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            return Self(snapshot: .init(error: "未找到 T3 Code 本机环境或会话索引。"))
        }
        sqlite3_busy_timeout(db, 250)
        return read(db, environment: environment)
    }

    private static func read(_ db: OpaquePointer, environment: String) -> Self {
        // A single LEFT JOIN also preserves empty projects. Mirror T3's exclusions
        // for child agents, side chats, delegated tasks and transferred threads.
        let sql = """
            SELECT p.project_id, p.title, t.thread_id, t.title,
                   (julianday(t.updated_at) - 2440587.5) * 86400
              FROM projection_projects p
              LEFT JOIN orchestration_v2_projection_threads t
                ON t.project_id = p.project_id AND t.archived_at IS NULL AND t.deleted_at IS NULL
               AND json_extract(t.payload_json, '$.lineage.relationshipToParent') IS NOT 'subagent'
               AND json_extract(t.payload_json, '$.lineage.sideChat') IS NOT 1
               AND json_extract(t.payload_json, '$.lineage.workflowStep') IS NOT 1
               AND json_type(t.payload_json, '$.delegatedFrom') IS NOT 'object'
               AND json_extract(t.payload_json, '$.handoff.state') IS NOT 'departed'
             WHERE p.archived_at IS NULL AND p.deleted_at IS NULL
             ORDER BY p.pinned_at DESC, p.updated_at DESC, p.project_id, t.updated_at DESC
            """
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let failure = Self(snapshot: .init(error: "T3 Code 会话索引忙或格式不兼容，请稍后重试。"))
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return failure }
        func column(_ index: Int32) -> String {
            sqlite3_column_text(statement, index).map { String(cString: $0) } ?? ""
        }
        var result = Self(environment: environment)
        var projects = Set<String>()
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                let project = column(0), name = column(1), id = column(2)
                if projects.insert(project).inserted {
                    result.snapshot.sidebarProjects.append(.init(id: project, name: name, hostID: nil, roots: []))
                }
                guard !id.isEmpty else { continue }
                guard validID(id) else { return failure }
                result.snapshot.entries.append(.init(id: id, name: column(3), updatedAt: sqlite3_column_double(statement, 4),
                                                     projectID: project, projectName: name))
            case SQLITE_DONE: return result
            default: return failure
            }
        }
    }

    private static func validID(_ id: String) -> Bool {
        (1...256).contains(id.utf8.count) && id.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 95, 58].contains($0)
        }
    }

    func link(to id: String) -> URL? {
        guard Self.validID(environment), Self.validID(id), snapshot.entries.contains(where: { $0.id == id }) else { return nil }
        return URL(string: "t3code://threads/\(environment)/\(id.replacingOccurrences(of: ":", with: "%3A"))")
    }

    static func selfCheck() -> Bool {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open(":memory:", &db) == SQLITE_OK, let db else { return false }
        let fixture = """
        CREATE TABLE projection_projects(project_id,title,archived_at,deleted_at,pinned_at,updated_at);
        CREATE TABLE orchestration_v2_projection_threads(project_id,thread_id,title,updated_at,archived_at,deleted_at,payload_json);
        INSERT INTO projection_projects VALUES ('a','Alpha',NULL,NULL,NULL,2),('b','Empty',NULL,NULL,NULL,1),('c','Old',1,NULL,NULL,0);
        INSERT INTO orchestration_v2_projection_threads VALUES
          ('a','t:1','Live','2026-01-01T00:00:00.000Z',NULL,NULL,'{}'),
          ('a','old','Old',NULL,1,NULL,'{}'),('a','deleted','Gone',NULL,NULL,1,'{}'),
          ('a','child','Child',NULL,NULL,NULL,'{"lineage":{"relationshipToParent":"subagent"}}'),
          ('c','missing','Old project',NULL,NULL,NULL,'{}');
        """
        guard read(db, environment: "test").snapshot.error != nil,
              sqlite3_exec(db, fixture, nil, nil, nil) == SQLITE_OK else { return false }
        let result = read(db, environment: "test")
        return result.snapshot.sidebarProjects.map(\.id) == ["a", "b"]
            && result.snapshot.entries.map(\.id) == ["t:1"]
            && result.snapshot.entries.first?.updatedAt == 1767225600
            && result.link(to: "t:1")?.absoluteString == "t3code://threads/test/t%3A1"
            && result.link(to: "child") == nil && !validID("../new?prompt=x")
    }
}
