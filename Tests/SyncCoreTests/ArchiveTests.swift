import Darwin
import Foundation
import SQLite3
import Testing

@testable import SyncCore

private final class ArchiveFixture {
    let files: MultiAccountFixture
    let store: ContentRepository
    let a: Account
    let root: URL
    let worker: ArchiveWorker
    let fm = FileManager.default
    init(settle: Double = 0, baseline: Bool = false, checkpoint: ((ContentCheckpoint) throws -> Void)? = nil) throws {
        let f = try MultiAccountFixture()
        files = f
        root = f.root
        if baseline { try f.incoming(0, "2026-11/old") }
        a = try f.add(0)
        store = try ContentRepository(url: f.repository.url)
        try store.enableHardLinks()
        try store.enableArchive()
        worker = ArchiveWorker(
            store: store, account: a, root: f.root, settle: settle, watch: false, clock: { f.now },
            checkpoint: checkpoint)
    }
    func scan(_ accept: Bool = true, full: Bool = false) throws {
        if full { worker.events.rescan() }
        try worker.scan(accept: accept, index: ManagedRootIndex(root: root))
    }
    func sync() throws {
        try scan(full: true)
        try scan()
    }
    func advance(_ seconds: Double) throws {
        files.now.addTimeInterval(seconds)
        try scan(full: true)
    }
    func entities() throws -> [ContentEntity] { try store.entities(a.id) }
    func sources() throws -> [ContentSource] { try store.sources(a.id) }
    func path(_ name: String = "report.txt") -> URL { files.target(a, name) }
    func absent() throws -> Int32 { try store.accounts.scalar("SELECT count(*) FROM archive_absent") }
}

struct ArchiveTests {
    @Test func independentFilesAndNativeAliases() throws {
        let f = try ArchiveFixture()
        let file = try f.files.incoming(0)
        let other = try f.files.incoming(0, "2026-12/report.txt")
        try systemCall(chmod(file.path, 0o440), "fixture")
        let extra = f.files.temporary.appendingPathComponent("unknown")
        try f.fm.linkItem(at: file, to: extra)
        try f.fm.linkItem(at: file, to: f.a.sourceURL.appendingPathComponent("2026-11/转发.txt"))
        let initial = try [file, other, extra].map { try readFileInfo($0.path) }
        try f.sync()
        #expect(try f.entities().count == 2)
        #expect(try f.sources().count == 3)
        #expect(try f.entities().allSatisfy { $0.digest == nil && $0.protectionBefore == nil && $0.info == nil })
        #expect(try f.sources().allSatisfy { $0.receivedDigest == nil && $0.hardLinked == true })
        #expect(try [file, other, extra].map { try readFileInfo($0.path) } == initial)
        #expect(try Set(allFiles(f.root).values.map(\.identity)) == Set(initial.compactMap { $0?.identity }))
        #expect(try f.store.issues(f.a.id).isEmpty)
    }

    @Test func receiptPolicyAndBaseline() throws {
        let f = try ArchiveFixture(baseline: true)
        let old = f.a.sourceURL.appendingPathComponent("2026-11/old")
        try f.fm.linkItem(at: old, to: old.deletingLastPathComponent().appendingPathComponent("历史别名"))
        for name in [
            "2026-11/archive.zip", "2026-11/archive/part.pdf", "2026-11/.hidden", "2026-00/file", "root.txt",
            "2026-11/.DS_Store",
        ] {
            try f.files.incoming(0, name)
        }
        for (name, mark) in [
            ("Keka", "0083;00;Keka;"), ("bad", "invalid"), ("wechat", "0083;00;WeChat;"), ("empty", "0083;00;;"),
        ] {
            let file = try f.files.incoming(0, "2026-11/" + name)
            let marker = Data(mark.utf8)
            try systemCall(
                marker.withUnsafeBytes {
                    setxattr(file.path, "com.apple.quarantine", $0.baseAddress, marker.count, 0, XATTR_NOFOLLOW)
                }, "fixture")
        }
        try f.sync()
        #expect(try Set(f.sources().map(\.originalName)) == ["archive.zip", "wechat", "empty"])
        try f.fm.removeItem(at: old)
        try f.files.incoming(0, "2026-11/old")
        try f.sync()
        #expect(try f.sources().count == 4)
    }

