import Foundation
import Darwin

/// Never restore a database over live paths. Both snapshots are evidence for this
/// specific migration, while rollback preserves later receipts and current settings.
struct MigrationBackup: Codable, Equatable {
    let name: String
    let digest: String

    init(verified url: URL, version: Int32) throws {
        let file = try OpenedContent(url)
        let db = try SQLiteConnection(url: url, readOnly: true)
        guard file.linkCount == 1, try db.scalar("PRAGMA user_version") == version else {
            throw SyncError.message("迁移备份版本或身份异常")
        }
        try db.rows("PRAGMA integrity_check") {
            if db.string($0, 0) != "ok" { throw SyncError.message("备份完整性检查失败") }
        }
        try db.rows("PRAGMA foreign_key_check") { _ in throw SyncError.message("备份外键检查失败") }
        name = url.lastPathComponent
        digest = try file.digest()
    }

    func validate(in directory: URL, version: Int32) throws {
        guard validRelativePath(name), !name.contains("/"), name.hasPrefix("state.v\(version)-backup-"),
              name.hasSuffix(".sqlite"), try MigrationBackup(verified: directory.appendingPathComponent(name), version: version) == self else {
            throw SyncError.message("迁移备份不匹配，已停止回退")
        }
    }
}

enum RollbackCheckpoint { case journal, created, prepared, swapped, unlinked, permissions, archiveRemoved, beforeCommit }

struct HardLinkRollback {
    let store: ContentRepository
    var checkpoint: ((RollbackCheckpoint) throws -> Void)? = nil
    private var db: AccountRepository { store.accounts }
    private var directory: URL { db.url.deletingLastPathComponent() }

    private struct Group: Codable {
        let account: Account
        let entity: ContentEntity
        let rows: [ContentSource]
        let digest: String
        let mode: UInt16
        let repair: RepairedGroup?
        let token: UUID
        var progress = Progress()
    }
    private struct Progress: Codable {
        var preparing: Int?
        var staged: [Int: Identity] = [:]
        var removing = false
    }
    private struct Plan: Codable {
        let root: ManagedRoot
        var groups: [Group]
        var snapshot: MigrationBackup?
    }
    struct Summary: Equatable {
        let symlinks: Int
        let repairs: Int
        let resuming: Bool
    }

    private func load() throws -> Plan {
        guard try store.hardLinks, try db.scalar("SELECT count(*) FROM content_operations") == 0,
              try db.scalar("SELECT count(*) FROM transfers") == 0, try db.pendingSetups().isEmpty else {
            throw SyncError.message("仅可回退无在途操作的 v5，请先完成同步和账号配置")
        }
        var journal: Plan?
        let decoder = JSONDecoder()
        try db.rows("SELECT backup,plan FROM hard_upgrade") {
            try decoder.decode(MigrationBackup.self, from: db.blob($0, 0)).validate(in: directory, version: 4)
            if try db.scalar("SELECT count(*) FROM hard_upgrade WHERE plan IS NOT NULL") != 0 {
                journal = try decoder.decode(Plan.self, from: db.blob($0, 1))
            }
        }
        let root = try AccountManager(repository: db).validatedRoot()
        try root.validateAccess(to: root.url)
        if var journal {
            guard journal.root == root, let snapshot = journal.snapshot else { throw SyncError.message("回退计划与保存位置不匹配") }
            try snapshot.validate(in: directory, version: 5)
            var changes: [String: Progress] = [:]
            try db.rows("SELECT token,payload FROM hard_progress") {
                changes[db.string($0, 0)] = try decoder.decode(Progress.self, from: db.blob($0, 1))
            }
            for i in journal.groups.indices {
                if let progress = changes.removeValue(forKey: journal.groups[i].token.uuidString) {
                    journal.groups[i].progress = progress
                }
            }
            guard changes.isEmpty else { throw SyncError.message("回退进度与清单不一致") }
            return journal
        }
        var groups: [Group] = []
        for account in try db.accounts() {
            let sources = try store.sources(account.id)
            let byEntity = Dictionary(grouping: sources, by: \.entityID)
            for entity in try store.entities(account.id) {
                let rows = byEntity[entity.id] ?? []
                let active = rows.filter { $0.active && $0.hardLinked == true }
                if active.isEmpty { continue }
                guard !account.removed, active.allSatisfy({ $0.status == .linked }), entity.status != .pending else {
                    throw SyncError.message("请先恢复账号管理或解决冲突：\(entity.relative)")
                }
                let target = try hardPath(root.url, entity.relative)
                guard try readFileInfo(target.path)?.identity == entity.identity else {
                    throw SyncError.message("请先定位或恢复归档文件：\(entity.relative)")
                }
                let file = try OpenedContent(target, identity: entity.identity, scope: root.url)
                let digest = try file.digest()
                let mode = file.info.mode & 0o7777
                var repair: RepairedGroup?
                if let original = entity.repairedGroup, original.archive == entity.relative,
                   original.paths == active.map(\.relative).sorted(), active.count == rows.count,
                   active.allSatisfy({ $0.receivedIdentity == entity.identity && $0.receivedDigest == original.digest }),
                   original.digest == digest, entity.info == file.info,
                   mode == original.mode || (entity.protectionBefore == original.mode && entity.protectionAfter == mode) {
                    // Only unchanged groups can lose the extra archive name. Other groups
                    // retain their archive and use ordinary v4 links like later receipts.
                    repair = original
                }
                groups.append(Group(account: account, entity: entity, rows: active, digest: digest,
                                    mode: mode, repair: repair, token: UUID()))
            }
        }
        return Plan(root: root, groups: groups)
    }

