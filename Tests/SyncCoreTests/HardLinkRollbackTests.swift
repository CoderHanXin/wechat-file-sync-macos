import Foundation
import Darwin
import Testing
@testable import SyncCore

struct HardLinkRollbackTests {
    private func sample() throws -> ContentFixture {
        let f = try ContentFixture()
        _ = try f.sync("legacy")
        _ = try f.sync("alias")
        let a = try f.files.incoming(0, "2026-11/a", text: "same")
        try systemCall(link(a.path, f.a.sourceURL.appendingPathComponent("2026-11/b").path), "模拟多入口")
        try f.worker.scan(); try f.worker.scan()
        #expect(try f.store.issues(f.a.id).count == 2)
        try f.store.enableHardLinks()
        try f.worker.scan(); try f.worker.scan()
        #expect(try f.store.issues(f.a.id).isEmpty)
        #expect(try f.store.entities(f.a.id).count == 2)
        return f
    }

    @Test func rollbackResumesAtEveryBoundary() throws {
        for stage in [RollbackCheckpoint.journal, .created, .prepared, .swapped, .unlinked, .permissions, .archiveRemoved, .beforeCommit] {
            let f = try sample()
            let url = f.store.accounts.url
            let original = try OpenedContent(f.a.sourceURL.appendingPathComponent("2026-11/a")).info.identity
            let new = try f.sync("2026-11/later","late")
            let job = HardLinkRollback(store: f.store) { if $0 == stage { throw SyncError.message("模拟退出") } }
            #expect(try job.preview() == HardLinkRollback.Summary(symlinks: 3, repairs: 1, resuming: false))
            #expect(throws: SyncError.self) { try job.run() }
            #expect(throws: SyncError.self) { _ = try ContentRepository(url: url) }
            #expect(throws: SyncError.self) { try f.worker.scan() }
            let reopened = try ContentRepository(url: url, rollbackAccess: true)
            let resume = HardLinkRollback(store: reopened)
            #expect(try resume.preview().resuming)
            try resume.run()
            let old = try ContentRepository(url: url)
            #expect(try !old.hardLinks)
            #expect(try old.entities(f.a.id).count == 2)
            #expect(try old.issues(f.a.id).count == 2)
            #expect(try old.sources(f.a.id).count == 3)
            #expect(linkTarget(new.path) == f.files.target(f.a, "later").path)
            for name in ["legacy","alias"] {
                #expect(linkTarget(f.a.sourceURL.appendingPathComponent(name).path) == f.files.target(f.a,"legacy").path)
            }
            for name in ["2026-11/a","2026-11/b"] {
                let file = try OpenedContent(f.a.sourceURL.appendingPathComponent(name))
                #expect(file.info.identity == original && file.linkCount == 2 && file.info.mode & 0o200 != 0)
            }
            #expect(fileInfo(f.files.target(f.a,"a").path) == nil)
            #expect(try !FileManager.default.contentsOfDirectory(atPath:f.a.source).contains { $0.hasPrefix(temporaryPrefix) })
            try old.enableHardLinks()
            let worker = ContentWorker(store: old, accountID: f.a.id, settleSeconds: 0)
            try worker.scan(); try worker.scan()
            #expect(try old.issues(f.a.id).isEmpty)
            #expect(try old.sources(f.a.id).count == 5)
        }
    }