    @Test func deletedArchiveSuppressedAcrossRestartAndRestoredOnlyOnRequest() throws {
        let f = try ArchiveFixture()
        let file = try f.files.incoming(0)
        try f.sync()
        let key = try #require(f.entities().first?.id)
        try f.fm.removeItem(at: f.path())
        let w = ArchiveWorker(store: f.store, account: f.a, root: f.root, settle: 0, watch: false)
        for _ in 0..<3 { try w.scan(accept: true, index: ManagedRootIndex(root: f.root)) }
        #expect(try f.store.restorable(f.a.id).map(\.id) == [key])
        #expect(try readFileInfo(f.path().path) == nil)
        #expect(w.report.issues.isEmpty)
        try Data("occupied".utf8).write(to: f.path())
        let restored = try w.restore(key)
        #expect(restored != f.path())
        #expect(try Data(contentsOf: f.path()) == Data("occupied".utf8))
        #expect(try readFileInfo(file.path) == readFileInfo(restored.path))
        #expect(try w.restore(key) == restored)
    }

    @Test func rearchiveSelectionReportsUnavailableOriginalAndKeepsGoing() throws {
        let f = try ArchiveFixture()
        let gone = try f.files.incoming(0, "2026-11/01-gone.pdf")
        let original = try f.files.incoming(0, "2026-11/02-available.pdf")
        _ = try f.files.incoming(0, "2026-11/03-unselected.pdf")
        try f.sync()
        for name in ["01-gone.pdf", "02-available.pdf", "03-unselected.pdf"] {
            try f.fm.removeItem(at: f.path(name))
        }
        try f.scan(full: true)
        let selected = try f.store.restorable(f.a.id).filter { !$0.relative.hasSuffix("03-unselected.pdf") }
            .sorted { $0.relative < $1.relative }
        try f.fm.removeItem(at: gone)
        let result = try f.worker.restore(selected)
        #expect(result.available == 1)
        #expect(result.notAttempted == 0)
        #expect(result.issues.count == 1)
        #expect(result.issues.first?.contains("01-gone.pdf") == true)
        #expect(try readFileInfo(f.path("02-available.pdf").path) == readFileInfo(original.path))
        #expect(try readFileInfo(f.path("01-gone.pdf").path) == nil)
        #expect(try readFileInfo(f.path("03-unselected.pdf").path) == nil)
    }

    @Test func moveAndDeleteSource() throws {
        let f = try ArchiveFixture()
        let file = try f.files.incoming(0)
        try f.sync()
        let item = try #require(f.entities().first)
        let moved = f.root.appendingPathComponent("elsewhere")
        try f.fm.moveItem(at: f.path(), to: moved)
        #expect(try f.worker.restore(item.id).path == moved.path)
        try f.fm.removeItem(at: file)
        try f.advance(86400 * 9)
        #expect(try f.entities().first?.identity == readFileInfo(moved.path)?.identity)
        #expect(try f.sources().isEmpty)
        #expect(try readFileInfo(file.path) == nil)
        #expect(try f.absent() == 0)
    }

    @Test func newAliasAndPathReuse() throws {
        let f = try ArchiveFixture()
        let file = try f.files.incoming(0)
        try f.sync()
        try f.fm.removeItem(at: f.path())
        try f.advance(86400 * 10)
        #expect(try allFiles(f.root).isEmpty)
        try f.fm.linkItem(at: file, to: file.deletingLastPathComponent().appendingPathComponent("again.txt"))
        try f.sync()
        #expect(try f.entities().count == 1)
        #expect(try f.sources().count == 2)
        #expect(try readFileInfo(f.path("again.txt").path) == readFileInfo(file.path))
        try f.fm.removeItem(at: file)
        let replacement = try f.files.incoming(0)
        try f.sync()
        #expect(try f.entities().count == 2)
        #expect(try f.sources().count == 2)
        #expect(try readFileInfo(f.path().path) == readFileInfo(replacement.path))
    }

