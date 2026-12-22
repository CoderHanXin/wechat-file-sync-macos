import Foundation
import SQLite3

final class ArchiveWorker {
    struct RestoreResult {
        var available = 0
        var issues: [String] = []
        var notAttempted = 0
    }

    let store: ContentRepository
    let account: Account
    let root: URL
    let events: ArchiveEvents
    private var watch: ArchiveWatch?
    private let enableWatch: Bool
    private let intake: ReceiptIntake
    private let settle: TimeInterval
    private let clock: () -> Date
    private let checkpoint: ((ContentCheckpoint) throws -> Void)?
    private let didCreateArchive: ((NewArchiveForTopics) -> Void)?
    private let lease: DirectoryLease?
    private var observations = [String: Observation]()
    private var nextFull = Date.distantPast
    private var historyIssue: ScanIssue?
    private var nextMonth = Date.distantPast
    private var previousAccept: Bool?
    private var retry = Set<String>()
    private var nextRetry = Date.distantFuture
    private(set) var sourceChecks = 0
    private(set) var report = ScanReport()
    var watching: Bool { watch != nil }
    var due: Bool {
        let now = clock()
        return events.ready || now >= nextFull || now >= nextMonth || now >= nextRetry
            || observations.values.contains { now.timeIntervalSince($0.firstSeen) >= settle }
    }
    private var db: AccountRepository { store.accounts }
    private var id: String { account.id }
    private var checks: HardLinkOperations {
        HardLinkOperations(store: store, account: account, root: root, checkpoint: nil)
    }

    init(
        store: ContentRepository, account: Account, root: URL, intake: ReceiptIntake = .weChat,
        settle: TimeInterval = 15,
        watch: Bool = true, lease: DirectoryLease? = nil, clock: @escaping () -> Date = Date.init,
        didCreateArchive: ((NewArchiveForTopics) -> Void)? = nil,
        checkpoint: ((ContentCheckpoint) throws -> Void)? = nil
    ) {
        self.store = store
        self.account = account
        self.root = root
        self.intake = intake
        self.settle = settle
        self.clock = clock
        self.lease = lease
        self.checkpoint = checkpoint
        self.didCreateArchive = didCreateArchive
        events = ArchiveEvents(
            source: account.source, archive: root.appendingPathComponent(account.archiveRelative).path)
        enableWatch = watch
    }

    private func validate() throws -> URL {
        guard try store.archiveOnly, account.archiveRelative.hasPrefix("微信文件/"),
            account.archiveRelative.split(separator: "/").count == 2,
            account.source != root.path, !account.source.hasPrefix(root.path + "/"), !root.path.hasPrefix(account.source + "/"),
            let configured = try db.root(), configured.id == account.rootID,
            try canonicalDirectory(account.sourceURL).path == account.source,
            try db.scalar("SELECT EXISTS(SELECT 1 FROM content_operations WHERE account_id=?)", [.text(id)]) == 0,
            try db.scalar("SELECT EXISTS(SELECT 1 FROM transfers WHERE account_id=?)", [.text(id)]) == 0,
            try db.scalar("SELECT count(*) FROM hard_upgrade WHERE plan IS NULL") == 1
        else {
            throw SyncError.message("归档配置或操作状态不允许同步")
        }
        try checks.validateRoots()
        try configured.validateAccess(to: root)
        return try checks.archiveFolder()
    }

    func previewHistory(_ filter: HistoricalArchiveFilter) throws -> HistoricalArchivePreview {
        _ = try validate()
        let result = try HistoricalArchiveQuery(store: store, account: account, root: root, intake: intake).preview(filter)
        _ = try validate()
        return result
    }

