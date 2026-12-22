import Foundation
import SQLite3

enum HistoricalBatchState: String { case running, paused, completed }
enum HistoricalFileState: String { case pending, linking, archived, skipped, failed }

struct HistoricalBatchProgress: Equatable {
    let id: String
    let accountID: String
    let state: HistoricalBatchState
    let total: Int
    let archived: Int
    let skipped: Int
    let failed: Int
    let notice: String?
    var processed: Int { archived + skipped + failed }
    var remaining: Int { total - processed }
}

struct HistoricalBatchFile {
    let batchID: String
    let accountID: String
    let position: Int64
    let relative: String
    let identity: Identity
    let alternateRelatives: [String]
    let state: HistoricalFileState
    let entityID: String?
    let detail: String?

    fileprivate var key: [SQLValue] { [.text(batchID), .integer(position)] }
}

extension ContentRepository {
    private func hasHistoricalBatch() throws -> Bool {
        try accounts.scalar("SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='historical_batch')") != 0
    }

    func historicalBatchProgress() throws -> HistoricalBatchProgress? {
        guard try hasHistoricalBatch() else { return nil }
        var progress: HistoricalBatchProgress?
        try accounts.rows("SELECT id,account_id,state,total,archived,skipped,failed,notice FROM historical_batch") { row in
            guard let state = HistoricalBatchState(rawValue: accounts.string(row, 2)) else {
                throw SyncError.persistence("历史补归档状态无效")
            }
            progress = HistoricalBatchProgress(id: accounts.string(row, 0), accountID: accounts.string(row, 1), state: state,
                total: Int(sqlite3_column_int64(row, 3)), archived: Int(sqlite3_column_int64(row, 4)),
                skipped: Int(sqlite3_column_int64(row, 5)), failed: Int(sqlite3_column_int64(row, 6)),
                notice: sqlite3_column_type(row, 7) == SQLITE_NULL ? nil : accounts.string(row, 7))
        }
        return progress
    }

    func startHistoricalBatch(_ preview: HistoricalArchivePreview) throws -> String {
        guard try archiveOnly, try !accounts.account(preview.accountID).removed else {
            throw SyncError.message("请先选择受管理的微信账号")
        }
        let candidates = preview.entries.filter { $0.status == .eligible }
        guard !candidates.isEmpty else { throw SyncError.message("本批没有可补归档的文件") }
        guard Set(candidates.map(\.identity)).count == candidates.count,
              candidates.allSatisfy({ ([$0.relative] + $0.alternateRelatives).allSatisfy {
                validRelativePath($0) && ReceiptIntake.isMonthlyFile($0)
              } }) else {
            throw SyncError.message("补归档候选无效，请重新检查归档范围")
        }
        let id = UUID().uuidString
        try accounts.transaction {
            guard try archiveExclusions() == preview.exclusions else {
                throw SyncError.message("归档排除设置已更新，请重新检查归档范围")
            }
            if let previous = try historicalBatchProgress(), previous.state != .completed {
                throw SyncError.message("已有未完成的历史补归档批次")
            }
            try accounts.execute("""
                CREATE TABLE IF NOT EXISTS historical_batch(
                    id TEXT PRIMARY KEY, slot INTEGER NOT NULL UNIQUE CHECK(slot=1),
                    account_id TEXT NOT NULL REFERENCES accounts(id), state TEXT NOT NULL CHECK(state IN ('running','paused','completed')),
                    total INTEGER NOT NULL CHECK(total>0), archived INTEGER NOT NULL DEFAULT 0 CHECK(archived>=0),
                    skipped INTEGER NOT NULL DEFAULT 0 CHECK(skipped>=0), failed INTEGER NOT NULL DEFAULT 0 CHECK(failed>=0),
                    notice TEXT, CHECK(archived+skipped+failed<=total))
                """)
            try accounts.execute("""
                CREATE TABLE IF NOT EXISTS historical_batch_files(
                    batch_id TEXT NOT NULL REFERENCES historical_batch(id) ON DELETE CASCADE, position INTEGER NOT NULL,
                    relative TEXT NOT NULL, identity BLOB NOT NULL, aliases BLOB NOT NULL,
                    state TEXT NOT NULL DEFAULT 'pending' CHECK(state IN ('pending','linking','archived','skipped','failed')),
                    entity_id TEXT, detail TEXT, PRIMARY KEY(batch_id,position))
                """)
            try accounts.execute("""
                CREATE INDEX IF NOT EXISTS historical_batch_remaining ON historical_batch_files(batch_id,position)
                WHERE state IN ('pending','linking')
                """)
            // Only the latest completed result is retained. This never removes archive records or files.
            try accounts.execute("DELETE FROM historical_batch WHERE state='completed'")
            try accounts.execute("INSERT INTO historical_batch(id,slot,account_id,state,total) VALUES(?,1,?,'running',?)",
                                 [.text(id), .text(preview.accountID), .integer(Int64(candidates.count))])
            let encoder = JSONEncoder()
            for (position, entry) in candidates.enumerated() {
                try accounts.execute("INSERT INTO historical_batch_files(batch_id,position,relative,identity,aliases) VALUES(?,?,?,?,?)",
                    [.text(id), .integer(Int64(position)), .text(entry.relative), .blob(try encoder.encode(entry.identity)),
                     .blob(try encoder.encode(entry.alternateRelatives))])
            }
        }
        return id
    }