    @Test func retentionStartsAtConfirmationAndResets() throws {
        let f = try ArchiveFixture()
        let file = try f.files.incoming(0)
        try f.sync()
        let outside = f.files.temporary.appendingPathComponent("outside")
        try f.fm.moveItem(at: f.path(), to: outside)
        try f.fm.removeItem(at: file)
        try f.advance(30 * 86400)
        #expect(try f.absent() == 1)
        try f.advance(7 * 86400 - 1)
        #expect(try f.entities().count == 1)
        let moved = f.root.appendingPathComponent("back")
        try f.fm.moveItem(at: outside, to: moved)
        try f.advance(1)
        #expect(try f.absent() == 0)
        try f.fm.moveItem(at: moved, to: outside)
        try f.advance(1)
        try f.advance(7 * 86400)
        #expect(try f.entities().isEmpty)
        #expect(try f.absent() == 0)
        #expect(try Data(contentsOf: outside) == Data("original".utf8))
    }

    @Test func inaccessibleTreesNeverAuthorizeCleanup() throws {
        let f = try ArchiveFixture()
        let file = try f.files.incoming(0)
        try f.sync()
        try f.fm.removeItem(at: file)
        try f.fm.removeItem(at: f.path())
        try f.advance(1)
        f.files.now.addTimeInterval(8 * 86400)
        let failure = ManagedRootIndex(root: f.root, enumerate: { _ in throw SyncError.message("incomplete") })
        try f.worker.scan(accept: true, index: failure)
        #expect(!f.worker.report.issues.isEmpty)
        #expect(try f.entities().count == 1)
        let saved = f.files.temporary.appendingPathComponent("saved")
        try f.fm.moveItem(at: f.a.sourceURL, to: saved)
        try f.fm.createDirectory(at: f.a.sourceURL, withIntermediateDirectories: false)
        #expect(throws: SyncError.self) { try f.scan(full: true) }
        #expect(try f.entities().count == 1)
    }

    @Test func pauseStabilityAndIdle() throws {
        let f = try ArchiveFixture(settle: 15)
        let file = try f.files.incoming(0)
        try f.scan(false)
        try f.scan(false)
        #expect(try f.entities().isEmpty)
        try f.scan()
        try Data("changed".utf8).write(to: file)
        try f.advance(15)
        try f.advance(14)
        #expect(try f.entities().isEmpty)
        try f.advance(1)
        #expect(try f.entities().count == 1)
        let db = f.store.accounts.database
        let writes = sqlite3_total_changes64(db)
        for _ in 0..<100 { try f.scan() }
        #expect(f.worker.sourceChecks == 0)
        #expect(sqlite3_total_changes64(db) == writes)
    }

    @Test func monthSymlinkAndArchiveRedirectAreRejected() throws {
        let f = try ArchiveFixture()
        let folder = f.files.temporary.appendingPathComponent("foreign")
        try f.fm.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data("foreign".utf8).write(to: folder.appendingPathComponent("new"))
        let month = f.a.sourceURL.appendingPathComponent("2026-05")
        try f.fm.createSymbolicLink(at: month, withDestinationURL: folder)
        #expect(throws: SyncError.self) { try f.scan() }
        try f.fm.removeItem(at: month)
        let inbox = try f.files.incoming(0)
        let shortcut = inbox.deletingLastPathComponent().appendingPathComponent("shortcut")
        try f.fm.createSymbolicLink(at: shortcut, withDestinationURL: inbox)
        try f.scan()
        let archive = f.path().deletingLastPathComponent()
        try f.fm.moveItem(at: archive, to: f.root.appendingPathComponent("saved"))
        try f.fm.createSymbolicLink(at: archive, withDestinationURL: folder)
        #expect(throws: SyncError.self) { try f.scan() }
        #expect(try allFiles(folder).count == 1)
        #expect(try readFileInfo(shortcut.path)?.symbolicLink == true)
    }