    func scan(accept: Bool, index: ManagedRootIndex) throws {
        sourceChecks = 0
        let now = clock()
        guard due || previousAccept != accept else { return }
        let folder = try validate()
        let exclusions = try accept ? store.archiveExclusions() : ArchiveExclusions()
        if enableWatch, watch == nil { watch = ArchiveWatch(events) }
        var work = events.drain()
        var completed = false
        defer { if !completed { events.rescan() } }
        let daily = now >= nextFull
        let full = daily || work.full || previousAccept != accept
        if full {
            let names = try FileManager.default.contentsOfDirectory(atPath: account.source)
            work.months.formUnion(names.filter { ReceiptIntake.isMonthlyFile($0 + "/x") })
            try db.rows(
                "SELECT DISTINCT substr(relative,1,7) FROM sources WHERE account_id=? AND active=1", [.text(id)]
            ) {
                let month = db.string($0, 0)
                if ReceiptIntake.isMonthlyFile(month + "/x") { work.months.insert(month) }
            }
            work.files.formUnion(try store.issues(id).map(\.relative))
        }
        if now >= nextMonth {
            work.months.insert(ReceiptIntake.monthName(now))
            nextMonth = now.addingTimeInterval(watching ? 300 : 30)
        }
        if !accept {
            observations.removeAll()
            retry.removeAll()
            nextRetry = .distantFuture
        }
        if now >= nextRetry {
            work.files.formUnion(retry)
            retry.removeAll()
            nextRetry = .distantFuture
        }
        let dueNames = observations.compactMap { now.timeIntervalSince($0.value.firstSeen) >= settle ? $0.key : nil }
        work.files.formUnion(dueNames)
        var candidates = [String: FileInfo]()
        var touched = Set<String>()
        var issues = Set(try store.issues(id).map(\.relative))
        for month in work.months.sorted(by: >) {
            guard ReceiptIntake.isMonthlyFile(month + "/x") else { continue }
            let path = account.source + "/" + month
            var names = Set<String>()
            if let info = try readFileInfo(path) {
                guard info.directory, try canonicalDirectory(URL(fileURLWithPath: path)).path == path else {
                    throw SyncError.message("月份目录无效或已重定向，已停止本轮检查")
                }
                if accept {
                    names = Set(try FileManager.default.contentsOfDirectory(atPath: path).map { month + "/" + $0 })
                }
            }
            let rows = try active(month: month)
            names.formUnion(rows.keys)
            for name in names {
                work.files.remove(name)
                try inspect(
                    name, tracked: rows[name], accept: accept, exclusions: exclusions, now: now,
                    candidates: &candidates, touched: &touched, issues: &issues)
            }
        }
        for name in work.files where ReceiptIntake.isMonthlyFile(name) {
            _ = try hardPath(account.sourceURL, name)
            let row = try active(file: name)[name]
            try inspect(
                name, tracked: row, accept: accept, exclusions: exclusions, now: now,
                candidates: &candidates, touched: &touched, issues: &issues)
        }
        if full {
            do {
                try maintain(index: index, now: now)
                historyIssue = nil
            } catch let error as SQLiteStoreError { throw error } catch let error as SyncError {
                if case .persistence = error { throw error }
                historyIssue = ScanIssue(relative: "历史核对", message: error.description)
            } catch {
                historyIssue = ScanIssue(relative: "历史核对", message: String(describing: error))
            }
        } else {
            for name in work.archives where validRelativePath(name) {
                let path = account.archiveRelative + "/" + name
                for entity in try store.entities(id, matching: "AND relative=?", [.text(path)]) {
                    touched.insert(entity.id)
                }
            }
            for key in touched {
                if let entity = try entity(key) {
                    let current = try locate(entity, index: nil)
                    if current.status == .ready {
                        try db.execute(
                            "DELETE FROM archive_absent WHERE account_id=? AND entity_id=?", [.text(id), .text(key)])
                    }
                }
            }
        }
        for (name, info) in candidates.sorted(by: { $0.key < $1.key }) {
            // Another name for this identity may have matched after this candidate was collected.
            if !exclusions.isEmpty, try store.wasPresent(id, info.identity) { continue }
            do {
                _ = try archive(name, info: info, folder: folder, index: index, restoring: nil)
            } catch let error as SyncError {
                if case .persistence = error { throw error }
                try recordFailure(name, error, now)
            }
        }
        report.issues = try store.issues(id)
        if let historyIssue { report.issues.append(historyIssue) }
        report.hasPendingIntake = !observations.isEmpty
        previousAccept = accept
        if historyIssue != nil {
            nextFull = min(nextFull > now ? nextFull : .distantFuture, now.addingTimeInterval(300))
        } else if daily {
            nextFull = now.addingTimeInterval(watching ? 86400 : 3600)
        }
        completed = true
    }