    private func locations(_ group: Group, _ index: Int) throws -> (URL, URL) {
        let name = try hardPath(group.account.sourceURL, group.rows[index].relative)
        return (name, name.deletingLastPathComponent().appendingPathComponent(temporaryPrefix + group.token.uuidString + "-\(index)"))
    }

    /// Inspect every surviving path, including the old regular entry in a partially
    /// swapped pair. An extra link outside the verified set blocks the entire rollback.
    private func check(_ group: Group, root: ManagedRoot, final: Bool = false) throws {
        let entity = group.entity, account = group.account
        let failure = SyncError.message("回退时文件、路径或链接数量不一致，已保留现场：\(entity.relative)")
        guard !account.removed, !group.rows.isEmpty, try db.account(account.id) == account,
              try readFileInfo(account.source)?.identity == account.sourceIdentity,
              try readFileInfo(root.path)?.identity == root.identity else { throw failure }
        let target = try hardPath(root.url, entity.relative)
        let found = try readFileInfo(target.path)
        let removed = group.progress.removing && group.repair != nil && found == nil
        guard removed || found?.identity == entity.identity else { throw failure }
        var links = removed ? 0 : 1
        for i in group.rows.indices {
            let (path, tmp) = try locations(group, i)
            guard let src = try readFileInfo(path.path) else { throw failure }
            let tmpInfo = try readFileInfo(tmp.path)
            if src.regular && src.identity == entity.identity {
                links += 1
                if let tmpInfo {
                    guard group.repair == nil, tmpInfo.symbolicLink, linkTarget(tmp.path) == target.path,
                          (group.progress.staged[i] == tmpInfo.identity || (group.progress.preparing == i && group.progress.staged[i] == nil)) else { throw failure }
                } else if group.progress.staged[i] != nil { throw failure }
                if final && group.repair == nil { throw failure }
            } else {
                guard group.repair == nil, src.symbolicLink, group.progress.staged[i] == src.identity,
                      linkTarget(path.path) == target.path else { throw failure }
                if let tmpInfo {
                    guard !final, tmpInfo.regular, tmpInfo.identity == entity.identity else { throw failure }
                    links += 1
                }
            }
        }
        let url = try removed ? locations(group, 0).0 : target
        let file = try OpenedContent(url, identity: entity.identity, scope: removed ? account.sourceURL : root.url)
        let mode = file.info.mode & 0o7777
        guard file.linkCount == links, try file.digest() == group.digest,
              mode == group.mode || (group.progress.removing && mode == group.repair?.mode) else { throw failure }
        if let repair = group.repair {
            if final && (!removed || mode != repair.mode) { throw failure }
            if mode != repair.mode {
                guard repair.mode & ~0o222 == mode && group.entity.protectionBefore == repair.mode &&
                      group.entity.protectionAfter == mode else { throw failure }
                try file.validatePermissionSupport(knownLinks: links)
            }
        }
    }

