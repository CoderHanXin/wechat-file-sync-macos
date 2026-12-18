import Darwin
import Foundation

/// Always create a private, disposable account. Never request existing grants or app state.
func selfTest() throws {
    let fm = FileManager.default
    let dir = try canonicalDirectory(fm.temporaryDirectory).appendingPathComponent("archive-test-" + UUID().uuidString)
    try fm.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: dir) }
    let root = dir.appendingPathComponent("root")
    let inbox = dir.appendingPathComponent("xwechat_files/sample/msg/file")
    let month = inbox.appendingPathComponent("2026-01")
    for u in [root, month] { try fm.createDirectory(at: u, withIntermediateDirectories: true) }
    let store = try ContentRepository(url: dir.appendingPathComponent("test.sqlite"))
    try store.enableHardLinks()
    let manager = AccountManager(repository: store.accounts)
    try manager.configureRoot(root, bookmark: nil)
    let account = try manager.add(source: inbox, name: "隔离验证", bookmark: nil)
    try store.enableArchive()
    let archive = root.appendingPathComponent(account.archiveRelative)
    let file = month.appendingPathComponent("sample.txt")
    let alias = month.appendingPathComponent("forward.txt")
    let other = month.appendingPathComponent("other.txt")
    let data = Data("same".utf8)
    try data.write(to: file)
    try data.write(to: other)
    try systemCall(link(file.path, alias.path), "构建模拟转发样本")
    let original = try readFileInfo(file.path)
    let marker = try OpenedContent.quarantineNoFollow(file)
    let agent = marker.flatMap { String(data: $0, encoding: .utf8) }?.components(separatedBy: ";").dropFirst(2).first
    if let agent, !agent.isEmpty {
        guard !ReceiptIntake.weChat.acceptsOrigin(marker) else { throw SyncError.message("未过滤本机来源") }
    }
    // macOS supplies the sandbox writer's agent. Do not edit quarantine to simulate WeChat.
    let worker = ArchiveWorker(
        store: store, account: account, root: root, intake: ReceiptIntake(agent: agent ?? "WeChat"), settle: 0)
    func scan() throws { try worker.scan(accept: true, index: ManagedRootIndex(root: root)) }
    try scan()
    try scan()
    let entities = try store.entities(account.id)
    guard entities.count == 2, let first = entities.first(where: { $0.identity == original?.identity }),
        try store.sources(account.id).count == 3, try readFileInfo(file.path) == original,
        try allFiles(archive).count == 2
    else { throw SyncError.message("归档隔离验证失败 \(worker.report.issues)") }
    try fm.removeItem(at: root.appendingPathComponent(first.relative))
    worker.events.rescan()
    try scan()
    guard try store.restorable(account.id).count == 1 else { throw SyncError.message("删除后未正确保留记录") }
    let restored = try worker.restore(first.id)
    try fm.removeItem(at: file)
    worker.events.rescan()
    try scan()
    guard try readFileInfo(file.path) == nil, try readFileInfo(restored.path) == original,
        try readFileInfo(alias.path) == original
    else { throw SyncError.message("单边删除验证失败") }
    if Bundle.main.bundleIdentifier == "local.hxl.WeChatSyncReleaseValidation" {
        try timeArchiveEvents(store: store, account: account, root: root, month: month, archive: archive, agent: agent)
    }
    try store.rollbackArchive()
    guard try store.hardLinks, try store.entities(account.id).count >= 2 else { throw SyncError.message("回退验证失败") }
    print("PASS v6 独立内容、转发硬链接、单边删除、手动恢复、v5 回退。事件监听启动 \(worker.watching)")
}

private func timeArchiveEvents(
    store: ContentRepository, account: Account, root: URL, month: URL, archive: URL, agent: String?
) throws {
    let worker = ArchiveWorker(
        store: store, account: account, root: root, intake: ReceiptIntake(agent: agent ?? "WeChat"))
    func tick() throws {
        if worker.due { try worker.scan(accept: true, index: ManagedRootIndex(root: root)) }
    }
    try tick()
    Thread.sleep(forTimeInterval: 1)
    try tick()
    let cpu = clock()
    let start = Date()
    for _ in 0..<4 {
        Thread.sleep(forTimeInterval: 2)
        try tick()
    }
    print("idle CPU (%)", Double(clock() - cpu) / Double(CLOCKS_PER_SEC) / Date().timeIntervalSince(start) * 100)
    let file = month.appendingPathComponent("event.txt")
    let path = archive.appendingPathComponent("event.txt")
    let written = Date()
    try Data("event-test".utf8).write(to: file)
    let info = try readFileInfo(file.path)
    var observed = false
    while Date().timeIntervalSince(written) < 24 {
        Thread.sleep(forTimeInterval: 2)
        try tick()
        if worker.report.hasPendingIntake { observed = true }
        if try readFileInfo(path.path) == info {
            let latency = Date().timeIntervalSince(written)
            guard observed, latency >= 15, latency <= 20.5 else { throw SyncError.message("接收延迟异常 \(latency)") }
            print("PASS FSEvents + 15s stability, seconds", latency)
            return
        }
    }
    throw SyncError.message("未收到预期的文件事件，监听启动 \(worker.watching)，观察到文件 \(observed)")
}