    private struct Tracked {
        let entity: String
        let identity: Identity
    }

    // Use the entity identity: a v5 merge may have replaced the originally received inode.
    private func active(month: String? = nil, file: String? = nil) throws -> [String: Tracked] {
        let filter = month == nil ? "s.relative=?" : "s.relative>=? AND s.relative<?"
        var args = [SQLValue.text(id)]
        if let month { args += [.text(month + "/"), .text(month + "0")] } else if let file { args.append(.text(file)) }
        var result = [String: Tracked]()
        try db.rows(
            """
            SELECT s.relative,s.entity_id,json_extract(CAST(e.payload AS TEXT),'$.identity')
            FROM sources s JOIN entities e ON e.account_id=s.account_id AND e.id=s.entity_id
            WHERE s.account_id=? AND s.active=1 AND \(filter)
            """, args
        ) { row in
            let name = db.string(row, 0)
            guard ReceiptIntake.isMonthlyFile(name) else { return }
            let key = try JSONDecoder().decode(Identity.self, from: db.blob(row, 2))
            result[name] = Tracked(entity: db.string(row, 1), identity: key)
        }
        return result
    }

    private func recordFailure(_ name: String, _ error: SyncError, _ now: Date) throws {
        try store.recordIssue(id, relative: name, message: error.description)
        retry.insert(name)
        nextRetry = min(nextRetry, now.addingTimeInterval(30))
    }

    private func inspect(
        _ name: String, tracked: Tracked?, accept: Bool, exclusions: ArchiveExclusions, now: Date,
        candidates: inout [String: FileInfo], touched: inout Set<String>, issues: inout Set<String>
    ) throws {
        guard ReceiptIntake.isMonthlyFile(name) else { return }
        let old = observations.removeValue(forKey: name)
        sourceChecks += 1
        let path = account.source + "/" + name
        let info = try readFileInfo(path)
        if let tracked, info?.identity == tracked.identity && info?.regular == true {
            if issues.remove(name) != nil { try store.recordIssue(id, relative: name, message: nil) }
            return
        }
        if let tracked {
            try db.execute(
                "DELETE FROM sources WHERE account_id=? AND relative=? AND active=1 AND entity_id=?",
                [.text(id), .text(name), .text(tracked.entity)])
            touched.insert(tracked.entity)
        }
        guard accept else { return }
        if issues.remove(name) != nil { try store.recordIssue(id, relative: name, message: nil) }
        let filename = String(name.split(separator: "/")[1])
        guard let info, info.regular, !filename.hasPrefix("."), try !store.wasPresent(id, info.identity) else { return }
        do {
            guard try intake.acceptsOrigin(OpenedContent.quarantineNoFollow(URL(fileURLWithPath: path))) else { return }
            if let match = exclusions.firstMatch(in: filename) {
                let source = try hardPath(account.sourceURL, name)
                guard info.identity.device == account.sourceIdentity.device,
                      try readFileInfo(source.path) == info else {
                    throw SyncError.message("微信文件在核对排除规则期间已变化")
                }
                try store.recordArchiveExclusionSkip(account: id, relative: name, identity: info.identity, match: match)
                return
            }
        } catch let error as SyncError {
            if case .persistence = error { throw error }
            try recordFailure(name, error, now)
            return
        }
        guard let old, old.info == info else {
            observations[name] = Observation(info: info, firstSeen: now)
            return
        }
        if now.timeIntervalSince(old.firstSeen) >= settle { candidates[name] = info } else { observations[name] = old }
    }

    private func entity(_ key: String) throws -> ContentEntity? {
        try store.entities(id, matching: "AND id=?", [.text(key)]).first
    }

    private func locate(_ original: ContentEntity, index: ManagedRootIndex?) throws -> ContentEntity {
        let item = try observedArchive(original, in: root, index: index)
        if item != original { try store.put(item) }
        return item
    }