    private func validate(_ plan: Plan, final: Bool = false) throws {
        let all = plan.groups.flatMap(\.rows)
        var expected: [String:ContentSource] = [:]
        var entities: [String:[String:ContentEntity]] = [:]
        for account in try db.accounts() {
            for row in try store.sources(account.id) where row.active && row.hardLinked == true {
                guard expected.updateValue(row, forKey: row.id) == nil else { throw SyncError.message("回退来源编号重复") }
            }
            entities[account.id] = Dictionary(uniqueKeysWithValues: try store.entities(account.id).map { ($0.id,$0) })
        }
        guard all.count == expected.count, Set(all.map(\.id)).count == all.count,
              all.allSatisfy({ expected[$0.id] == $0 }) else { throw SyncError.message("回退来源清单不一致") }
        for group in plan.groups {
            guard entities[group.account.id]?[group.entity.id] == group.entity,
                  group.repair == nil || (group.entity.repairedGroup == group.repair && group.repair?.archive == group.entity.relative
                    && group.repair?.paths == group.rows.map(\.relative).sorted() && group.repair?.digest == group.digest),
                  group.rows.allSatisfy({ $0.accountID == group.account.id && $0.entityID == group.entity.id }) else {
                throw SyncError.message("回退实体记录不一致")
            }
            try check(group, root: plan.root, final: final)
        }
    }

    func preview() throws -> Summary {
        let plan = try load()
        try validate(plan)
        return Summary(symlinks: plan.groups.filter { $0.repair == nil }.reduce(0) { $0 + $1.rows.count },
                       repairs: plan.groups.filter { $0.repair != nil }.count, resuming: plan.snapshot != nil)
    }

    private func saveProgress(_ group: Group) throws {
        let data = try JSONEncoder().encode(group.progress)
        try store.atomic {
            try db.execute("INSERT OR REPLACE INTO hard_progress VALUES(?,?)", [.text(group.token.uuidString), .blob(data)])
        }
    }

    private func save(_ plan: Plan) throws {
        let data = try JSONEncoder().encode(plan)
        try store.atomic {
            try db.execute("CREATE TABLE hard_progress(token TEXT PRIMARY KEY, payload BLOB NOT NULL)")
            try db.execute("UPDATE hard_upgrade SET plan=?", [.blob(data)])
        }
    }

