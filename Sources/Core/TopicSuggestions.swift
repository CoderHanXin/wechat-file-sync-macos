import Foundation

struct NewArchiveForTopics: Equatable, Sendable {
    let accountID: String
    let entityID: String
    let originalName: String
    let archiveRelative: String?

    init(accountID: String, entityID: String, originalName: String, archiveRelative: String? = nil) {
        self.accountID = accountID
        self.entityID = entityID
        self.originalName = originalName
        self.archiveRelative = archiveRelative
    }
}

struct ArchiveTopicSettings: Codable, Equatable {
    let route: MagpieTopicRoute
    let automaticallyOrganize: Bool
}

enum ArchiveTopicSuggestion: Equatable, Sendable {
    case topic(String), unknown, unavailable

    var title: String {
        switch self {
        case .topic(let topic): topic
        case .unknown: "无法判断主题"
        case .unavailable: "未能生成建议"
        }
    }
}

struct TopicSuggestion: Equatable {
    enum Status: String {
        case pending, running, suggested, unknown, unavailable
    }

    let archive: NewArchiveForTopics
    let status: Status
    let topic: String?

    var displayValue: String {
        switch status {
        case .pending: "等待分类"
        case .running: "正在分类"
        case .suggested: topic ?? "无法判断主题"
        case .unknown: "无法判断主题"
        case .unavailable: "未能生成建议"
        }
    }
}

/// This optional store has its own SQLite file. The archive database stays at v6.
final class TopicSuggestionStore {
    private let db: SQLiteConnection
    private(set) var settings: ArchiveTopicSettings?
    var route: MagpieTopicRoute? { settings?.route }

    init(url: URL) throws {
        db = try SQLiteConnection(url: url)
        try db.transaction {
            try db.execute("CREATE TABLE IF NOT EXISTS settings(id INTEGER PRIMARY KEY CHECK(id=1), route BLOB NOT NULL)")
            try db.execute("""
                CREATE TABLE IF NOT EXISTS suggestions(
                    sequence INTEGER PRIMARY KEY,
                    account_id TEXT NOT NULL, entity_id TEXT NOT NULL, filename TEXT NOT NULL,
                    status TEXT NOT NULL CHECK(status IN ('pending','running','suggested','unknown','unavailable')),
                    topic TEXT, archive_relative TEXT, UNIQUE(account_id,entity_id)
                )
                """)
            try db.execute("""
                CREATE TABLE IF NOT EXISTS organization_rules(
                    id TEXT PRIMARY KEY, account_id TEXT NOT NULL, rule BLOB NOT NULL
                )
                """)
            try db.execute("CREATE INDEX IF NOT EXISTS organization_rules_account ON organization_rules(account_id)")
            var hasArchivePath = false
            try db.rows("PRAGMA table_info(suggestions)") {
                if db.string($0, 1) == "archive_relative" { hasArchivePath = true }
            }
            if !hasArchivePath { try db.execute("ALTER TABLE suggestions ADD COLUMN archive_relative TEXT") }
            try db.execute("CREATE INDEX IF NOT EXISTS suggestions_pending ON suggestions(sequence) WHERE status='pending'")
            try db.execute("CREATE INDEX IF NOT EXISTS suggestions_account ON suggestions(account_id,sequence DESC)")
            // The previous process could already have sent the request. Do not charge it twice.
            try db.execute("UPDATE suggestions SET status='unavailable' WHERE status='running'")
        }
        try db.rows("SELECT route FROM settings WHERE id=1") {
            let data = db.blob($0, 0)
            let saved: ArchiveTopicSettings
            if let current = try? JSONDecoder().decode(ArchiveTopicSettings.self, from: data) {
                saved = current
            } else {
                let legacyRoute = try JSONDecoder().decode(MagpieTopicRoute.self, from: data)
                saved = ArchiveTopicSettings(route: legacyRoute, automaticallyOrganize: false)
            }
            if saved.route.isCodex { settings = saved }
        }
    }

    func configure(_ newRoute: MagpieTopicRoute?, automaticallyOrganize: Bool = false) throws {
        if let newRoute, !newRoute.isCodex { throw MagpieTopicError.unavailable }
        let newSettings = newRoute.map { ArchiveTopicSettings(route: $0, automaticallyOrganize: automaticallyOrganize) }
        guard newSettings != settings else { return }
        try db.transaction {
            try db.execute("DELETE FROM suggestions WHERE status IN ('pending','running')")
            if let newSettings {
                let data = try JSONEncoder().encode(newSettings)
                try db.execute("INSERT OR REPLACE INTO settings(id,route) VALUES(1,?)", [.blob(data)])
            } else {
                try db.execute("DELETE FROM settings WHERE id=1")
            }
        }
        settings = newSettings
    }

    func enqueue(_ archive: NewArchiveForTopics) throws {
        guard route != nil else { return }
        try db.execute("""
            INSERT OR IGNORE INTO suggestions(account_id,entity_id,filename,status,archive_relative) VALUES(?,?,?,'pending',?)
            """, [.text(archive.accountID), .text(archive.entityID), .text(archive.originalName),
                  archive.archiveRelative.map(SQLValue.text) ?? .null])
    }

