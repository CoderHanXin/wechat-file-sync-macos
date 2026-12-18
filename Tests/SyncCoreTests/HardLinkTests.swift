import Foundation
import Darwin
import Testing
@testable import SyncCore

struct HardLinkTests {
    private func fixture(_ protect: Bool = true) throws -> ContentFixture {
        let f = try ContentFixture(protect: protect)
        try f.store.enableHardLinks()
        return f
    }

    @Test func deleteIndependentlyMoveAndRestart() throws {
        let f = try fixture()
        let file = try f.sync("2026-11/a.txt")
        let target = f.files.target(f.a,"a.txt")
        let id = try OpenedContent(file).info.identity
        #expect(try OpenedContent(target).info.identity == id)
        #expect(try OpenedContent(file).linkCount == 2)
        #expect(try OpenedContent(file).info.mode & 0o222 == 0)
        let moved = f.files.root.appendingPathComponent("renamed")
        try FileManager.default.moveItem(at: target, to: moved)
        try f.worker.scan()
        #expect(try f.store.entities(f.a.id).first?.relative == "renamed")
        try FileManager.default.removeItem(at: moved)
        f.restart()
        for _ in 0..<4 { try f.worker.scan() }
        #expect(try OpenedContent(file).info.identity == id)
        #expect(try OpenedContent(file).linkCount == 1)
        #expect(f.worker.report.managedRootEnumerations == 0)
        #expect(try f.store.entities(f.a.id).first?.status == .missing)
        let new = try f.sync("2026-11/again.txt")
        #expect(try OpenedContent(new).info.identity != id)
        try FileManager.default.removeItem(at: new)
        try f.worker.scan()
        #expect(try OpenedContent(f.files.target(f.a,"again.txt")).linkCount == 1)
        #expect(fileInfo(target.path) == nil)
    }

    @Test(arguments: [2,3,4])
    func groupedErrors(_ n: Int) throws {
        let f = try fixture()
        let original = try f.files.incoming(0, "2026-11/a.txt")
        for i in 1..<n {
            let name = "2026-11/alias\(i)"
            try systemCall(link(original.path, f.a.sourceURL.appendingPathComponent(name).path), "创建样本")
            try f.store.recordIssue(f.a.id, relative: name, message: "文件存在其他硬链接")
        }
        try f.store.recordIssue(f.a.id, relative: "2026-11/a.txt", message: "文件存在其他硬链接")
        try f.worker.scan(); try f.worker.scan()
        #expect(f.worker.report.issues.isEmpty)
        #expect(try f.store.entities(f.a.id).count == 1)
        #expect(try f.store.sources(f.a.id).count == n)
        #expect(try f.store.issues(f.a.id).isEmpty)
        #expect(try OpenedContent(original).linkCount == n + 1)
        let entity = try #require(f.store.entities(f.a.id).first)
        try ReadOnlyPolicy(store: f.store).apply(entity, at: f.files.target(f.a,"a.txt"), protect: false)
        #expect(try OpenedContent(original).info.mode & 0o200 != 0)
    }

    @Test func externalAliasAndPause() throws {
        let f = try fixture()
        let first = try f.files.incoming(0, "2026-11/a")
        let alias = f.b.sourceURL.appendingPathComponent("external")
        try systemCall(link(first.path, alias.path), "外部样本")
        let original = try OpenedContent(first).info
        try f.worker.scan(); try f.worker.scan()
        #expect(try f.store.entities(f.a.id).isEmpty)
        #expect(try OpenedContent(alias).info == original)
        #expect(f.worker.report.issues.count == 1)
        try FileManager.default.removeItem(at: alias)
        try f.worker.scan(acceptNewFiles: false)
        #expect(try f.store.entities(f.a.id).isEmpty)
        try f.worker.scan(); try f.worker.scan()
        #expect(try OpenedContent(first).linkCount == 2)
        #expect(try f.store.issues(f.a.id).isEmpty)
    }

