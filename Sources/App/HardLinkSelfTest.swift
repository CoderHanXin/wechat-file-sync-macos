import Foundation
import Darwin

/// Synthetic sources only. A separate executable also runs this under the installed entitlements.
func hardLinkSelfTest(history: Int = 4, aliases: Int = 2, groups: [Int] = [2,3,4]) throws -> String {
    let fm = FileManager.default
    let sandbox = try canonicalDirectory(fm.temporaryDirectory).appendingPathComponent("hard-sync-" + UUID().uuidString)
    try fm.createDirectory(at: sandbox, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: sandbox) }
    let source = sandbox.appendingPathComponent("xwechat_files/fixture/msg/file")
    let root = sandbox.appendingPathComponent("archive")
    let db = sandbox.appendingPathComponent("sample.sqlite")
    for dir in [source, root] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
    let baseline = source.appendingPathComponent("before.txt")
    try Data("baseline".utf8).write(to: baseline)
    let originalBaseline = try readFileInfo(baseline.path)
    let old = try ContentRepository(url: db)
    let manager = AccountManager(repository: old.accounts)
    try manager.configureRoot(root, bookmark: nil)
    let account = try manager.add(source: source, name: "模拟账号", bookmark: nil)
    let worker = ContentWorker(store: old, accountID: account.id, settleSeconds: 0)
    let archive = root.appendingPathComponent(account.archiveRelative)
    func validate(_ ok: Bool, _ message: String) throws {
        guard ok else { throw SyncError.message("隔离测试失败 " + message) }
    }
    // Seed v4 using its actual receipt flow, including distinct names for identical content.
    for i in 0..<history {
        try Data("history-\(i % history)".utf8).write(to: source.appendingPathComponent(String(format:"old%04d.pdf",i)))
    }
    try worker.scan(); try worker.scan()
    for i in 0..<aliases {
        let from = archive.appendingPathComponent(String(format:"old%04d.pdf",i % history))
        let to = source.appendingPathComponent("forward-\(i).pdf")
        try systemCall(symlink(from.path, to.path), "模拟历史转发入口")
    }
    try worker.scan()
    let rows = try old.sources(account.id)
    let before = try old.entities(account.id)
    try validate(rows.count == history + aliases && before.count == history && worker.report.issues.isEmpty,
                 "v4 夹具 \(worker.report.issues.prefix(2))")
    for row in rows {
        try validate(linkTarget(source.appendingPathComponent(row.relative).path) == root.appendingPathComponent(row.linkRelative).path, "软链接")
    }
    print("PASS v4 entities=\(before.count) symlinks=\(rows.count)")
    let month = source.appendingPathComponent("2026-11")
    try fm.createDirectory(at: month, withIntermediateDirectories: false)
    // The sandbox tags synthetic writes with its own agent and prohibits
    // rewriting quarantine. Exercise the production rejection first, then use
    // that agent as the sender for this isolated migration fixture only.
    let probe = month.appendingPathComponent("local.txt")
    try Data("local".utf8).write(to: probe)
    let marker = try OpenedContent.quarantineNoFollow(probe)
    let agent = marker.flatMap { String(data: $0, encoding: .utf8) }?
        .components(separatedBy: ";").dropFirst(2).first
    let fixtureIntake = ReceiptIntake(agent: agent ?? "WeChat")
    if let agent, !agent.isEmpty {
        try validate(!ReceiptIntake.weChat.acceptsOrigin(marker), "其他应用的来源应被排除")
    }
    try fm.removeItem(at: probe)
    for (i,n) in groups.enumerated() {
        let first = month.appendingPathComponent("group-\(i)-0.txt")
        try Data("group-\(i)".utf8).write(to: first)
        for j in 0..<n {
            let name = "2026-11/group-\(i)-\(j).txt"
            if j != 0 { try systemCall(link(first.path, source.appendingPathComponent(name).path), "创建模拟微信硬链接") }
            try old.recordIssue(account.id, relative: name, message: "文件存在其他硬链接，未自动变更共享权限或合并")
        }
    }
    // One unknown name is deliberately kept outside both roots. It becomes visible
    // only after the first round, just as a later complete inventory could resolve it.
    let unknown = sandbox.appendingPathComponent("outside-alias")
    let held = month.appendingPathComponent("group-0-1.txt")
    let owner = month.appendingPathComponent("group-0-0.txt")
    try fm.moveItem(at: held, to: unknown)
    let original = try OpenedContent(owner).info
    try old.recordIssue(account.id, relative: "2026-11/" + held.lastPathComponent, message: nil)
    func session() throws -> ApplicationSession {
        try ApplicationSession(database: db, rootAuthorization: { DirectoryLease(url: $0.url) },
            sourceAuthorization: { DirectoryLease(url: $0.sourceURL) }, intake: fixtureIntake, settleSeconds: 0)
    }
    let expectedIssues = try old.issues(account.id)
    do {
        let app = try session()
        var counts = [Int]()
        do { try app.prepareHardLinks { counts = [$0,$1]; return false } }
        catch SyncError.message { }
        try validate(try !app.store.hardLinks && counts == [rows.count,expectedIssues.count], "升级取消")
        try app.prepareHardLinks { $0 == rows.count && $1 == expectedIssues.count }
        try app.scan()
        try app.scan()
        try validate(try app.snapshot().syncStatus == .needsAttention, "桌面未显示未确认入口")
        print("PASS desktop decline, confirmation, startup scan and issue status")
    }
    let reopened = try ContentRepository(url: db)
    let next = ContentWorker(store: reopened, accountID: account.id, intake: fixtureIntake, settleSeconds: 0)
    try next.scan(); try next.scan()
    let remaining = try reopened.issues(account.id)
    try validate(remaining.count == 1 && remaining.first?.relative == "2026-11/" + owner.lastPathComponent &&
                 next.report.issues.count == 1, "未知入口应按组暂缓")
    try validate(try OpenedContent(unknown).info == original && OpenedContent(owner).info == original &&
                 readFileInfo(archive.appendingPathComponent(owner.lastPathComponent).path) == nil, "未知入口权限或位置改变")
    try validate(try reopened.entities(account.id).count == history + groups.count - 1, "其余组应先完成")
    print("PASS visible=\(groups.reduce(0,+)-1) archivedGroups=\(groups.count-1) blockedGroups=1 unchangedPermissions=true")
    try fm.moveItem(at: unknown, to: held)
    try next.scan(); try next.scan()
    try validate(next.report.issues.isEmpty, "v5 \(next.report.issues.prefix(2))")
    let after = try reopened.sources(account.id)
    try validate(after.count == rows.count + groups.reduce(0,+) && after.allSatisfy { $0.active && $0.hardLinked == true && $0.status == .linked }, "来源数")
    try validate(try reopened.entities(account.id).count == history + groups.count, "归档数")
    try validate(try reopened.operations(account.id).isEmpty && reopened.issues(account.id).isEmpty, "在途操作或遗留报错")
    for row in after {
        let file = try OpenedContent(source.appendingPathComponent(row.relative))
        let target = try OpenedContent(root.appendingPathComponent(row.linkRelative))
        try validate(file.info == target.info && file.info.mode & 0o222 == 0, "身份或权限")
        if let digest = row.receivedDigest { try validate(try file.digest() == digest, "原始内容") }
    }
    for old in before { try validate(try readFileInfo(root.appendingPathComponent(old.relative).path)?.identity == old.identity, "历史文件身份") }
    try validate(try readFileInfo(baseline.path) == originalBaseline, "历史基线")
    print("PASS v5 converted=\(rows.count) groups=\(groups.count) groupPaths=\(groups.reduce(0,+)) archives=\(history + groups.count) sources=\(after.count)")
    let rollback = HardLinkRollback(store: reopened)
    let preview = try rollback.preview()
    try validate(preview.symlinks == rows.count && preview.repairs == groups.count, "回退预检")
    try rollback.run()
    let downgraded = try ContentRepository(url: db)
    try validate(try !downgraded.hardLinks && downgraded.issues(account.id) == expectedIssues &&
                 downgraded.sources(account.id) == rows, "v4 回退记录")
    for row in rows {
        try validate(linkTarget(source.appendingPathComponent(row.relative).path) == root.appendingPathComponent(row.linkRelative).path, "v4 回退软链接")
    }
    try validate(try OpenedContent(owner).info == original && OpenedContent(owner).linkCount == groups[0], "回退权限和链接数")
    do {
        let app = try session()
        try app.prepareHardLinks { $0 == rows.count && $1 == expectedIssues.count }
        try app.scan(); try app.scan()
        try validate(try app.snapshot().syncStatus == .idle && app.store.sources(account.id).count == after.count, "回退后再升级")
    }
    print("PASS v4 rollback symlinks=\(rows.count) groups=\(groups.count) issues=\(expectedIssues.count), re-upgrade clean")
    let duplicate = month.appendingPathComponent("again.doc")
    let oldTarget = archive.appendingPathComponent("old0000.pdf")
    let late = month.appendingPathComponent("later.doc")
    try Data("history-0".utf8).write(to: late)
    let first = month.appendingPathComponent("again-1.txt")
    let target = archive.appendingPathComponent("again-1.txt")
    // Two independent receipts with matching metadata. A system timestamp can roll
    // between creations, so retry the synthetic pair before either enters the engine.
    for attempt in 0..<3 {
        if attempt > 0 { try fm.removeItem(at: first); try fm.removeItem(at: duplicate) }
        try Data("pair-equal".utf8).write(to: first)
        try Data("pair-equal".utf8).write(to: duplicate)
        if try OpenedContent(first).attributes() == OpenedContent(duplicate).attributes() { break }
    }
    let existingAttrs = try OpenedContent(oldTarget).attributes()
    let lateAttrs = try OpenedContent(late).attributes()
    let copyAttrs = try OpenedContent(duplicate).attributes()
    let differences = Set(existingAttrs.keys).union(lateAttrs.keys).filter { existingAttrs[$0] != lateAttrs[$0] }
    print("Metadata differences on late receipt: \(differences.sorted()), equal pair=\(try copyAttrs == OpenedContent(first).attributes())")
    try next.scan(); try next.scan()
    let id = try OpenedContent(target).info.identity
    try validate(try OpenedContent(duplicate).info.identity == id, "新文件去重 \(next.report.issues.prefix(2))")
    if lateAttrs != existingAttrs {
        try validate(try OpenedContent(late).info.identity != OpenedContent(oldTarget).info.identity && OpenedContent(late).attributes() == lateAttrs, "保留不同属性")
        try validate(try OpenedContent(late).linkCount == 2, "独立归档")
    }
    let moved = root.appendingPathComponent("renamed.pdf")
    try fm.moveItem(at: target, to: moved)
    try next.scan()
    try fm.removeItem(at: moved)
    let last = try ContentRepository(url: db)
    let restart = ContentWorker(store: last, accountID: account.id, intake: fixtureIntake, settleSeconds: 0)
    try restart.scan(); try restart.scan()
    try validate(try OpenedContent(duplicate).info.identity == id && readFileInfo(target.path) == nil && readFileInfo(moved.path) == nil, "删除后自动重建")
    let group = archive.appendingPathComponent("group-0-0.txt")
    for j in 0..<groups[0] { try fm.removeItem(at: month.appendingPathComponent("group-0-\(j).txt")) }
    try restart.scan()
    try validate(try OpenedContent(group).linkCount == 1 && Data(contentsOf: group) == Data("group-0".utf8), "微信清理后归档丢失")
    try validate(try last.operations(account.id).isEmpty && last.issues(account.id).isEmpty && restart.report.issues.isEmpty, "末次复核")
    let extracted = month.appendingPathComponent("expanded/attachment.docx")
    try fm.createDirectory(at: extracted.deletingLastPathComponent(), withIntermediateDirectories: false)
    try Data("extracted".utf8).write(to: extracted)
    try restart.scan(); try restart.scan()
    try validate(try OpenedContent(extracted).linkCount == 1 && !restart.report.hasPendingIntake, "跳过解压文件")
    if let agent, !agent.isEmpty {
        let normal = ContentWorker(store: last, accountID: account.id, settleSeconds: 0)
        try Data("local".utf8).write(to: probe)
        try normal.scan(); try normal.scan()
        try validate(try OpenedContent(probe).linkCount == 1 && !normal.report.hasPendingIntake &&
                     normal.report.issues.isEmpty && !last.sources(account.id).contains { $0.relative.hasSuffix("/local.txt") },
                     "正式规则应跳过非微信来源")
        print("PASS production filter rejected local sandbox agent")
    }
    print("PASS nested extraction ignored, dedup, move, independent deletion, reopen, baseline, clean journal")
    return "已转换 \(rows.count) 条模拟软链接，处理 \(groups.count) 组硬链接，核对 \(after.count) 条来源。删除、改名、去重及重启复核通过。"
}