    func setHistoricalBatchPaused(_ id: String, paused: Bool, notice: String? = nil) throws {
        guard let progress = try historicalBatchProgress(), progress.id == id, progress.state != .completed else {
            throw SyncError.message("没有可暂停或继续的历史补归档批次")
        }
        try accounts.execute("UPDATE historical_batch SET state=?,notice=? WHERE id=?",
            [.text(paused ? "paused" : "running"), notice.map(SQLValue.text) ?? .null, .text(id)])
    }

    func historicalBatchFiles(_ id: String) throws -> [HistoricalBatchFile] {
        guard try hasHistoricalBatch() else { return [] }
        return try readHistoricalFiles(id, clause: "ORDER BY position")
    }

    func nextHistoricalFile(_ id: String) throws -> HistoricalBatchFile? {
        try readHistoricalFiles(id, clause: "AND historical_batch_files.state IN ('pending','linking') ORDER BY position LIMIT 1").first
    }

    private func readHistoricalFiles(_ id: String, clause: String) throws -> [HistoricalBatchFile] {
        var result: [HistoricalBatchFile] = []
        let decoder = JSONDecoder()
        try accounts.rows("""
            SELECT position,relative,identity,aliases,historical_batch_files.state,entity_id,detail,account_id
            FROM historical_batch_files JOIN historical_batch ON historical_batch.id=batch_id
            WHERE batch_id=? \(clause)
            """, [.text(id)]) { row in
            guard let state = HistoricalFileState(rawValue: accounts.string(row, 4)) else {
                throw SyncError.persistence("历史补归档文件状态无效")
            }
            let identity: Identity
            let aliases: [String]
            do {
                identity = try decoder.decode(Identity.self, from: accounts.blob(row, 2))
                aliases = try decoder.decode([String].self, from: accounts.blob(row, 3))
            } catch { throw SyncError.persistence("历史补归档文件记录无法解码") }
            result.append(HistoricalBatchFile(batchID: id, accountID: accounts.string(row, 7),
                position: sqlite3_column_int64(row, 0), relative: accounts.string(row, 1),
                identity: identity, alternateRelatives: aliases, state: state,
                entityID: sqlite3_column_type(row, 5) == SQLITE_NULL ? nil : accounts.string(row, 5),
                detail: sqlite3_column_type(row, 6) == SQLITE_NULL ? nil : accounts.string(row, 6)))
        }
        return result
    }

    // These updates run inside the same transaction as the archive intent or result.
    func markHistoricalFileLinking(_ file: HistoricalBatchFile, entityID: String) throws {
        try accounts.execute("""
            UPDATE historical_batch_files SET state='linking',entity_id=?
            WHERE batch_id=? AND position=? AND state='pending'
                AND EXISTS (SELECT 1 FROM historical_batch WHERE id=batch_id AND state='running')
            """, [.text(entityID)] + file.key)
        guard sqlite3_changes(accounts.database) == 1 else { throw SyncError.persistence("历史补归档建链计划已变化") }
    }

    func finishHistoricalFile(_ file: HistoricalBatchFile, as state: HistoricalFileState, detail: String) throws {
        let counter: String
        switch state {
        case .archived: counter = "archived"
        case .skipped: counter = "skipped"
        case .failed: counter = "failed"
        default: throw SyncError.persistence("历史补归档结果状态无效")
        }
        try accounts.execute("""
            UPDATE historical_batch_files SET state=?,detail=? WHERE batch_id=? AND position=?
                AND state IN ('pending','linking')
            """, [.text(state.rawValue), .text(detail)] + file.key)
        guard sqlite3_changes(accounts.database) == 1 else { throw SyncError.persistence("历史补归档文件结果已变化") }
        try accounts.execute("""
            UPDATE historical_batch SET \(counter)=\(counter)+1,
                state=CASE WHEN archived+skipped+failed+1=total THEN 'completed' ELSE state END
            WHERE id=? AND state='running'
            """, [.text(file.batchID)])
        guard sqlite3_changes(accounts.database) == 1 else { throw SyncError.persistence("历史补归档批次已变化") }
    }
}