    private func maintain(index: ManagedRootIndex, now: Date) throws {
        // Pre-v6 receipts can have non-monthly paths. They never become intake candidates.
        let legacy = try store.sources(
            id,
            matching:
                "AND active=1 AND (relative NOT GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]/*' OR instr(substr(relative,9),'/')>0 OR substr(relative,6,2) NOT BETWEEN '01' AND '12')"
        )
        for row in legacy {
            guard let target = try entity(row.entityID) else { throw SyncError.persistence("缺少归档记录") }
            if try readFileInfo(hardPath(account.sourceURL, row.relative).path)?.identity != target.identity {
                try db.execute("DELETE FROM sources WHERE account_id=? AND id=?", [.text(id), .text(row.id)])
            }
        }
        var last = ""
        let sources = ManagedRootIndex(root: account.sourceURL, enumerate: archiveInventory)
        var missing = [String: Int64]()
        try db.rows("SELECT entity_id,since FROM archive_absent WHERE account_id=?", [.text(id)]) {
            missing[db.string($0, 0)] = sqlite3_column_int64($0, 1)
        }
        let timestamp = Int64(now.timeIntervalSince1970.rounded(.down))
        while true {
            let page = try store.entities(id, matching: "AND id>? ORDER BY id LIMIT 512", [.text(last)])
            guard let tail = page.last else { break }
            last = tail.id
            for item in page {
                let direct =
                    item.relative.hasPrefix(account.archiveRelative + "/")
                    && item.relative.split(separator: "/").count == account.archiveRelative.split(separator: "/").count
                        + 1
                if direct, item.status == .ready, missing[item.id] == nil,
                    try readFileInfo(root.path + "/" + item.relative)?.identity == item.identity
                {
                    continue
                }
                let current = try locate(item, index: index)
                let pair = [SQLValue.text(id), .text(item.id)]
                if try current.status == .ready
                    || (try db.scalar(
                        "SELECT EXISTS(SELECT 1 FROM sources WHERE account_id=? AND entity_id=? AND active=1)", pair))
                        != 0
                    || (try sources.find(item.identity)) != nil
                {
                    if missing[item.id] != nil {
                        try db.execute("DELETE FROM archive_absent WHERE account_id=? AND entity_id=?", pair)
                    }
                    continue
                }
                // Neither tree has this identity. Only successful, independently authorized walks count.
                _ = try validate()
                if let since = missing[item.id] {
                    guard since >= 0, since <= timestamp - 7 * 86400 else { continue }
                    try store.atomic {
                        try db.execute("DELETE FROM sources WHERE account_id=? AND entity_id=? AND active=0", pair)
                        try db.execute("DELETE FROM entities WHERE account_id=? AND id=?", pair)
                    }
                } else {
                    try db.execute("INSERT INTO archive_absent VALUES(?,?,?)", pair + [.integer(timestamp)])
                }
            }
        }
    }