    func next() throws -> NewArchiveForTopics? {
        guard route != nil else { return nil }
        var result: NewArchiveForTopics?
        try db.rows("""
            SELECT account_id,entity_id,filename,archive_relative FROM suggestions WHERE status='pending' ORDER BY sequence LIMIT 1
            """) {
            let relative = db.string($0, 3)
            result = NewArchiveForTopics(accountID: db.string($0, 0), entityID: db.string($0, 1), originalName: db.string($0, 2),
                                         archiveRelative: relative.isEmpty ? nil : relative)
        }
        return result
    }

    func markStarted(_ archive: NewArchiveForTopics) throws {
        try db.execute("UPDATE suggestions SET status='running' WHERE account_id=? AND entity_id=? AND status='pending'",
                       key(archive))
    }

    func discardPending(_ archive: NewArchiveForTopics) throws {
        try db.execute("DELETE FROM suggestions WHERE account_id=? AND entity_id=? AND status='pending'", key(archive))
    }

    func dropUnfinished(accountID: String, entityIDs: [String]) throws {
        try db.transaction {
            for id in Set(entityIDs) {
                try db.execute("DELETE FROM suggestions WHERE account_id=? AND entity_id=? AND status IN ('pending','running')",
                               [.text(accountID), .text(id)])
            }
        }
    }

    func finish(_ archive: NewArchiveForTopics, result: Result<String?, Error>) throws {
        let status: TopicSuggestion.Status
        let topic: String?
        switch result {
        case .success(let value):
            topic = value
            status = value == nil ? .unknown : .suggested
        case .failure:
            topic = nil
            status = .unavailable
        }
        try db.execute("""
            UPDATE suggestions SET status=?,topic=? WHERE account_id=? AND entity_id=? AND status='running'
            """, [.text(status.rawValue), topic.map(SQLValue.text) ?? .null] + key(archive))
    }

    func recent(accountID: String) throws -> [TopicSuggestion] {
        var result: [TopicSuggestion] = []
        try db.rows("""
            SELECT entity_id,filename,status,topic FROM suggestions WHERE account_id=? ORDER BY sequence DESC LIMIT 200
            """, [.text(accountID)]) {
            guard let status = TopicSuggestion.Status(rawValue: db.string($0, 2)) else { return }
            let archive = NewArchiveForTopics(accountID: accountID, entityID: db.string($0, 0), originalName: db.string($0, 1))
            result.append(TopicSuggestion(archive: archive, status: status, topic: status == .suggested ? db.string($0, 3) : nil))
        }
        return result
    }

    func cached(accountID: String, names: Set<String>) throws -> [String: ArchiveTopicSuggestion] {
        guard !names.isEmpty else { return [:] }
        var result: [String: ArchiveTopicSuggestion] = [:]
        try db.rows("""
            SELECT filename,status,topic FROM suggestions WHERE account_id=? AND status IN ('suggested','unknown')
            ORDER BY sequence DESC
            """, [.text(accountID)]) {
            let name = db.string($0, 0)
            guard names.contains(name), result[name] == nil else { return }
            result[name] = db.string($0, 1) == "suggested" ? .topic(db.string($0, 2)) : .unknown
        }
        return result
    }

    func recordManual(accountID: String, suggestions: [(ArchiveOrganizationFile, ArchiveTopicSuggestion)]) throws {
        try db.transaction {
            for (file, suggestion) in suggestions {
                let status: TopicSuggestion.Status
                let topic: SQLValue
                switch suggestion {
                case .topic(let name): status = .suggested; topic = .text(name)
                case .unknown: status = .unknown; topic = .null
                case .unavailable: continue
                }
                try db.execute("""
                    INSERT INTO suggestions(account_id,entity_id,filename,status,topic) VALUES(?,?,?,?,?)
                    ON CONFLICT(account_id,entity_id) DO UPDATE SET filename=excluded.filename,status=excluded.status,
                        topic=excluded.topic WHERE suggestions.status NOT IN ('pending','running')
                    """, [.text(accountID), .text(file.entityID), .text(file.name), .text(status.rawValue), topic])
            }
        }
    }

    func organizationRules(accountID: String) throws -> [ArchiveOrganizationRule] {
        var rules: [ArchiveOrganizationRule] = []
        try db.rows("SELECT rule FROM organization_rules WHERE account_id=? ORDER BY rowid", [.text(accountID)]) {
            rules.append(try JSONDecoder().decode(ArchiveOrganizationRule.self, from: db.blob($0, 0)))
        }
        return rules
    }

    func saveOrganizationRule(_ rule: ArchiveOrganizationRule) throws {
        let data = try JSONEncoder().encode(rule)
        try db.execute("""
            INSERT INTO organization_rules(id,account_id,rule) VALUES(?,?,?)
            ON CONFLICT(id) DO UPDATE SET rule=excluded.rule WHERE organization_rules.account_id=excluded.account_id
            """, [.text(rule.id), .text(rule.accountID), .blob(data)])
    }

    func removeOrganizationRule(id: String, accountID: String) throws {
        try db.execute("DELETE FROM organization_rules WHERE id=? AND account_id=?", [.text(id), .text(accountID)])
    }

    private func key(_ archive: NewArchiveForTopics) -> [SQLValue] {
        [.text(archive.accountID), .text(archive.entityID)]
    }
}
