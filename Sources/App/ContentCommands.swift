import Foundation

func runContentCommand(_ command: Command, store: ContentRepository) throws {
    switch command {
    case .listFileIssues(let selected):
        if let selected { _ = try store.accounts.account(selected) }
        for account in try store.accounts.accounts() where selected == nil || account.id == selected {
            print("账号 \(account.id) \(account.name)")
            for issue in try store.issues(account.id) { print("需要检查 \(issue.relative)：\(issue.message)") }
            for skip in try store.archiveExclusionSkips(account.id) { print("已跳过 \(skip.relative) · \(skip.match.detail)") }
            for entity in try store.entities(account.id) {
                print("实体 \(entity.id) [\(entity.status.rawValue)] \(entity.relative)")
            }
            for source in try store.sources(account.id) where source.status != .linked {
                print("来源 \(source.id) [\(source.status.rawValue)/\(source.endReason?.rawValue ?? "unknown")] \(source.relative)")
            }
            for op in try store.operations(account.id) {
                print("操作 \(op.id) \(op.kind.rawValue)/\(op.phase.rawValue)，临时名 \(op.temporary)，\(op.error ?? "待恢复")")
            }
        }
    case .recoverOperations(let selected):
        if let selected { _ = try store.accounts.account(selected) }
        let root = try rootLease(store.accounts)
        defer { withExtendedLifetime(root) {} }
        try recoverAccounts(store.accounts, accountID: selected)
        let coordinator = ContentCoordinator(store: store, acceptNewFiles: false) { account in
            if let selected, selected != account.id { throw SyncError.message("未选中此账号") }
            let lease = try sourceScope(account)
            return lease
        }
        let result = try coordinator.scan()
        let failures = result.accounts.filter { selected == nil || $0.accountID == selected }.filter { $0.error != nil || !($0.report?.issues.isEmpty ?? true) }
        for account in failures { print("账号 \(account.accountID)：\(account.error ?? String(describing: account.report?.issues))") }
        if !failures.isEmpty { throw SyncError.message("部分操作仍需检查") }
    default: throw SyncError.message("不是内容管理命令")
    }
}

func rollbackV5(database: URL, preview: Bool) throws {
    let lock = try ProcessLock(url: database.deletingLastPathComponent().appendingPathComponent("sync.lock"))
    defer { withExtendedLifetime(lock) {} }
    let reader = try ContentRepository(url: database, readOnly: true)
    try reader.verifyArchiveRollback()
    print("可回退到 v5。保留最新关联，移除缺失计时，不修改文件。旧版重启后将恢复旧版同步规则。")
    if preview { return }
    print("输入 ROLLBACK 确认回退数据库")
    guard readLine() == "ROLLBACK" else { return }
    try ContentRepository(url: database).rollbackArchive()
    print("数据库已回退至 v5，请使用 0.7.1。")
}

#if !ARCHIVE_ONLY
/// Both paths inspect v5 in read-only mode before opening a writer. Never create or
/// upgrade a database while handling a rollback request.
func runHardLinkRollback(database: URL, preview: Bool,
                         authorizeRoot: (ManagedRoot) throws -> DirectoryLease = securityScope,
                         authorizeSource: (Account) throws -> DirectoryLease = sourceScope,
                         confirm: () -> Bool = { readLine() == "ROLLBACK" }) throws {
    let lock = try ProcessLock(url: database.deletingLastPathComponent().appendingPathComponent("sync.lock"))
    defer { withExtendedLifetime(lock) {} }
    let reader = try ContentRepository(url: database, readOnly: true)
    guard try reader.hardLinks, let root = try reader.accounts.root() else { throw SyncError.message("没有可回退的 v5 状态库") }
    let rootAccess = try authorizeRoot(root)
    try root.validateAccess(to: rootAccess.url)
    var grants = [rootAccess]
    defer { withExtendedLifetime(grants) {} }
    for account in try reader.accounts.accounts() where !account.removed {
        if try reader.sources(account.id).contains(where: { $0.active && $0.hardLinked == true }) {
            let grant = try authorizeSource(account)
            guard try canonicalDirectory(grant.url).path == account.source else { throw SyncError.message("来源授权不匹配") }
            grants.append(grant)
        }
    }
    let summary = try HardLinkRollback(store: reader).preview()
    print("回退范围：软链接 \(summary.symlinks) 条，撤销未变动的报错组归档 \(summary.repairs) 组。继续中断回退：\(summary.resuming)")
    if preview { return }
    print("请先退出微信并停止文件操作。回退会将微信硬链接改回软链接，保留新增同步记录，并撤销上述报错组的新增归档及只读设置。输入 ROLLBACK 确认：")
    guard confirm() else { print("未执行回退"); return }
    let writer = try ContentRepository(url: database, rollbackAccess: true)
    let rollback = HardLinkRollback(store: writer)
    guard try rollback.preview() == summary else { throw SyncError.message("回退范围变化，请重新预检") }
    try rollback.run()
    print("回退完成，已核验 v4 文件关联和数据库外键。请使用兼容 v4 的旧版本。")
}

#endif
