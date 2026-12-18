import Darwin
import Foundation
import SQLite3

func measure(_ body: () throws -> Void) rethrows -> Double {
    let start = DispatchTime.now()
    try body()
    return Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
}

func benchmark(_ n: Int) throws {
    let fm = FileManager.default
    let dir = try canonicalDirectory(fm.temporaryDirectory).appendingPathComponent(
        "archive-benchmark-" + UUID().uuidString)
    let root = dir.appendingPathComponent("root")
    let inbox = dir.appendingPathComponent("xwechat_files/sample_1234/msg/file")
    defer { try? fm.removeItem(at: dir) }
    for folder in [root, inbox] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
    let session = try ApplicationSession(
        database: dir.appendingPathComponent("state.sqlite"),
        rootAuthorization: { DirectoryLease(url: $0.url) }, sourceAuthorization: { DirectoryLease(url: $0.sourceURL) },
        settleSeconds: 0)
    let store = session.store
    try store.enableHardLinks()
    let manager = AccountManager(repository: store.accounts)
    try manager.configureRoot(root, bookmark: nil)
    let a = try manager.add(source: inbox, name: "sample", bookmark: nil)
    let archive = root.appendingPathComponent(a.archiveRelative)
    let month = "2020-01/"
    for i in 1...12 {
        try fm.createDirectory(
            at: inbox.appendingPathComponent(String(format: "2020-%02d", i)), withIntermediateDirectories: true)
    }
    try store.atomic {
        for i in 0..<n {
            let name = "doc-\(i).txt"
            let path = String(format: "2020-%02d/", 1 + i % 12) + name
            let file = inbox.appendingPathComponent(path)
            try Data("test".utf8).write(to: file)
            try systemCall(link(file.path, archive.appendingPathComponent(name).path), "fixture")
            let info = try readFileInfo(file.path)!
            let entity = ContentEntity(
                id: UUID().uuidString, accountID: a.id, relative: a.archiveRelative + "/" + name,
                identity: info.identity, info: info, digest: nil, status: .ready)
            try store.put(entity)
            try store.put(
                ContentSource(
                    id: UUID().uuidString, accountID: a.id, relative: path, entityID: entity.id,
                    originalName: name, receivedIdentity: info.identity, receivedDigest: nil, status: .linked,
                    active: true, linkRelative: entity.relative, hardLinked: true))
        }
    }
    print("seeded", n)
    fflush(stdout)
    #if PREVIOUS
        let upgrade = 0.0
    #else
        let upgrade = try measure { try store.enableArchive() }
    #endif
    let startup = try measure { try session.scan() }
    let writes = sqlite3_total_changes64(store.accounts.database)
    let idle = try measure { try session.scan() }
    let delta = sqlite3_total_changes64(store.accounts.database) - writes
    let snapshot = try measure { _ = try session.snapshot() }
    print("n=\(n) ms upgrade=\(upgrade) startup=\(startup) idle=\(idle) idleWrites=\(delta) snapshot=\(snapshot)")
    fflush(stdout)
    #if !PREVIOUS
        let queries = try measure { for _ in 0..<100 { _ = try session.snapshot() } }
        print(
            "snapshotMean100", queries / 100, "dbMiB",
            Double(try readFileInfo(store.accounts.url.path)!.size) / 1_048_576)
        let worker = ArchiveWorker(store: store, account: a, root: root, settle: 0, watch: false)
        try worker.scan(accept: true, index: ManagedRootIndex(root: root))
        let quiet = try measure {
            for _ in 0..<100 {
                try worker.scan(accept: true, index: ManagedRootIndex(root: root))
                precondition(worker.sourceChecks == 0)
            }
        }
        print("idleMean100", quiet / 100, "sourceChecks", worker.sourceChecks)
        for size in [1, 100, 1000] {
            let old = try store.accounts.scalar("SELECT count(*) FROM entities")
            for i in 0..<size {
                let path = month + "burst-\(size)-\(i).txt"
                try Data("test".utf8).write(to: inbox.appendingPathComponent(path))
                worker.events.add(path)
            }
            let latency = try measure {
                for _ in 0..<2 { try worker.scan(accept: true, index: ManagedRootIndex(root: root)) }
            }
            let total = try store.accounts.scalar("SELECT count(*) FROM entities")
            precondition(total == old + Int32(size))
            print("burst=\(size) ms=\(latency) lastChecks=\(worker.sourceChecks)")
        }
        let huge = month + "sparse.bin"
        let large = inbox.appendingPathComponent(huge)
        try Data().write(to: large)
        try systemCall(truncate(large.path, 4 * 1024 * 1024 * 1024), "sparse")
        worker.events.add(huge)
        let largeMS = try measure {
            for _ in 0..<2 { try worker.scan(accept: true, index: ManagedRootIndex(root: root)) }
        }
        let match = try readFileInfo(archive.appendingPathComponent("sparse.bin").path)
        let expected = try readFileInfo(large.path)
        precondition(match == expected && match != nil)
        print("sparse4GiB ms", largeMS)
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        print("peakMiB", Double(usage.ru_maxrss) / 1_048_576)
        fflush(stdout)
    #endif
}
for n in CommandLine.arguments.dropFirst().compactMap(Int.init) { try benchmark(n) }