    @Test(arguments: [ContentCheckpoint.planSaved, .swapped])
    func crashLeavesOnlyVerifiableState(_ stage: ContentCheckpoint) throws {
        struct Interrupted: Error {}
        let f = try ArchiveFixture(checkpoint: { if $0 == stage { throw Interrupted() } })
        let file = try f.files.incoming(0)
        let original = try readFileInfo(file.path)
        #expect(throws: Interrupted.self) { try f.sync() }
        #expect(throws: SyncError.self) { try f.store.rollbackArchive() }
        let w = ArchiveWorker(store: f.store, account: f.a, root: f.root, settle: 0, watch: false)
        try w.scan(accept: true, index: ManagedRootIndex(root: f.root))
        let item = try #require(f.entities().first)
        #expect(item.status == (stage == .planSaved ? .missing : .ready))
        _ = try w.restore(item.id)
        #expect(try allFiles(f.root).count == 1)
        #expect(try readFileInfo(file.path) == original)
    }

    @Test func upgradeRollbackIntegrity() throws {
        let f = try ContentFixture(protect: false)
        try f.store.enableHardLinks()
        let file = try f.sync("2026-12/original")
        let original = try readFileInfo(file.path)
        struct Interrupted: Error {}
        #expect(throws: Interrupted.self) {
            try f.store.enableArchive { if $0 == .beforeCommit { throw Interrupted() } }
        }
        #expect(try f.store.hardLinks)
        try f.store.enableArchive()
        let w = ArchiveWorker(store: f.store, account: f.a, root: f.files.root, settle: 0, watch: false)
        try f.files.incoming(0, "2026-12/another")
        for _ in 0..<2 { try w.scan(accept: true, index: ManagedRootIndex(root: f.files.root)) }
        #expect(throws: Interrupted.self) { try f.store.rollbackArchive { throw Interrupted() } }
        #expect(try f.store.archiveOnly)
        try f.store.rollbackArchive()
        #expect(try f.store.hardLinks)
        #expect(try f.store.entities(f.a.id).count == 2)
        #expect(try readFileInfo(file.path) == original)
    }
}

extension ArchiveTests {
    @Test func eventCoalescingAndLoss() throws {
        let f = try ArchiveFixture()
        try f.scan()
        try f.files.incoming(0)
        try f.files.incoming(0, "2023-01/history")
        let events = f.worker.events
        for _ in 0..<100 { events.receive(f.a.source + "/2026-11/report.txt", flags: 0) }
        events.receive(f.a.source + "/2026-11/archive/part.txt", flags: 0)
        try f.scan()
        #expect(f.worker.sourceChecks == 1)
        try f.scan()
        #expect(try f.entities().count == 1)
        events.receive(f.a.source, flags: 1)
        try f.scan()
        try f.scan()
        #expect(try f.entities().count == 2)
        try f.fm.removeItem(at: f.path())
        events.receive(f.path().path, flags: 0)
        let index = ManagedRootIndex(root: f.root)
        try f.worker.scan(accept: true, index: index)
        #expect(index.enumerations == 0)
        #expect(try f.store.restorable(f.a.id).count == 1)
    }

    @Test func conflictingTargetDuringLink() throws {
        var folder: URL?
        var once = true
        let f = try ArchiveFixture(checkpoint: { stage in
            guard stage == .planSaved, once, let folder else { return }
            once = false
            try Data("foreign".utf8).write(to: folder)
        })
        folder = f.path()
        let original = try f.files.incoming(0)
        let before = try readFileInfo(original.path)
        try f.sync()
        #expect(!f.worker.report.issues.isEmpty)
        #expect(try Data(contentsOf: f.path()) == Data("foreign".utf8))
        #expect(try f.entities().isEmpty)
        f.files.now.addTimeInterval(31)
        try f.scan()
        try f.scan()
        #expect(try f.entities().count == 1)
        #expect(try readFileInfo(original.path) == before)
        #expect(try Data(contentsOf: f.path()) == Data("foreign".utf8))
    }