    @Test func duplicateContentAndNewAlias() throws {
        let f = try fixture()
        let a = try f.sync("2026-11/a.pdf")
        let b = try f.sync("2026-11/b.doc")
        #expect(try OpenedContent(a).info.identity == OpenedContent(b).info.identity)
        #expect(try OpenedContent(b).linkCount == 3)
        let extra = f.a.sourceURL.appendingPathComponent("2026-11/forward.pdf")
        try systemCall(link(b.path,extra.path),"转发")
        try f.worker.scan(); try f.worker.scan()
        #expect(try f.store.sources(f.a.id).count == 3)
        #expect(try f.store.entities(f.a.id).count == 1)
        #expect(try f.store.operations(f.a.id).isEmpty)
        #expect(try OpenedContent(a).linkCount == 4)
    }

    @Test func upgradePreservesHistoryAndWrongTargets() throws {
        let f = try ContentFixture()
        let first = try f.sync("first")
        let second = try f.sync("second")
        let old = try #require(linkTarget(first.path))
        let original = try OpenedContent(URL(fileURLWithPath: old)).info
        try systemCall(unlink(second.path), "删除模拟链接")
        try Data("other".utf8).write(to: second)
        try f.store.enableHardLinks()
        try f.worker.scan()
        #expect(try OpenedContent(first).info == original)
        #expect(try Data(contentsOf: second) == Data("other".utf8))
        #expect(try f.store.sources(f.a.id).contains { $0.relative == "second" && $0.status == .conflict })
        #expect(try f.store.entities(f.a.id).count == 1)
        let db = try ContentRepository(url: f.store.accounts.url, readOnly: true)
        #expect(try db.hardLinks)
        #expect(try db.accounts.accounts().count == 2)
    }

    @Test func databaseRollbackBeforeCommit() throws {
        let f = try ContentFixture()
        let name = try f.sync("before")
        #expect(throws: SyncError.self) {
            try f.store.enableHardLinks { if $0 == .beforeCommit { throw SyncError.message("模拟失败") } }
        }
        #expect(try !f.store.hardLinks)
        #expect(linkTarget(name.path) != nil)
        let dir = f.store.accounts.url.deletingLastPathComponent()
        let backup = try #require(FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys:nil)
            .first { $0.lastPathComponent.hasPrefix("state.v4-backup-") })
        let saved = try ContentRepository(url: backup, readOnly: true)
        #expect(try saved.sources(f.a.id) == f.store.sources(f.a.id))
    }

    @Test func conversionAndMergeResume() throws {
        for stage in [ContentCheckpoint.planSaved, .recoveryPrepared, .swapped, .associationSaved, .duplicateRemoved] {
            for legacy in [false,true] {
                let f = try ContentFixture()
                if !legacy { try f.store.enableHardLinks() }
                let a = try f.sync("2026-11/a")
                try f.store.enableHardLinks()
                var stopped = false
                f.restart { if $0 == stage && !stopped { stopped = true; throw SyncError.message("模拟退出") } }
                if legacy { try f.worker.scan() } else { _ = try f.sync("2026-11/b") }
                #expect(stopped)
                let reopened = try ContentRepository(url: f.store.accounts.url)
                let worker = ContentWorker(store: reopened, accountID: f.a.id, settleSeconds: 0)
                try worker.scan()
                #expect(try reopened.operations(f.a.id).isEmpty)
                #expect(try OpenedContent(a).linkCount == (legacy ? 2 : 3))
                #expect(try reopened.sources(f.a.id).allSatisfy { $0.hardLinked == true && $0.status == .linked })
                #expect(try !FileManager.default.contentsOfDirectory(atPath: f.a.source + "/2026-11").contains { $0.hasPrefix(temporaryPrefix) })
            }
        }
    }

    @Test func newFileResumesWithoutResurrectingRemovedArchive() throws {
        for stage in [ContentCheckpoint.planSaved, .recoveryInstalled, .permissionChanged] {
            let f = try fixture()
            var stopped = false
            f.restart { if $0 == stage && !stopped { stopped = true; throw SyncError.message("模拟退出") } }
            let a = try f.sync("2026-11/a")
            #expect(stopped)
            if stage == .recoveryInstalled { try FileManager.default.removeItem(at: f.files.target(f.a,"a")) }
            f.restart(); try f.worker.scan(); try f.worker.scan()
            #expect(try OpenedContent(a).linkCount == (stage == .recoveryInstalled ? 1 : 2))
            #expect(try f.store.operations(f.a.id).isEmpty)
        }
    }
}