    private func archive(
        _ name: String, info: FileInfo, folder: URL, index: ManagedRootIndex,
        restoring: ContentEntity?, historical: HistoricalBatchFile? = nil
    ) throws -> URL {
        let url = try hardPath(account.sourceURL, name)
        guard try readFileInfo(url.path) == info,
            try restoring != nil || intake.acceptsOrigin(OpenedContent.quarantineNoFollow(url))
        else {
            throw SyncError.message("微信入口或来源标记已变化")
        }
        let existing = try restoring ?? store.matchingArchive(id, info.identity)
        if let historical, existing != nil {
            try completeHistoricalFile(historical, as: .skipped, detail: "已有归档记录")
            return folder
        }
        let originalName = URL(fileURLWithPath: name).lastPathComponent
        let suggestTopic = historical == nil && restoring == nil && existing == nil
        let destination = try unusedDestination(folder, name: originalName)
        var item = ContentEntity(
            id: UUID().uuidString, accountID: id, relative: try relativePath(destination, in: root),
            identity: info.identity, info: nil, digest: nil, status: .pending)
        if let existing {
            item = try locate(existing, index: index)
            if item.status != .ready {
                item.relative = try relativePath(destination, in: root)
                item.status = .pending
            }
        }
        let source = ContentSource(
            id: UUID().uuidString, accountID: id, relative: name, entityID: item.id,
            originalName: originalName, receivedIdentity: info.identity, receivedDigest: nil, status: .linked,
            active: true,
            linkRelative: item.relative, hardLinked: true)
        // Write the intended destination first. After interruption a missing target is
        // indistinguishable from a deliberate deletion. Only explicit restore may recreate it.
        try store.atomic {
            if item.status == .pending { try store.put(item) }
            if restoring == nil { try store.put(source) }
            if let historical { try store.markHistoricalFileLinking(historical, entityID: item.id) }
            try db.execute(
                "DELETE FROM archive_absent WHERE account_id=? AND entity_id=?", [.text(id), .text(item.id)])
        }
        if item.status == .ready { return root.appendingPathComponent(item.relative) }
        try checkpoint?(.planSaved)
        var linkCreated = false
        do {
            _ = try validate()
            try ArchiveLink(account: account, root: root, intake: intake).create(
                name, expected: info, target: item.relative, restoring: restoring != nil) { linkCreated = true }
        } catch {
            // If linkat succeeded before a concurrent rename, keep the durable intent.
            // A retry must not create a second archive for the same inode.
            if try readFileInfo(destination.path)?.identity == info.identity {
                item.status = .ready
                try saveCompletedArchive(item, historical: historical, topicName: suggestTopic ? originalName : nil)
                events.rescan()
                if historical != nil { return destination }
                throw error
            }
            if let historical, linkCreated {
                // linkat succeeded. Preserve the association even if the entry was moved or removed before verification.
                try reconcileHistoricalLink(historical, entityID: item.id, index: ManagedRootIndex(root: root, enumerate: archiveInventory))
                return destination
            }
            try store.atomic {
                if restoring == nil {
                    try db.execute("DELETE FROM sources WHERE account_id=? AND id=?", [.text(id), .text(source.id)])
                }
                if let existing {
                    try store.put(existing)
                } else {
                    try db.execute("DELETE FROM entities WHERE account_id=? AND id=?", [.text(id), .text(item.id)])
                }
                if let historical { try store.finishHistoricalFile(historical, as: .failed, detail: String(describing: error)) }
            }
            if historical != nil { return destination }
            throw error
        }
        try checkpoint?(.swapped)
        item.status = .ready
        try saveCompletedArchive(item, historical: historical, topicName: suggestTopic ? originalName : nil)
        return destination
    }

    private func saveCompletedArchive(_ item: ContentEntity, historical: HistoricalBatchFile?, topicName: String? = nil) throws {
        if let historical {
            try store.atomic {
                try store.put(item)
                try store.finishHistoricalFile(historical, as: .archived, detail: item.relative)
            }
        } else {
            try store.put(item)
            if let topicName {
                didCreateArchive?(NewArchiveForTopics(accountID: id, entityID: item.id, originalName: topicName,
                                                     archiveRelative: item.relative))
            }
        }
    }

    private func completeHistoricalFile(_ file: HistoricalBatchFile, as state: HistoricalFileState, detail: String) throws {
        try store.atomic { try store.finishHistoricalFile(file, as: state, detail: detail) }
    }

    private func reconcileHistoricalLink(_ file: HistoricalBatchFile, entityID: String, index: ManagedRootIndex) throws {
        guard let original = try entity(entityID), original.identity == file.identity else {
            try completeHistoricalFile(file, as: .failed, detail: "无法核对中断的归档记录")
            return
        }
        let observed: ContentEntity
        do { observed = try observedArchive(original, in: root, index: index) }
        catch {
            try completeHistoricalFile(file, as: .failed, detail: String(describing: error))
            return
        }
        if observed.status == .ready {
            try saveCompletedArchive(observed, historical: file)
        } else {
            // A missing entry may have been removed by the user after linkat. Only explicit restore may recreate it.
            try store.atomic {
                try store.put(observed)
                try store.finishHistoricalFile(file, as: .failed, detail: "中断后未找到归档入口，请使用「重新归档」")
            }
        }
    }

