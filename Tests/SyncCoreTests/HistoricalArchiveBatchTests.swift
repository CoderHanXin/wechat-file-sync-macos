import Darwin
import Foundation
import Testing

@testable import SyncCore

private struct BatchFixture {
    let files: MultiAccountFixture
    let account: Account
    let other: Account
    let filter: HistoricalArchiveFilter

    init(_ names: [String], second: [String] = []) throws {
        let files = try MultiAccountFixture()
        self.files = files
        for name in names { try files.incoming(0, "2026-11/" + name) }
        for name in second { try files.incoming(1, "2026-11/" + name) }
        account = try files.add(0)
        other = try files.add(1)
        let parser = ISO8601DateFormatter()
        filter = try HistoricalArchiveFilter(start: #require(parser.date(from: "2026-11-01T12:00:00Z")),
                                             end: #require(parser.date(from: "2026-11-30T12:00:00Z")), timeZone: .gmt)
    }

    func session(sourceAuthorization: @escaping (Account) throws -> DirectoryLease = { DirectoryLease(url: $0.sourceURL) }) throws -> ApplicationSession {
        let app = try ApplicationSession(database: files.repository.url,
            rootAuthorization: { DirectoryLease(url: $0.url) }, sourceAuthorization: sourceAuthorization, settleSeconds: 0)
        if try !app.store.archiveOnly { try app.store.enableHardLinks() }
        try app.store.enableArchive()
        return app
    }

    func preview(_ app: ApplicationSession, account: Account? = nil) throws -> HistoricalArchivePreview {
        try app.previewHistoricalArchive(accountID: (account ?? self.account).id, filter: filter)
    }

    func source(_ name: String) -> URL { account.sourceURL.appendingPathComponent("2026-11/" + name) }
    func target(_ name: String) -> URL { files.target(account, name) }

    func progress(_ app: ApplicationSession) throws -> HistoricalBatchProgress {
        try #require(try app.snapshot().historicalArchive)
    }

    func turn(_ app: ApplicationSession) throws {
        app.wake()
        try app.scan()
    }

    func complete(_ app: ApplicationSession) throws -> HistoricalBatchProgress {
        for _ in 0..<60 {
            let status = try progress(app)
            if status.state == .completed { return status }
            try #require(status.state == .running)
            try turn(app)
        }
        throw SyncError.message("隔离样本的批次未在预期轮次内完成")
    }
}

struct HistoricalArchiveBatchTests {
    private let fm = FileManager.default

    @Test func oneUnfinishedBatchAndRelaunchRequiresExplicitResume() throws {
        let names = (0..<15).map { "report-\($0).pdf" }
        let f = try BatchFixture(names, second: ["elsewhere.pdf"])
        let id: String
        let completedName: String
        let processed: Int
        do {
            let app = try f.session()
            let preview = try f.preview(app)
            #expect(try allFiles(f.files.root).isEmpty)
            id = try app.startHistoricalArchive(preview)
            #expect(try f.progress(app).total == 15)
            #expect(throws: SyncError.self) { try app.startHistoricalArchive(preview) }
            try f.turn(app)
            let initial = try f.progress(app)
            #expect(initial.archived > 0 && initial.archived < initial.total)
            processed = initial.processed
            let file = try #require(try app.store.historicalBatchFiles(id).first { $0.state == .archived })
            completedName = URL(fileURLWithPath: file.relative).lastPathComponent
            try app.pauseHistoricalArchive(id)
            try f.turn(app)
            #expect(try f.progress(app).processed == processed)
            #expect(throws: SyncError.self) { try app.startHistoricalArchive(f.preview(app, account: f.other)) }
            try fm.removeItem(at: f.target(completedName))
            // Terminate while the batch is marked running, before the next turn.
            try app.resumeHistoricalArchive(id)
        }
        let reopened = try f.session()
        #expect(try f.progress(reopened).state == .paused)
        try f.turn(reopened)
        #expect(try f.progress(reopened).processed == processed)
        try reopened.resumeHistoricalArchive(id)
        let final = try f.complete(reopened)
        #expect(final.archived == 15 && final.skipped == 0 && final.failed == 0 && final.remaining == 0)
        #expect(try readFileInfo(f.target(completedName).path) == nil)
        #expect(try readFileInfo(f.source(completedName).path) != nil)
        let second = try reopened.startHistoricalArchive(f.preview(reopened, account: f.other))
        #expect(second != id)
        #expect(try f.complete(reopened).archived == 1)
        #expect(try readFileInfo(f.files.target(f.other, "elsewhere.pdf").path)?.regular == true)
    }

    @Test func anUnstartedBatchSurvivesExistingDatabaseVersionRoundTrip() throws {
        let f = try BatchFixture(["report.pdf"])
        let id: String
        do {
            let app = try f.session()
            id = try app.startHistoricalArchive(f.preview(app))
            try app.store.rollbackArchive()
            #expect(try app.store.hardLinks)
            #expect(try readFileInfo(f.target("report.pdf").path) == nil)
        }
        let reopened = try f.session()
        #expect(try f.progress(reopened).id == id && f.progress(reopened).state == .paused)
        try reopened.resumeHistoricalArchive(id)
        #expect(try f.complete(reopened).archived == 1)
    }

