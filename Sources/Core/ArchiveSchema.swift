import Foundation

extension ContentRepository {
    var archiveOnly: Bool { get throws { try accounts.scalar("PRAGMA user_version") == 6 } }

    private func requireQuiescent() throws {
        for table in ["account_operations", "transfers", "content_operations"] {
            guard try accounts.scalar("SELECT EXISTS(SELECT 1 FROM " + table + ")") == 0 else {
                throw SyncError.message("请先在原版本完成待处理操作。")
            }
        }
        guard try accounts.scalar("SELECT count(*) FROM hard_upgrade WHERE plan IS NULL") == 1,
            try accounts.scalar("SELECT EXISTS(SELECT 1 FROM entities WHERE status='pending')") == 0,
            try accounts.scalar(
                """
                SELECT EXISTS(SELECT 1 FROM sources WHERE active=1 AND
                    (json_extract(CAST(payload AS TEXT),'$.hardLinked') IS NOT 1 OR
                     json_extract(CAST(payload AS TEXT),'$.status') IS NOT 'linked'))
                """) == 0
        else {
            throw SyncError.message("仍有旧链接、冲突或未完成操作，请先用对应版本处理。")
        }
        try accounts.rows("PRAGMA foreign_key_check") { _ in throw SyncError.persistence("关联记录不完整") }
    }

    private func validateRelationships() throws {
        for account in try accounts.accounts() {
            var last = ""
            repeat {
                let page = try entities(account.id, matching: "AND id>? ORDER BY id LIMIT 512", [.text(last)])
                guard let tail = page.last else { break }
                last = tail.id
            } while true
            last = ""
            repeat {
                let page = try sources(account.id, matching: "AND id>? ORDER BY id LIMIT 512", [.text(last)])
                guard let tail = page.last else { break }
                last = tail.id
            } while true
        }
        guard
            try accounts.scalar(
                "SELECT EXISTS(SELECT 1 FROM entities WHERE id='' OR status IS NOT json_extract(CAST(payload AS TEXT),'$.status'))"
            ) == 0,
            try accounts.scalar("SELECT EXISTS(SELECT 1 FROM sources WHERE id='')") == 0
        else {
            throw SyncError.persistence("关联状态不一致，已停止迁移")
        }
    }

    private func verifiedCopy(_ version: Int32) throws -> MigrationBackup {
        let url = accounts.url.deletingLastPathComponent().appendingPathComponent(
            "state.v\(version)-backup-\(UUID().uuidString).sqlite")
        try accounts.backup(to: url)
        return try MigrationBackup(verified: url, version: version)
    }

    func enableArchive(checkpoint: ((DatabaseMigrationCheckpoint) throws -> Void)? = nil) throws {
        if try archiveOnly {
            guard try accounts.scalar("SELECT count(*) FROM archive_upgrade") == 1,
                try accounts.scalar("SELECT count(*) FROM hard_upgrade WHERE plan IS NULL") == 1
            else {
                throw SyncError.persistence("升级记录不完整，已停止同步")
            }
            _ = try accounts.scalar("SELECT EXISTS(SELECT 1 FROM archive_absent)")
            return
        }
        if try !hardLinks {
            guard try accounts.accounts().isEmpty, try accounts.pendingSetups().isEmpty else {
                throw SyncError.message("请先使用 0.7.1 完成历史软链接迁移。")
            }
            try enableHardLinks()
        }
        try requireQuiescent()
        let backup = try verifiedCopy(5)
        try checkpoint?(.backupCreated)
        try backup.validate(in: accounts.url.deletingLastPathComponent(), version: 5)
        try accounts.transaction {
            try requireQuiescent()
            try validateRelationships()
            try accounts.execute("CREATE TABLE archive_upgrade(backup BLOB NOT NULL)")
            try accounts.execute("INSERT INTO archive_upgrade VALUES(?)", [.blob(try JSONEncoder().encode(backup))])
            try accounts.execute(
                """
                CREATE TABLE archive_absent(account_id TEXT NOT NULL,entity_id TEXT NOT NULL,since INTEGER NOT NULL,
                    PRIMARY KEY(account_id,entity_id), FOREIGN KEY(account_id,entity_id) REFERENCES entities(account_id,id) ON DELETE CASCADE)
                """)
            try accounts.execute(
                "CREATE INDEX archive_inode ON entities(account_id,json_extract(CAST(payload AS TEXT),'$.identity.inode'))"
            )
            try accounts.execute("CREATE INDEX archive_state ON entities(account_id,status)")
            try accounts.execute("CREATE INDEX archive_path ON entities(account_id,relative)")
            try accounts.execute("CREATE INDEX archive_sources ON sources(account_id,entity_id,active)")
            try accounts.execute(
                "CREATE INDEX archive_baseline ON baseline(account_id,json_extract(CAST(identity AS TEXT),'$.inode'))")
            try accounts.execute("DROP INDEX entity_content")
            try checkpoint?(.rowsCopied)
            try accounts.execute("PRAGMA user_version=6")
            try checkpoint?(.beforeCommit)
        }
    }

    func verifyArchiveRollback() throws {
        guard try archiveOnly, try accounts.scalar("SELECT count(*) FROM archive_upgrade") == 1 else {
            throw SyncError.message("没有可回退的 v6 记录。")
        }
        try requireQuiescent()
        try validateRelationships()
        try accounts.rows("SELECT backup FROM archive_upgrade") {
            let copy = try JSONDecoder().decode(MigrationBackup.self, from: accounts.blob($0, 0))
            try copy.validate(in: accounts.url.deletingLastPathComponent(), version: 5)
        }
    }

    // Preserve live relationships (including post-upgrade receipts). Never replay an old snapshot.
    func rollbackArchive(checkpoint: (() throws -> Void)? = nil) throws {
        try verifyArchiveRollback()
        _ = try verifiedCopy(6)
        try accounts.transaction {
            try requireQuiescent()
            for name in ["inode", "state", "path", "sources", "baseline"] {
                try accounts.execute("DROP INDEX archive_" + name)
            }
            try accounts.execute("DROP TABLE archive_absent")
            try accounts.execute("DROP TABLE archive_upgrade")
            try accounts.execute("CREATE INDEX entity_content ON entities(account_id,size,sha256)")
            try accounts.execute("PRAGMA user_version=5")
            try checkpoint?()
        }
    }

    func matchingArchive(_ id: String, _ key: Identity) throws -> ContentEntity? {
        try entities(
            id, matching: "AND json_extract(CAST(payload AS TEXT),'$.identity.inode')=?",
            [.integer(Int64(bitPattern: key.inode))]
        ).first { $0.identity == key }
    }

    func wasPresent(_ id: String, _ key: Identity) throws -> Bool {
        var known = false
        try accounts.rows(
            "SELECT identity FROM baseline WHERE account_id=? AND json_extract(CAST(identity AS TEXT),'$.inode')=?",
            [.text(id), .integer(Int64(bitPattern: key.inode))]
        ) {
            if try JSONDecoder().decode(Identity.self, from: accounts.blob($0, 0)) == key { known = true }
        }
        return known
    }

    func restorable(_ id: String) throws -> [ContentEntity] {
        try entities(
            id,
            matching: """
                AND status IN ('missing','conflict') AND EXISTS
                (SELECT 1 FROM sources s WHERE s.account_id=entities.account_id AND s.entity_id=entities.id AND s.active=1)
                """)
    }
}