    func advanceHistoricalFile(_ file: HistoricalBatchFile, index: ManagedRootIndex) throws {
        guard file.accountID == id else { throw SyncError.persistence("历史补归档账号已变化") }
        let folder = try validate()
        if file.state == .linking {
            guard let entityID = file.entityID else { throw SyncError.persistence("历史补归档缺少建链记录") }
            try reconcileHistoricalLink(file, entityID: entityID, index: index)
            return
        }
        guard file.state == .pending, ReceiptIntake.isMonthlyFile(file.relative), validRelativePath(file.relative),
              try store.wasPresent(id, file.identity) else {
            try completeHistoricalFile(file, as: .skipped, detail: "历史文件身份或路径无法核对")
            return
        }
        if try store.matchingArchive(id, file.identity) != nil {
            try completeHistoricalFile(file, as: .skipped, detail: "已有归档记录")
            return
        }

        let exclusions = try store.archiveExclusions()
        let info: FileInfo
        do {
            guard let current = try historicalSourceInfo(file.relative, identity: file.identity) else {
                throw SyncError.message("文件已移走、被替换或来源不符合归档条件")
            }
            info = current
            for name in [file.relative] + file.alternateRelatives {
                guard let match = exclusions.firstMatch(in: URL(fileURLWithPath: name).lastPathComponent) else { continue }
                if name != file.relative, try historicalSourceInfo(name, identity: file.identity) == nil { continue }
                throw SyncError.message(match.detail)
            }
        } catch {
            try completeHistoricalFile(file, as: .skipped, detail: String(describing: error))
            return
        }
        do {
            _ = try archive(file.relative, info: info, folder: folder, index: index, restoring: nil, historical: file)
        } catch let error as SyncError {
            if case .persistence = error { throw error }
            // If an error occurred after saving the intent, leave it for reconciliation on the next turn.
            guard try store.nextHistoricalFile(file.batchID)?.state == .pending else { throw error }
            try completeHistoricalFile(file, as: .failed, detail: error.description)
        }
    }

    private func historicalSourceInfo(_ name: String, identity: Identity) throws -> FileInfo? {
        guard ReceiptIntake.isMonthlyFile(name), validRelativePath(name) else { return nil }
        let url = try hardPath(account.sourceURL, name)
        guard !url.lastPathComponent.hasPrefix("."), let info = try readFileInfo(url.path),
              info.regular, info.identity == identity, info.identity.device == account.sourceIdentity.device,
              try intake.acceptsOrigin(OpenedContent.quarantineNoFollow(url)) else { return nil }
        return info
    }

    func restore(_ key: String) throws -> URL {
        let folder = try validate()
        let index = ManagedRootIndex(root: root, enumerate: archiveInventory)
        return try restore(key, folder: folder, index: index)
    }

    func restoreCandidates() throws -> [ContentEntity] {
        _ = try validate()
        let index = ManagedRootIndex(root: root, enumerate: archiveInventory)
        return try store.restorable(id).compactMap { item in
            let current = try locate(item, index: index)
            return current.status == .ready ? nil : current
        }
    }

    func restore(_ selected: [ContentEntity]) throws -> RestoreResult {
        let folder = try validate()
        let index = ManagedRootIndex(root: root, enumerate: archiveInventory)
        var result = RestoreResult()
        for (offset, item) in selected.enumerated() {
            do {
                guard item.accountID == id else { throw SyncError.message("归档记录不属于当前账号") }
                _ = try restore(item.id, folder: folder, index: index)
                result.available += 1
            } catch {
                let prefix = account.archiveRelative + "/"
                let path = item.relative.hasPrefix(prefix) ? String(item.relative.dropFirst(prefix.count)) : item.relative
                result.issues.append("\(path)：\(error)")
                if error is SQLiteStoreError || isDatabaseBusy(error) {
                    result.notAttempted = selected.count - offset - 1
                    break
                }
            }
        }
        return result
    }

    private func restore(_ key: String, folder: URL, index: ManagedRootIndex) throws -> URL {
        guard let item = try entity(key) else { throw SyncError.message("归档记录已变化") }
        let current = try locate(item, index: index)
        if current.status == .ready { return root.appendingPathComponent(current.relative) }
        for row in try store.sources(id, matching: "AND entity_id=? AND active=1", [.text(key)]) {
            let file = try hardPath(account.sourceURL, row.relative)
            if let info = try readFileInfo(file.path), info.regular, info.identity == current.identity {
                return try archive(row.relative, info: info, folder: folder, index: index, restoring: current)
            }
        }
        throw SyncError.message("没有可验证的微信原文件，未恢复归档")
    }
}