    @Test func aNewReceiptGetsItsNormalTurnBeforeTheHistoricalBacklog() throws {
        let f = try BatchFixture((0..<20).map { "history-\($0).pdf" })
        let app = try f.session()
        _ = try app.startHistoricalArchive(f.preview(app))
        try f.turn(app)
        let first = try f.progress(app).processed
        #expect(first < 20)
        let source = try f.files.incoming(1, "2026-11/new.pdf")
        try f.turn(app)
        #expect(try f.progress(app).processed == first)
        try f.turn(app)
        #expect(try readFileInfo(f.files.target(f.other, "new.pdf").path)?.identity == readFileInfo(source.path)?.identity)
        #expect(try f.progress(app).state == .running)
        #expect(try f.complete(app).archived == 20)
    }

    @Test func anUnavailableSourcePausesTheBatchUntilExplicitlyResumed() throws {
        let f = try BatchFixture(["report.pdf"])
        var access = true
        let app = try f.session { account in
            if account.id == f.account.id && !access { throw SyncError.message("临时授权已失效") }
            return DirectoryLease(url: account.sourceURL)
        }
        let id = try app.startHistoricalArchive(f.preview(app))
        access = false
        try f.turn(app)
        let paused = try f.progress(app)
        #expect(paused.state == .paused && paused.processed == 0 && paused.notice == "临时授权已失效")
        #expect(try readFileInfo(f.target("report.pdf").path) == nil)
        access = true
        try f.turn(app)
        #expect(try f.progress(app).processed == 0)
        try app.resumeHistoricalArchive(id)
        #expect(try f.complete(app).archived == 1)
    }

    @Test func previouslyExcludedReceiptIsLinkedOnlyByConfirmedBatch() throws {
        let f = try BatchFixture([])
        let app = try f.session()
        try app.setArchiveExclusions(ArchiveExclusions(keywords: ["draft"]))
        let source = try f.files.incoming(0, "2026-11/draft.pdf")
        try f.turn(app)
        #expect(try app.store.archiveExclusionSkips(f.account.id).count == 1)
        try app.setArchiveExclusions(ArchiveExclusions(keywords: []))
        try f.turn(app)
        #expect(try readFileInfo(f.target("draft.pdf").path) == nil)
        let preview = try f.preview(app)
        #expect(preview.counts == [.eligible: 1])
        _ = try app.startHistoricalArchive(preview)
        #expect(try f.complete(app).archived == 1)
        #expect(try readFileInfo(f.target("draft.pdf").path)?.identity == readFileInfo(source.path)?.identity)
        #expect(try f.preview(app).counts == [.alreadyArchived: 1])
    }

    @Test func confirmedFilesAreRecheckedAndNewFilesDoNotJoinTheBatch() throws {
        let f = try BatchFixture(["changed.pdf", "removed.pdf", "normal.pdf", "blocked.pdf", "blocked.ZIP", "already.pdf"])
        let alias = f.source("alias-DRAFT.pdf")
        try fm.linkItem(at: f.source("blocked.pdf"), to: alias)
        let app = try f.session()
        let preview = try f.preview(app)
        let id = try app.startHistoricalArchive(preview)
        let original = try OpenedContent(f.source("normal.pdf"))
        let attributes = try original.attributes()
        let contents = try Data(contentsOf: f.source("normal.pdf"))
        try fm.moveItem(at: f.source("changed.pdf"), to: f.files.temporary.appendingPathComponent("kept-changed"))
        try f.files.incoming(0, "2026-11/changed.pdf", text: "replacement")
        try fm.removeItem(at: f.source("removed.pdf"))
        try app.setArchiveExclusions(ArchiveExclusions(keywords: ["draft"], fileExtensions: ["zip"]))
        let source = f.source("already.pdf")
        let info = try #require(try readFileInfo(source.path))
        let organized = f.files.root.appendingPathComponent("已整理.pdf")
        try fm.linkItem(at: source, to: organized)
        try app.store.put(ContentEntity(id: "known", accountID: f.account.id, relative: "已整理.pdf", identity: info.identity, status: .ready))
        try Data("occupied".utf8).write(to: f.target("normal.pdf"))

        let result = try f.complete(app)
        #expect(result.total == 6 && result.archived == 1 && result.skipped == 5 && result.failed == 0)
        let rows = try app.store.historicalBatchFiles(id)
        #expect(rows.first { $0.relative.hasSuffix("alias-DRAFT.pdf") || $0.relative.hasSuffix("blocked.pdf") }?.detail?.contains("draft") == true)
        #expect(rows.first { $0.relative.hasSuffix("blocked.ZIP") }?.detail == "命中排除后缀「.zip」")
        #expect(try readFileInfo(f.target("normal (微信 2).pdf").path)?.identity == original.info.identity)
        #expect(try Data(contentsOf: f.target("normal.pdf")) == Data("occupied".utf8))
        #expect(try OpenedContent(f.source("normal.pdf")).info == original.info)
        #expect(try OpenedContent(f.source("normal.pdf")).attributes() == attributes)
        #expect(try Data(contentsOf: f.source("normal.pdf")) == contents)
        #expect(try readFileInfo(f.target("already.pdf").path) == nil)
        #expect(try Data(contentsOf: f.target("changed.pdf")) == Data("replacement".utf8))
    }