    @Test func preflightBlocksForeignEntryAndDamagedSnapshot() throws {
        let f = try sample()
        let first = f.a.sourceURL.appendingPathComponent("legacy")
        let foreign = f.files.temporary.appendingPathComponent("foreign")
        try systemCall(link(f.a.sourceURL.appendingPathComponent("2026-11/b").path,foreign.path),"其他入口")
        let job = HardLinkRollback(store:f.store)
        #expect(throws: (any Error).self) { try job.run() }
        #expect(try OpenedContent(first).linkCount == 3)
        try FileManager.default.removeItem(at:foreign)
        let backup = try #require(FileManager.default.contentsOfDirectory(at:f.files.temporary,includingPropertiesForKeys:nil)
            .first { $0.lastPathComponent.hasPrefix("state.v4-backup-") })
        try Data("bad".utf8).write(to:backup,options:.atomic)
        #expect(throws: (any Error).self) { try job.run() }
        #expect(try OpenedContent(first).linkCount == 3)
        #expect(try f.store.hardLinks)
    }

    @Test func interruptedRollbackNeverReplacesNewOccupant() throws {
        let f = try sample()
        let job = HardLinkRollback(store:f.store) { if $0 == .prepared { throw SyncError.message("中断") } }
        #expect(throws: SyncError.self) { try job.run() }
        let name = f.a.sourceURL.appendingPathComponent("legacy")
        try Data("foreign".utf8).write(to:name,options:.atomic)
        #expect(throws: (any Error).self) { try HardLinkRollback(store:f.store).run() }
        #expect(try Data(contentsOf:name) == Data("foreign".utf8))
        #expect(try f.store.hardLinks)
    }

    @Test func changedArchiveRetainedAndCommandsAreStrict() throws {
        let f = try sample()
        let target = f.files.target(f.a,"a")
        let moved = f.files.root.appendingPathComponent("new")
        try FileManager.default.moveItem(at:target,to:moved)
        #expect(throws: (any Error).self) { try HardLinkRollback(store:f.store).preview() }
        try f.worker.scan()
        try HardLinkRollback(store:f.store).run()
        #expect(linkTarget(f.a.sourceURL.appendingPathComponent("2026-11/b").path) == moved.path)
        #expect(try OpenedContent(moved).linkCount == 1)
        #expect(try Command.parse(["--preview-rollback"]).readOnly)
        #expect(throws: SyncError.self) { try Command.parse(["--rollback-hard-links"]) }
        #expect(throws: SyncError.self) { try Command.parse(["--rollback-hard-links","yes"]) }
    }
}

extension HardLinkRollbackTests {
    @Test func movedArchiveWithOccupiedOldTargetWaits() throws {
        let f = try ContentFixture()
        let original = try f.sync("source")
        let target = f.files.target(f.a,"source")
        let moved = f.files.root.appendingPathComponent("moved")
        try FileManager.default.moveItem(at: target, to: moved)
        try Data("unrelated".utf8).write(to: target)
        try f.store.enableHardLinks()
        try f.worker.scan()
        #expect(linkTarget(original.path) == target.path)
        #expect(try Data(contentsOf:target) == Data("unrelated".utf8))
        #expect(try f.store.operations(f.a.id).isEmpty)
        #expect(!f.worker.report.issues.isEmpty)
        try FileManager.default.removeItem(at:target)
        try f.worker.scan()
        #expect(try OpenedContent(original).info == OpenedContent(moved).info)
        #expect(try f.store.issues(f.a.id).isEmpty)
    }
}

extension HardLinkRollbackTests {
    @Test func brokenBackupBeforeUpgradeLeavesV4Untouched() throws {
        let f = try ContentFixture()
        let file = try f.sync("old")
        let target = linkTarget(file.path)
        #expect(throws: (any Error).self) {
            try f.store.enableHardLinks { point in
                guard point == .backupCreated else { return }
                let files = try FileManager.default.contentsOfDirectory(at:f.files.temporary,includingPropertiesForKeys:nil)
                let url = try #require(files.first { $0.lastPathComponent.hasPrefix("state.v4-backup-") })
                try Data("corrupt".utf8).write(to:url,options:.atomic)
            }
        }
        #expect(try !f.store.hardLinks && linkTarget(file.path) == target)
    }

    @Test func interruptedRollbackRejectsCorruptedV5Backup() throws {
        let f = try sample()
        let job = HardLinkRollback(store:f.store) { if $0 == .journal { throw SyncError.message("中断") } }
        #expect(throws: SyncError.self) { try job.run() }
        let files = try FileManager.default.contentsOfDirectory(at:f.files.temporary,includingPropertiesForKeys:nil)
        let url = try #require(files.first { $0.lastPathComponent.hasPrefix("state.v5-backup-") })
        try Data("corrupt".utf8).write(to:url,options:.atomic)
        #expect(throws: (any Error).self) { try HardLinkRollback(store:f.store).run() }
        #expect(try f.store.hardLinks)
        #expect(try OpenedContent(f.a.sourceURL.appendingPathComponent("legacy")).linkCount == 3)
    }

    @Test func secondAccountBlockedBeforeFirstIsTouched() throws {
        let f = try sample()
        let worker = ContentWorker(store:f.store,accountID:f.b.id,settleSeconds:0)
        let file = try f.files.incoming(1,"2026-11/other")
        try worker.scan(); try worker.scan()
        try f.store.accounts.remove(f.b.id)
        #expect(throws: (any Error).self) { try HardLinkRollback(store:f.store).run() }
        #expect(try OpenedContent(file).linkCount == 2)
        #expect(try OpenedContent(f.a.sourceURL.appendingPathComponent("legacy")).linkCount == 3)
        #expect(try f.store.accounts.scalar("SELECT count(*) FROM hard_upgrade WHERE plan IS NOT NULL") == 0)
    }
}