    @Test func sourceSubstitutionDuringLink() throws {
        var original: URL?
        var held: URL?
        let f = try ArchiveFixture(checkpoint: { stage in
            guard stage == .planSaved, let original, let held else { return }
            try FileManager.default.moveItem(at: original, to: held)
            try FileManager.default.createSymbolicLink(at: original, withDestinationURL: held)
        })
        original = try f.files.incoming(0)
        held = f.files.temporary.appendingPathComponent("held")
        try f.sync()
        #expect(try readFileInfo(original!.path)?.symbolicLink == true)
        #expect(try Data(contentsOf: held!) == Data("original".utf8))
        #expect(try allFiles(f.root).isEmpty)
        #expect(!f.worker.report.issues.isEmpty)
    }

    @Test func sameNameAfterBothDeletedIsNew() throws {
        let f = try ArchiveFixture()
        let file = try f.files.incoming(0)
        try f.sync()
        let first = try #require(f.entities().first)
        try f.fm.removeItem(at: file)
        try f.fm.removeItem(at: f.path())
        try f.advance(1)
        try f.files.incoming(0)
        try f.sync()
        try f.advance(7 * 86400)
        #expect(try f.entities().count == 1)
        #expect(try f.entities().first?.id != first.id)
        #expect(try readFileInfo(file.path) == readFileInfo(f.path().path))
    }

    @Test func backlogMultiAccountAndIsolation() throws {
        let f = try ContentFixture()
        try f.store.enableHardLinks()
        try f.store.enableArchive()
        try f.files.manager.setPaused(f.a.id, paused: true)
        try f.files.incoming(0)
        try f.files.incoming(1)
        let coordinator = ContentCoordinator(store: f.store, settleSeconds: 0) { DirectoryLease(url: $0.sourceURL) }
        for _ in 0..<2 { _ = try coordinator.scan() }
        #expect(try f.store.entities(f.a.id).isEmpty)
        #expect(try f.store.entities(f.b.id).count == 1)
        try f.files.manager.setPaused(f.a.id, paused: false)
        try f.store.accounts.remove(f.b.id)
        coordinator.wake()
        for _ in 0..<2 {
            let report = try coordinator.scan()
            #expect(report.accounts.map(\.accountID) == [f.a.id])
        }
        #expect(try f.store.entities(f.a.id).count == 1)
        #expect(try f.store.entities(f.b.id).count == 1)
        #expect(try readFileInfo(f.files.target(f.b).path) != nil)
    }

    @Test func oldSymlinksAndInFlightPlansBlockUpgrade() throws {
        let f = try ContentFixture()
        let file = try f.sync("2026-11/old")
        #expect(throws: SyncError.self) { try f.store.enableArchive() }
        try f.store.enableHardLinks()
        #expect(throws: SyncError.self) { try f.store.enableArchive() }
        #expect(try readFileInfo(file.path)?.symbolicLink == true)
        #expect(try f.store.hardLinks)
        let second = try ContentFixture()
        try second.store.enableHardLinks()
        try second.store.accounts.execute("UPDATE hard_upgrade SET plan=X'00'")
        #expect(throws: SyncError.self) { try second.store.enableArchive() }
        #expect(try second.store.hardLinks)
    }

    @Test func corruptBackupAndOldCommandsFailClosed() throws {
        let f = try ArchiveFixture()
        let db = f.store.accounts.url
        let directory = db.deletingLastPathComponent()
        let backup = try #require(
            f.fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first {
                $0.lastPathComponent.hasPrefix("state.v5-backup-")
            })
        try Data("bad".utf8).write(to: backup)
        #expect(throws: (any Error).self) { try f.store.rollbackArchive() }
        #expect(try f.store.archiveOnly)
        #expect(throws: SyncError.self) { try f.store.setReadOnly(f.a.id, true) }
        #expect(throws: SyncError.self) { try ContentWorker(store: f.store, accountID: f.a.id).scan() }
        #expect(try Command.parse(["--rollback-v5"]) == .rollbackV5)
        #expect(throws: SyncError.self) { try Command.parse(["--rollback-v5", "yes"]) }
    }
}