extension HardLinkTests {
    @Test func onlyExplicitRestoreRecreatesArchive() throws {
        let f = try fixture()
        let original = try f.sync("2026-11/a")
        let target = f.files.target(f.a, "a")
        try FileManager.default.removeItem(at: target)
        try Data("do not replace".utf8).write(to: target)
        try f.worker.scan()
        let id = try #require(f.store.entities(f.a.id).first?.id)
        let runner = HardLinkOperations(store: f.store, account: f.a, root: f.files.root, checkpoint: nil)
        let restored = try runner.restoreArchive(id)
        #expect(try Data(contentsOf: target) == Data("do not replace".utf8))
        #expect(try OpenedContent(restored).info.identity == OpenedContent(original).info.identity)
        #expect(try OpenedContent(original).linkCount == 2)
    }

    @Test func legacyToolCleanedCanReturnButExternalCannot() throws {
        let f = try ContentFixture()
        let a = try f.sync("2026-11/a")
        let b = try f.sync("2026-11/b")
        let target = f.files.target(f.a, "a")
        let outside = f.files.temporary.appendingPathComponent("outside")
        try FileManager.default.removeItem(at: b)
        try f.worker.scan()
        try FileManager.default.moveItem(at: target, to: outside)
        try f.worker.scan()
        #expect(fileInfo(a.path) == nil)
        try f.store.enableHardLinks()
        try FileManager.default.moveItem(at: outside, to: target)
        try f.worker.scan()
        #expect(try OpenedContent(a).linkCount == 2)
        #expect(fileInfo(b.path) == nil)
    }

    @Test func noAutomaticRearchiveAfterSourceIsReplaced() throws {
        let f = try fixture(false)
        let src = try f.sync("2026-11/test")
        let target = f.files.target(f.a,"test")
        try Data("edited".utf8).write(to: src, options: .atomic)
        for _ in 0..<3 { try f.worker.scan() }
        #expect(try Data(contentsOf: src) == Data("edited".utf8))
        #expect(try Data(contentsOf: target) == Data("same".utf8))
        #expect(try f.store.entities(f.a.id).count == 1)
        #expect(!f.worker.report.issues.isEmpty)
    }
}

extension HardLinkTests {
    @Test func unknownHistoricalAliasDoesNotGetConvertedOrChmodded() throws {
        let f = try ContentFixture()
        let src = try f.sync("historical")
        let path = try #require(linkTarget(src.path))
        let other = f.files.temporary.appendingPathComponent("external")
        try systemCall(link(path,other.path),"创建未知入口")
        let before = try OpenedContent(other).info
        try f.store.enableHardLinks()
        try f.worker.scan()
        #expect(linkTarget(src.path) == path)
        #expect(try OpenedContent(other).info == before)
        #expect(!f.worker.report.issues.isEmpty)
        try FileManager.default.removeItem(at: other)
        try f.worker.scan()
        #expect(try OpenedContent(src).info == before)
        #expect(try f.store.operations(f.a.id).isEmpty)
        #expect(try f.store.issues(f.a.id).isEmpty)
    }

