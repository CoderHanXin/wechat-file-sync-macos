import Foundation
import Darwin

func require(_ ok: Bool, _ message: String) throws {
    if !ok { throw SyncError.message(message) }
}

do {
    let dir = try canonicalDirectory(URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
    let tmp = try canonicalDirectory(FileManager.default.temporaryDirectory)
    try require(dir.deletingLastPathComponent().path == tmp.path && dir.lastPathComponent.hasPrefix("wx-roundtrip."), "测试目录不匹配")
    let db = dir.appendingPathComponent("state.sqlite")
    let source = dir.appendingPathComponent("xwechat_files/test/msg/file")
    let month = source.appendingPathComponent("2026-11")
    let archive = dir.appendingPathComponent("archive")
    let old = month.appendingPathComponent("report.pdf")
    let group = month.appendingPathComponent("extra.pdf")
    let alias = month.appendingPathComponent("extra(1).pdf")
    let later = month.appendingPathComponent("new.txt")
    let fm = FileManager.default
    switch CommandLine.arguments.last {
#if OLD_READER
    case "seed":
        for url in [archive,month] { try fm.createDirectory(at:url,withIntermediateDirectories:true) }
        let store = try ContentRepository(url:db)
        let manager = AccountManager(repository:store.accounts)
        try manager.configureRoot(archive,bookmark:nil)
        let account = try manager.add(source:source,name:"模拟账号",bookmark:nil)
        let worker = ContentWorker(store:store,accountID:account.id,settleSeconds:0)
        try Data("old".utf8).write(to:old)
        try worker.scan(); try worker.scan()
        try Data("group".utf8).write(to:group)
        try systemCall(link(group.path,alias.path),"模拟多入口")
        try worker.scan(); try worker.scan()
        try require(try store.issues(account.id).count == 2 && linkTarget(old.path) != nil,"v4 原始报错")
        print("PASS old writer: real v4 intake, one symlink, two actual errors")
    case "reject":
        do {
            _ = try ContentRepository(url:db,readOnly:true)
            throw SyncError.message("旧版未阻止 v5")
        } catch let error as SQLiteStoreError {
            try require(error.description.contains("版本 5"),"旧版拒绝原因不匹配")
        }
        print("PASS old reader rejects v5")
    case "verify":
        let store = try ContentRepository(url:db)
        let id = try store.accounts.accounts()[0].id
        try require(try store.accounts.scalar("PRAGMA user_version") == 4 && store.sources(id).count == 2 &&
                    store.entities(id).count == 2 && store.issues(id).count == 2,"回退后旧库记录")
        let worker = ContentWorker(store:store,accountID:id,settleSeconds:0)
        try worker.scan(); try worker.scan()
        try require(try store.issues(id).count == 2 && store.operations(id).isEmpty && store.sources(id).allSatisfy { $0.active },"旧版复扫")
        try require(try linkTarget(old.path) != nil && linkTarget(later.path) != nil && Data(contentsOf:old) == Data("old".utf8) &&
                    Data(contentsOf:later) == Data("new".utf8) && Data(contentsOf:alias) == Data("group".utf8) &&
                    fileInfo(group.path) == fileInfo(alias.path) && fileInfo(group.path)?.regular == true, "旧版文件")
        print("PASS v4 reader and two v4 scans after rollback, old plus later receipts, original errors restored")
#else
    case "interrupt-upgrade":
        let store = try ContentRepository(url:db)
        let id = try store.accounts.accounts()[0].id
        try store.enableHardLinks()
        let worker = ContentWorker(store:store,accountID:id,settleSeconds:0,checkpoint: { if $0 == .swapped { _exit(71) } })
        try worker.scan()
        throw SyncError.message("未到达升级中断点")
    case "resume":
        let session = try ApplicationSession(database: db,rootAuthorization: {DirectoryLease(url:$0.url)},
            sourceAuthorization: {DirectoryLease(url:$0.sourceURL)},settleSeconds:0)
        try session.prepareHardLinks { _,_ in false }
        try Data("new".utf8).write(to:later)
        try session.scan(); try session.scan()
        let store = session.store
        let id = try store.accounts.accounts()[0].id
        try require(try store.hardLinks && store.sources(id).count == 4 && store.issues(id).isEmpty &&
            store.operations(id).isEmpty && session.snapshot().syncStatus == .idle, "恢复升级")
        print("PASS v5 desktop session resumed and admitted new file")
    case "interrupt-rollback":
        let store = try ContentRepository(url:db)
        try HardLinkRollback(store:store) { if $0 == .swapped { _exit(72) } }.run()
        throw SyncError.message("未到达回退中断点")
    case "preview","cancel","rollback":
        let cmd = CommandLine.arguments.last
        try runHardLinkRollback(database:db,preview:cmd == "preview",authorizeRoot: {DirectoryLease(url:$0.url)},
            authorizeSource:{DirectoryLease(url:$0.sourceURL)}, confirm:{cmd == "rollback"})
        let reader = try ContentRepository(url:db,readOnly:true)
        try require(try reader.hardLinks == (cmd != "rollback"),"回退版本")
        print("PASS command",cmd ?? "")
#endif
    default: throw SyncError.message("参数错误")
    }
} catch { fputs("\(error)\n",stderr); exit(1) }