    enum Interruption: CaseIterable { case planned, linked, moved, removed }
    private struct Interrupted: Error {}

    @Test(arguments: Interruption.allCases)
    func interruptedLinkIsReconciledWithoutRecreatingMissingEntries(_ stage: Interruption) throws {
        let f = try BatchFixture(["a.pdf", "b.pdf"])
        let id: String
        do {
            let app = try f.session()
            id = try app.startHistoricalArchive(f.preview(app))
            let worker = ArchiveWorker(store: app.store, account: f.account, root: f.files.root, watch: false,
                checkpoint: { if $0 == (stage == .planned ? .planSaved : .swapped) { throw Interrupted() } })
            let file = try #require(try app.store.nextHistoricalFile(id))
            #expect(throws: Interrupted.self) { try worker.advanceHistoricalFile(file, index: ManagedRootIndex(root: f.files.root)) }
            #expect(try app.store.nextHistoricalFile(id)?.state == .linking)
            #expect(try f.progress(app).processed == 0)
        }
        let moved = f.files.root.appendingPathComponent("已移动.pdf")
        if stage == .moved { try fm.moveItem(at: f.target("a.pdf"), to: moved) }
        if stage == .removed { try fm.removeItem(at: f.target("a.pdf")) }

        let app = try f.session()
        #expect(try f.progress(app).state == .paused)
        try app.resumeHistoricalArchive(id)
        let final = try f.complete(app)
        let missing = stage == .planned || stage == .removed
        #expect(final.archived == (missing ? 1 : 2) && final.failed == (missing ? 1 : 0))
        #expect(try readFileInfo(f.target("b.pdf").path)?.identity == readFileInfo(f.source("b.pdf").path)?.identity)
        #expect(try readFileInfo(f.target("a.pdf").path)?.regular == (stage == .linked ? true : nil))
        #expect(try readFileInfo(moved.path)?.regular == (stage == .moved ? true : nil))
        #expect(try OpenedContent(f.source("a.pdf")).linkCount == (missing ? 1 : 2))
        #expect(try app.store.restorable(f.account.id).count == (missing ? 1 : 0))
    }

    @Test func contestedTargetLeavesOriginalAndOccupantIntact() throws {
        let f = try BatchFixture(["report.pdf"])
        let app = try f.session()
        let id = try app.startHistoricalArchive(f.preview(app))
        let worker = ArchiveWorker(store: app.store, account: f.account, root: f.files.root, watch: false,
            checkpoint: { if $0 == .planSaved { try Data("occupied".utf8).write(to: f.target("report.pdf")) } })
        let file = try #require(try app.store.nextHistoricalFile(id))
        try worker.advanceHistoricalFile(file, index: ManagedRootIndex(root: f.files.root))
        #expect(try f.progress(app).failed == 1)
        #expect(try app.store.entities(f.account.id).isEmpty)
        #expect(try Data(contentsOf: f.target("report.pdf")) == Data("occupied".utf8))
        #expect(try OpenedContent(f.source("report.pdf")).linkCount == 1)
    }

    @Test func resultWriteFailureKeepsTheLinkIntentAndProgressConsistent() throws {
        let f = try BatchFixture(["report.pdf"])
        let id: String
        do {
            let app = try f.session()
            id = try app.startHistoricalArchive(f.preview(app))
            try app.store.accounts.execute("""
                CREATE TEMP TRIGGER fail_history_result BEFORE UPDATE OF state ON historical_batch_files
                WHEN NEW.state='archived' BEGIN SELECT RAISE(ABORT,'temporary batch test'); END
                """)
            let worker = ArchiveWorker(store: app.store, account: f.account, root: f.files.root, watch: false)
            let file = try #require(try app.store.nextHistoricalFile(id))
            #expect(throws: SyncError.self) { try worker.advanceHistoricalFile(file, index: ManagedRootIndex(root: f.files.root)) }
            #expect(try app.store.entities(f.account.id).first?.status == .pending)
            #expect(try app.store.nextHistoricalFile(id)?.state == .linking)
            #expect(try f.progress(app).processed == 0)
            #expect(try OpenedContent(f.source("report.pdf")).linkCount == 2)
        }
        let app = try f.session()
        try app.resumeHistoricalArchive(id)
        #expect(try f.complete(app).archived == 1)
        #expect(try OpenedContent(f.source("report.pdf")).linkCount == 2)
    }
}