    @Test func historicalBaselineAndForwardStayOut() throws {
        let files = try MultiAccountFixture()
        let old = try files.incoming(0,"old")
        let a = try files.add(0)
        let store = try ContentRepository(url: files.repository.url)
        try store.enableHardLinks()
        let worker = ContentWorker(store: store, accountID: a.id, settleSeconds: 0)
        try systemCall(link(old.path, a.sourceURL.appendingPathComponent("forward").path), "历史入口")
        try worker.scan(); try worker.scan()
        #expect(try store.entities(a.id).isEmpty)
        #expect(try OpenedContent(old).linkCount == 2)
        #expect(try store.accounts.loadState(a.id).baseline.count == 2)
    }

    @Test func sharedPermissionRejectsExternalAlias() throws {
        let f = try fixture(false)
        let src = try f.sync("2026-11/data")
        let external = f.files.temporary.appendingPathComponent("other")
        try systemCall(link(src.path, external.path), "外部链接")
        let before = try OpenedContent(external).info
        let entity = try #require(f.store.entities(f.a.id).first)
        #expect(throws: SyncError.self) {
            try ReadOnlyPolicy(store: f.store).apply(entity, at: f.files.target(f.a, "data"), protect: true)
        }
        #expect(try OpenedContent(external).info == before)
        #expect(try f.store.operations(f.a.id).isEmpty)
    }

    @Test func mixedLegacyAndMissingSourceAreNotResurrected() throws {
        let f = try ContentFixture()
        let a = try f.sync("one")
        let b = try f.sync("two")
        let c = try f.sync("three")
        try FileManager.default.removeItem(at: b)
        let target = URL(fileURLWithPath: try #require(linkTarget(a.path)))
        let renamed = f.files.root.appendingPathComponent("moved")
        try f.store.enableHardLinks()
        try FileManager.default.moveItem(at: target, to: renamed)
        try f.worker.scan(acceptNewFiles: false)
        #expect(try OpenedContent(a).info.identity == OpenedContent(c).info.identity)
        #expect(try OpenedContent(renamed).linkCount == 3)
        #expect(fileInfo(b.path) == nil)
        #expect(try f.store.sources(f.a.id).filter(\.active).count == 2)
    }

    @Test func duplicateChangedAtSwapIsReturnedIntact() throws {
        let f = try fixture(false)
        let first = try f.sync("2026-11/a")
        let second = try f.files.incoming(0,"2026-11/b",text:"same")
        let store = f.store, account = f.a
        f.restart { checkpoint in
            guard checkpoint == .swapped, let op = try store.operations(account.id).first else { return }
            try Data("changed".utf8).write(to: account.sourceURL.appendingPathComponent("2026-11").appendingPathComponent(op.temporary))
        }
        try f.worker.scan(); try f.worker.scan()
        #expect(try Data(contentsOf:first) == Data("same".utf8))
        #expect(try Data(contentsOf:second) == Data("changed".utf8))
        #expect(try f.store.operations(f.a.id).isEmpty)
    }
}

extension HardLinkTests {
    @Test(arguments: [false,true])
    func wechatCleanupAfterLinkBeforeCommit(_ all: Bool) throws {
        let f = try fixture()
        let first = try f.files.incoming(0,"2026-11/a")
        let second = f.a.sourceURL.appendingPathComponent("2026-11/b")
        try systemCall(link(first.path,second.path),"模拟微信多入口")
        f.restart { if $0 == .recoveryInstalled { throw SyncError.message("退出") } }
        try f.worker.scan(); try f.worker.scan()
        try FileManager.default.removeItem(at: first)
        if all { try FileManager.default.removeItem(at: second) }
        f.restart(); try f.worker.scan()
        let target = try OpenedContent(f.files.target(f.a,"a"))
        #expect(target.linkCount == (all ? 1 : 2))
        #expect(target.info.mode & 0o222 == 0)
        #expect(try f.store.sources(f.a.id).filter(\.active).count == (all ? 0 : 1))
        #expect(try f.store.operations(f.a.id).isEmpty)
        #expect(fileInfo(first.path) == nil)
    }
}