    func run() throws {
        guard !db.readOnly else { throw SyncError.message("只读连接禁止回退") }
        var plan = try load()
        try validate(plan)
        if plan.snapshot == nil {
            let url = directory.appendingPathComponent("state.v5-backup-\(UUID().uuidString).sqlite")
            try db.backup(to: url)
            plan.snapshot = try MigrationBackup(verified: url, version: 5)
            try save(plan)
            try checkpoint?(.journal)
        }
        for g in plan.groups.indices {
            var group = plan.groups[g]
            let target = try hardPath(plan.root.url, group.entity.relative)
            if let repair = group.repair {
                if !group.progress.removing {
                    group.progress.removing = true
                    plan.groups[g] = group
                    try saveProgress(group)
                }
                try check(group, root: plan.root)
                if try readFileInfo(target.path) != nil {
                    let file = try OpenedContent(target, identity: group.entity.identity, scope: plan.root.url)
                    if file.info.mode & 0o7777 != repair.mode {
                        try file.validatePermissionSupport(knownLinks: group.rows.count + 1)
                        try file.validate()
                        try systemCall(fchmod(file.fd, repair.mode), "恢复修复前权限")
                        try checkpoint?(.permissions)
                    }
                    try check(group, root: plan.root)
                    guard try readFileInfo(target.path)?.identity == group.entity.identity else {
                        throw SyncError.message("归档入口已被替换，暂停回退")
                    }
                    try systemCall(unlink(target.path), "撤销报错组的新增归档入口")
                    try checkpoint?(.archiveRemoved)
                }
            } else {
                for i in group.rows.indices {
                    let (path, tmp) = try locations(group, i)
                    try check(group, root: plan.root)
                    if group.progress.staged[i] == nil {
                        if group.progress.preparing != i {
                            guard try readFileInfo(tmp.path) == nil else { throw SyncError.message("回退临时名被占用") }
                            group.progress.preparing = i
                            plan.groups[g] = group
                            try saveProgress(group)
                        }
                        if try readFileInfo(tmp.path) == nil {
                            try systemCall(symlink(target.path, tmp.path), "准备回退软链接")
                            try checkpoint?(.created)
                        }
                        guard let link = try readFileInfo(tmp.path), link.symbolicLink, linkTarget(tmp.path) == target.path else {
                            throw SyncError.message("回退准备链接发生变化")
                        }
                        group.progress.preparing = nil
                        group.progress.staged[i] = link.identity
                        plan.groups[g] = group
                        try saveProgress(group)
                        try checkpoint?(.prepared)
                    }
                    try check(group, root: plan.root)
                    if try readFileInfo(path.path)?.identity == group.entity.identity {
                        guard let identity = group.progress.staged[i], try readFileInfo(tmp.path)?.identity == identity,
                              linkTarget(tmp.path) == target.path else { throw SyncError.message("回退临时链接发生变化") }
                        try systemCall(renamex_np(path.path, tmp.path, UInt32(RENAME_SWAP)), "回退为软链接")
                        try checkpoint?(.swapped)
                    }
                    try check(group, root: plan.root)
                    if try readFileInfo(tmp.path)?.identity == group.entity.identity {
                        guard try readFileInfo(target.path)?.identity == group.entity.identity,
                              let identity = group.progress.staged[i], try readFileInfo(path.path)?.identity == identity,
                              linkTarget(path.path) == target.path else { throw SyncError.message("回退后的文件入口已变化") }
                        try systemCall(unlink(tmp.path), "清理已核对的回退临时入口")
                        try checkpoint?(.unlinked)
                    }
                }
            }
        }
        try validate(plan, final: true)
        try plan.snapshot?.validate(in: directory, version: 5)
        try store.atomic {
            for group in plan.groups {
                if group.repair != nil {
                    for row in group.rows {
                        try db.execute("DELETE FROM sources WHERE account_id=? AND id=?", [.text(row.accountID), .text(row.id)])
                        try db.execute("INSERT OR IGNORE INTO content_issues SELECT * FROM hard_prior WHERE account_id=? AND relative=?",
                                       [.text(row.accountID), .text(row.relative)])
                    }
                    try db.execute("DELETE FROM entities WHERE account_id=? AND id=?", [.text(group.account.id), .text(group.entity.id)])
                } else {
                    for var row in group.rows {
                        row.hardLinked = nil
                        row.linkRelative = group.entity.relative
                        try store.put(row)
                    }
                }
            }
            for account in try db.accounts() {
                for var row in try store.sources(account.id) where row.hardLinked != nil {
                    row.hardLinked = nil
                    try store.put(row)
                }
                for var entity in try store.entities(account.id) where entity.repairedGroup != nil {
                    entity.repairedGroup = nil
                    try store.put(entity)
                }
            }
            try db.rows("PRAGMA foreign_key_check") { _ in throw SyncError.persistence("回退外键校验失败") }
            try db.execute("DROP TABLE hard_progress")
            try db.execute("DROP TABLE hard_prior")
            try db.execute("DROP TABLE hard_upgrade")
            try db.execute("PRAGMA user_version=4")
            try checkpoint?(.beforeCommit)
        }
    }
}
