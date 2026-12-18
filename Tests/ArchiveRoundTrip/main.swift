import Darwin
import Foundation

let fm = FileManager.default
let dir = URL(fileURLWithPath: fm.currentDirectoryPath)
let db = dir.appendingPathComponent("state.sqlite")
let root = dir.appendingPathComponent("archive")
let source = dir.appendingPathComponent("sample/msg/file")
let month = source.appendingPathComponent("2026-11")
func require(_ value: Bool) throws { if !value { throw SyncError.message("跨版本断言失败") } }
let step = CommandLine.arguments[1]
#if PREVIOUS
    if step == "reject" {
        do {
            _ = try ContentRepository(url: db)
            exit(2)
        } catch let error as SQLiteStoreError {
            try require(error.description.contains("版本 6"))
            print("PASS 0.7.1 rejects v6")
        }
    } else {
        let store = try ContentRepository(url: db)
        if step == "seed" {
            try store.enableHardLinks()
            let manager = AccountManager(repository: store.accounts)
            for u in [root, month] { try fm.createDirectory(at: u, withIntermediateDirectories: true) }
            try manager.configureRoot(root, bookmark: nil)
            let a = try manager.add(source: source, name: "sample", bookmark: nil)
            try store.setReadOnly(a.id, false)
            try Data("before".utf8).write(to: month.appendingPathComponent("before"))
        }
        let a = try store.accounts.accounts()[0]
        let worker = ContentWorker(store: store, accountID: a.id, settleSeconds: 0)
        try worker.scan()
        try worker.scan()
        let entities = try store.entities(a.id)
        try require(worker.report.issues.isEmpty && entities.count == (step == "seed" ? 1 : 2))
        for item in entities {
            try require(try readFileInfo(root.appendingPathComponent(item.relative).path)?.identity == item.identity)
        }
        print("PASS 0.7.1", step, entities.count)
    }
#else
    let store = try ContentRepository(url: db)
    if step == "upgrade" {
        try store.enableArchive()
        try Data("before".utf8).write(to: month.appendingPathComponent("after"))
        let a = try store.accounts.accounts()[0]
        let worker = ArchiveWorker(store: store, account: a, root: root, settle: 0, watch: false)
        for _ in 0..<2 { try worker.scan(accept: true, index: ManagedRootIndex(root: root)) }
        try require(try store.entities(a.id).count == 2)
    } else {
        try store.rollbackArchive()
    }
    print("PASS 0.8.0", step)
#endif
