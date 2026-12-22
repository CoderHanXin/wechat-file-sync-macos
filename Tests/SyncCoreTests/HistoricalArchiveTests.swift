import Darwin
import Foundation
import SQLite3
import Testing

@testable import SyncCore

struct HistoricalArchiveTests {
    private let fm = FileManager.default

    private func date(_ day: String, time: String = "12:00:00") throws -> Date {
        try #require(ISO8601DateFormatter().date(from: "\(day)T\(time)Z"))
    }

    private func filter(_ start: String = "2026-11-01", _ end: String = "2026-11-30") throws -> HistoricalArchiveFilter {
        try HistoricalArchiveFilter(start: date(start), end: date(end), timeZone: .gmt)
    }

    private func session(_ files: MultiAccountFixture) throws -> ApplicationSession {
        let session = try ApplicationSession(database: files.repository.url,
            rootAuthorization: { DirectoryLease(url: $0.url) }, sourceAuthorization: { DirectoryLease(url: $0.sourceURL) },
            settleSeconds: 0)
        if try !session.store.archiveOnly { try session.store.enableHardLinks() }
        try session.store.enableArchive()
        return session
    }

    private func setMarker(_ marker: Data, on file: URL) throws {
        try systemCall(marker.withUnsafeBytes {
            setxattr(file.path, "com.apple.quarantine", $0.baseAddress, marker.count, 0, XATTR_NOFOLLOW)
        }, "设置隔离样本来源")
    }

    private func datedFile(_ files: MultiAccountFixture, _ path: String, _ created: Date) throws -> URL {
        let file = try files.incoming(0, path)
        try fm.setAttributes([.creationDate: created], ofItemAtPath: file.path)
        let actual = try #require(try readFileInfo(file.path))
        try #require(actual.identity.birthSeconds == Int64(created.timeIntervalSince1970))
        return file
    }

    @Test func selectedAccountAndMonthlyReceiptRulesApplyToBaselineIdentities() throws {
        let files = try MultiAccountFixture()
        let zip = try files.incoming(0, "2026-11/附件.zip")
        try setMarker(Data("0083;00;WeChat;".utf8), on: zip)
        let sameName = try files.incoming(0, "2026-12/附件.zip")
        let emptySource = try files.incoming(0, "2026-11/empty.pdf")
        try setMarker(Data("0083;00;;".utf8), on: emptySource)
        let otherApp = try files.incoming(0, "2026-11/local.pdf")
        try setMarker(Data("0083;00;Keka;".utf8), on: otherApp)
        let malformed = try files.incoming(0, "2026-11/bad.pdf")
        try setMarker(Data([255]), on: malformed)
        let old = try files.incoming(0, "2026-11/replaced.pdf")
        for path in ["2026-11/.hidden", "2026-11/unpacked/my.pdf", "2026-13/invalid.pdf", "root.pdf", "2026-10/prior.pdf"] {
            try files.incoming(0, path)
        }
        let foreign = try files.incoming(1, "2026-11/foreign.pdf")
        try fm.createSymbolicLink(at: zip.deletingLastPathComponent().appendingPathComponent("symlink.pdf"),
                                  withDestinationURL: foreign)
        let account = try files.add(0)
        let other = try files.add(1)
        try fm.linkItem(at: zip, to: zip.deletingLastPathComponent().appendingPathComponent("额外别名.zip"))
        try fm.moveItem(at: emptySource, to: emptySource.deletingLastPathComponent().appendingPathComponent("renamed.pdf"))
        try fm.linkItem(at: foreign, to: zip.deletingLastPathComponent().appendingPathComponent("foreign-alias.pdf"))
        try fm.moveItem(at: old, to: files.temporary.appendingPathComponent("saved-old"))
        try files.incoming(0, "2026-11/replaced.pdf")
        try files.incoming(0, "2026-11/new.pdf")
        let app = try session(files)
        try app.store.accounts.execute("PRAGMA query_only = ON")

        let result = try app.previewHistoricalArchive(accountID: account.id, filter: filter("2026-11-01", "2026-12-31"))
        #expect(result.accountID == account.id)
        #expect(result.counts == [.eligible: 3, .skipped: 2])
        #expect(Set(result.entries.filter { $0.status == .eligible }.map(\.relative)) == [
            "2026-11/附件.zip", "2026-11/renamed.pdf", "2026-12/附件.zip",
        ])
        #expect(Set(result.entries.filter { $0.status == .skipped }.map(\.relative)) == ["2026-11/local.pdf", "2026-11/bad.pdf"])
        #expect(result.issues.isEmpty)
        #expect(try readFileInfo(zip.path)?.identity != readFileInfo(sameName.path)?.identity)
        #expect(try allFiles(files.root).isEmpty)
        #expect(try app.previewHistoricalArchive(accountID: other.id, filter: filter()).entries.map(\.relative) == ["2026-11/foreign.pdf"])
    }

    @Test func keywordsAreCaseInsensitiveAndExclusionWinsAcrossMatchingAliases() throws {
        let files = try MultiAccountFixture()
        let clear = try files.incoming(0, "2026-11/REPORT.docx")
        let draft = try files.incoming(0, "2026-11/report-copy.docx")
        try fm.linkItem(at: draft, to: draft.deletingLastPathComponent().appendingPathComponent("report-DRAFT.docx"))
        try files.incoming(0, "2026-11/计划-TeMP.docx")
        try files.incoming(0, "2026-11/项目计划.docx")
        try files.incoming(0, "2026-11/unrelated.pdf")
        let account = try files.add(0)
        let app = try session(files)
        var query = try filter()
        query.includeKeywords = [" report ", "计划", " "]
        try app.setArchiveExclusions(ArchiveExclusions(keywords: ["draft", "temp"]))

        let result = try app.previewHistoricalArchive(accountID: account.id, filter: query)
        #expect(result.counts == [.eligible: 2, .excluded: 2])
        let excluded = result.entries.filter { $0.status == .excluded }
        #expect(Set(excluded.compactMap(\.detail)) == ["命中排除词「draft」", "命中排除词「temp」"])
        #expect(excluded.contains { $0.relative == "2026-11/report-DRAFT.docx" })
        #expect(result.entries.contains { $0.relative == "2026-11/REPORT.docx" && $0.status == .eligible })
        try app.setArchiveExclusions(ArchiveExclusions(keywords: [" "]))
        #expect(throws: SyncError.self) { try app.startHistoricalArchive(result) }
        #expect(try app.store.historicalBatchProgress() == nil)
        query.includeKeywords = []
        #expect(try app.previewHistoricalArchive(accountID: account.id, filter: query).counts == [.eligible: 5])
        #expect(try OpenedContent(clear).linkCount == 1)
    }

    @Test func globalKeywordsApplyAcrossAccountsAndOldSkipsRequireManualPreviewAfterRestart() throws {
        let files = try MultiAccountFixture()
        let first = try files.add(0), second = try files.add(1)
        let draft = try files.incoming(0, "2026-11/PLAN-Draft.docx")
        let other = try files.incoming(1, "2026-11/临时合同.pdf")
        let normal = try files.incoming(0, "2026-11/正式合同.pdf")
        let foreign = try files.incoming(1, "2026-11/临时解压.pdf")
        try setMarker(Data("0083;00;Keka;".utf8), on: foreign)
        let draftInfo = try #require(try readFileInfo(draft.path))
        do {
            let app = try session(files)
            #expect(try app.store.archiveExclusions().keywords.values.isEmpty)
            try app.setArchiveExclusions(ArchiveExclusions(keywords: [" draft ", "临时", "\n"]))
            try app.scan()
            try app.scan()
            #expect(try app.store.archiveExclusionSkips(first.id) == [ArchiveExclusionSkip(relative: "2026-11/PLAN-Draft.docx", match: .keyword("draft"))])
            #expect(try app.store.archiveExclusionSkips(second.id) == [ArchiveExclusionSkip(relative: "2026-11/临时合同.pdf", match: .keyword("临时"))])
            #expect(try app.store.issues(first.id).isEmpty && app.store.issues(second.id).isEmpty)
            #expect(try OpenedContent(draft).linkCount == 1 && OpenedContent(other).linkCount == 1)
            #expect(try OpenedContent(normal).linkCount == 2)
            #expect(try app.previewHistoricalArchive(accountID: first.id, filter: filter()).counts == [.excluded: 1])
            #expect(try app.previewHistoricalArchive(accountID: second.id, filter: filter()).counts == [.excluded: 1])
        }

        do {
            let app = try session(files)
            #expect(try app.store.archiveExclusions().keywords.values == ["draft", "临时"])
            try app.setArchiveExclusions(ArchiveExclusions(keywords: ["临时"]))
        }
        let app = try session(files)
        try app.scan()
        app.wake()
        try app.scan()
        #expect(try app.store.archiveExclusions().keywords.values == ["临时"])
        #expect(try app.previewHistoricalArchive(accountID: first.id, filter: filter()).counts == [.eligible: 1])
        #expect(try app.previewHistoricalArchive(accountID: second.id, filter: filter()).counts == [.excluded: 1])
        #expect(try readFileInfo(draft.path) == draftInfo)
        #expect(try OpenedContent(draft).linkCount == 1 && OpenedContent(other).linkCount == 1)
        #expect(try archiveInventory(files.root).count == 1)

        let renamed = draft.deletingLastPathComponent().appendingPathComponent("旧版.docx")
        try fm.moveItem(at: draft, to: renamed)
        let replacement = try files.incoming(0, "2026-11/PLAN-Draft.docx")
        for _ in 0..<2 { app.wake(); try app.scan() }
        #expect(try OpenedContent(renamed).linkCount == 1 && OpenedContent(replacement).linkCount == 2)
        #expect(try app.previewHistoricalArchive(accountID: first.id, filter: filter()).entries.map(\.relative) == ["2026-11/旧版.docx"])
        #expect(try app.store.archiveExclusionSkips(first.id).map(\.match) == [.keyword("draft")])
    }

    @Test func aMatchingAliasSuppressesPendingAutomaticIntakeForItsIdentity() throws {
        let files = try MultiAccountFixture()
        let account = try files.add(0)
        let app = try session(files)
        try app.setArchiveExclusions(ArchiveExclusions(keywords: ["draft"]))
        let source = try files.incoming(0, "2026-11/plan.docx")
        let worker = ArchiveWorker(store: app.store, account: account, root: files.root, settle: 0, watch: false)
        let index = ManagedRootIndex(root: files.root)
        try worker.scan(accept: true, index: index)
        #expect(worker.report.hasPendingIntake)
        try fm.linkItem(at: source, to: source.deletingLastPathComponent().appendingPathComponent("draft.docx"))
        for _ in 0..<2 { worker.events.rescan(); try worker.scan(accept: true, index: index) }
        #expect(try app.store.archiveExclusionSkips(account.id).map(\.relative) == ["2026-11/draft.docx"])
        #expect(try app.store.entities(account.id).isEmpty && archiveInventory(files.root).isEmpty)
        #expect(try app.previewHistoricalArchive(accountID: account.id, filter: filter()).counts == [.excluded: 1])
    }

    @Test func extensionExclusionsPreserveLegacyKeywordsAndUseOnlyTheFinalSuffix() throws {
        let files = try MultiAccountFixture()
        let older = try files.incoming(0, "2026-11/历史资料.ZIP")
        let first = try files.add(0), second = try files.add(1)
        let received = try files.incoming(0, "2026-11/新资料.zip")
        let double = try files.incoming(0, "2026-11/说明.zip.pdf")
        let extensionless = try files.incoming(0, "2026-11/说明")
        let compressed = try files.incoming(1, "2026-11/附件.tar.GZ")
        let keyword = try files.incoming(1, "2026-11/附件.TMP")
        let rules = ArchiveExclusions(keywords: [".tmp"], fileExtensions: [" .ZIP ", "zip", "gz"])
        do {
            let app = try session(files)
            try app.store.accounts.execute("CREATE TABLE archive_settings(id INTEGER PRIMARY KEY CHECK(id=1), exclusion_keywords BLOB NOT NULL)")
            try app.store.accounts.execute("INSERT INTO archive_settings VALUES(1,?)", [.blob(Data("[\".tmp\"]".utf8))])
            #expect(try app.store.archiveExclusions() == ArchiveExclusions(keywords: [".tmp"]))
            try app.setArchiveExclusions(rules)
            #expect(rules.fileExtensions == ["zip", "gz"])
            for _ in 0..<2 { try app.scan() }
            #expect(try app.store.archiveExclusionSkips(first.id) == [
                ArchiveExclusionSkip(relative: "2026-11/新资料.zip", match: .fileExtension("zip"))
            ])
            #expect(try Set(app.store.archiveExclusionSkips(second.id).map(\.match.detail)) == ["命中排除词「.tmp」", "命中排除后缀「.gz」"])
            #expect(try [older, received, compressed, keyword].allSatisfy { try OpenedContent($0).linkCount == 1 })
            #expect(try [double, extensionless].allSatisfy { try OpenedContent($0).linkCount == 2 })
            let preview = try app.previewHistoricalArchive(accountID: first.id, filter: filter())
            #expect(preview.counts == [.excluded: 2])
            #expect(preview.entries.allSatisfy { $0.detail == "命中排除后缀「.zip」" })
        }

        let app = try session(files)
        #expect(try app.store.archiveExclusions() == rules)
        let withoutZIP = ArchiveExclusions(keywords: [".tmp"], fileExtensions: ["gz"])
        try app.setArchiveExclusions(withoutZIP)
        for _ in 0..<2 { app.wake(); try app.scan() }
        #expect(try OpenedContent(received).linkCount == 1)
        let preview = try app.previewHistoricalArchive(accountID: first.id, filter: filter())
        #expect(preview.counts == [.eligible: 2])
        try app.setArchiveExclusions(rules)
        #expect(throws: SyncError.self) { try app.startHistoricalArchive(preview) }
        try app.setArchiveExclusions(withoutZIP)
        _ = try app.startHistoricalArchive(try app.previewHistoricalArchive(accountID: first.id, filter: filter()))
        for _ in 0..<8 { try app.scan() }
        #expect(try app.store.historicalBatchProgress()?.archived == 2)
        #expect(try [older, received].allSatisfy { try OpenedContent($0).linkCount == 2 })
    }

    @Test func skipWriteFailureCannotAdmitTheExcludedFile() throws {
        let files = try MultiAccountFixture()
        let account = try files.add(0)
        let app = try session(files)
        try app.setArchiveExclusions(ArchiveExclusions(keywords: ["draft"]))
        let file = try files.incoming(0, "2026-11/draft.pdf")
        try app.store.accounts.execute("PRAGMA query_only = ON")
        #expect(throws: SyncError.self) { try app.scan() }
        #expect(try app.store.archiveExclusionSkips(account.id).isEmpty && archiveInventory(files.root).isEmpty)
        #expect(try OpenedContent(file).linkCount == 1)
    }

    @Test func rangeIncludesBothBoundaryDaysAndUsesDirectoryForWholeMonths() throws {
        let files = try MultiAccountFixture()
        _ = try datedFile(files, "2026-01/before.pdf", date("2026-01-19", time: "23:59:59"))
        _ = try datedFile(files, "2026-01/first.pdf", date("2026-01-20", time: "00:00:00"))
        _ = try datedFile(files, "2026-01/mismatch.pdf", date("2026-03-20"))
        _ = try datedFile(files, "2026-01/unknown.pdf", Date(timeIntervalSince1970: 0))
        _ = try datedFile(files, "2026-02/whole.pdf", date("2025-05-01"))
        _ = try datedFile(files, "2026-03/last.pdf", date("2026-03-10", time: "23:59:59"))
        _ = try datedFile(files, "2026-03/after.pdf", date("2026-03-11", time: "00:00:00"))
        let account = try files.add(0)
        let app = try session(files)

        let result = try app.previewHistoricalArchive(accountID: account.id, filter: filter("2026-01-20", "2026-03-10"))
        #expect(result.counts == [.eligible: 3, .dateNeedsReview: 2])
        #expect(result.entries.filter { $0.status == .eligible }.map(\.relative) == [
            "2026-01/first.pdf", "2026-02/whole.pdf", "2026-03/last.pdf",
        ])
        #expect(result.entries.filter { $0.status == .dateNeedsReview }.map(\.relative) == ["2026-01/mismatch.pdf", "2026-01/unknown.pdf"])
        let single = try app.previewHistoricalArchive(accountID: account.id, filter: filter("2026-03-10", "2026-03-10"))
        #expect(single.entries.map(\.relative) == ["2026-03/last.pdf"])
        let january = try app.previewHistoricalArchive(accountID: account.id, filter: filter("2026-01-01", "2026-01-31"))
        #expect(january.counts == [.eligible: 4])
        #expect(throws: SyncError.self) {
            try app.previewHistoricalArchive(accountID: account.id, filter: filter("2026-03-11", "2026-03-10"))
        }
    }

    @Test func dayFilteringUsesLocalCalendarBoundariesOnDaylightSavingTransition() throws {
        let files = try MultiAccountFixture()
        _ = try datedFile(files, "2026-03/prior.pdf", date("2026-03-08", time: "07:59:59"))
        _ = try datedFile(files, "2026-03/first.pdf", date("2026-03-08", time: "08:00:00"))
        _ = try datedFile(files, "2026-03/last.pdf", date("2026-03-09", time: "06:59:59"))
        _ = try datedFile(files, "2026-03/next.pdf", date("2026-03-09", time: "07:00:00"))
        let account = try files.add(0)
        let app = try session(files)
        var query = try filter("2026-03-08", "2026-03-08")
        query.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let result = try app.previewHistoricalArchive(accountID: account.id, filter: query)
        #expect(result.entries.map(\.relative) == ["2026-03/first.pdf", "2026-03/last.pdf"])
    }

    @Test func previewRecognizesMovedAndRemovedArchivesWithoutWritingReconciliation() throws {
        let files = try MultiAccountFixture()
        let moved = try files.incoming(0, "2026-11/moved.pdf")
        let deleted = try files.incoming(0, "2026-11/deleted.pdf")
        let present = try files.incoming(0, "2026-11/present.pdf")
        let pending = try files.incoming(0, "2026-11/pending.pdf")
        let new = try files.incoming(0, "2026-11/new.pdf")
        try setMarker(Data("0083;00;WeChat;".utf8), on: new)
        try systemCall(chmod(new.path, 0o440), "设置样本权限")
        let account = try files.add(0)
        let app = try session(files)
        for file in [moved, deleted, present, pending] {
            let target = files.target(account, file.lastPathComponent)
            if file != pending { try fm.linkItem(at: file, to: target) }
            let identity = try #require(try readFileInfo(file.path)).identity
            let relative = try relativePath(target, in: files.root)
            try app.store.put(ContentEntity(id: file.lastPathComponent, accountID: account.id, relative: relative,
                identity: identity, status: file == pending ? .pending : .ready))
            try app.store.put(ContentSource(id: UUID().uuidString, accountID: account.id,
                relative: try relativePath(file, in: account.sourceURL), entityID: file.lastPathComponent,
                originalName: file.lastPathComponent, receivedIdentity: identity, receivedDigest: nil,
                status: .linked, active: true, linkRelative: relative, hardLinked: true))
        }
        let organized = files.root.appendingPathComponent("整理")
        try fm.createDirectory(at: organized, withIntermediateDirectories: false)
        try fm.moveItem(at: files.target(account, "moved.pdf"), to: organized.appendingPathComponent(".已改名"))
        try fm.removeItem(at: files.target(account, "deleted.pdf"))
        try Data("occupied".utf8).write(to: files.target(account, "deleted.pdf"))
        let before = try app.store.entities(account.id).sorted { $0.id < $1.id }
        let sources = try app.store.sources(account.id).sorted { $0.id < $1.id }
        let targets = try archiveInventory(files.root)
        let source = try OpenedContent(new)
        let attrs = try source.attributes()
        let data = try Data(contentsOf: new)
        let writes = sqlite3_total_changes64(app.store.accounts.database)
        try app.store.accounts.execute("PRAGMA query_only = ON")

        let result = try app.previewHistoricalArchive(accountID: account.id, filter: filter())
        #expect(result.counts == [.eligible: 1, .alreadyArchived: 2, .requiresRestore: 1, .skipped: 1])
        #expect(result.entries.first { $0.relative == "2026-11/moved.pdf" }?.detail == "整理/.已改名")
        #expect(result.entries.first { $0.relative == "2026-11/deleted.pdf" }?.status == .requiresRestore)
        #expect(result.issues.isEmpty)
        #expect(try app.store.entities(account.id).sorted { $0.id < $1.id } == before)
        #expect(try app.store.sources(account.id).sorted { $0.id < $1.id } == sources)
        #expect(sqlite3_total_changes64(app.store.accounts.database) == writes)
        #expect(try archiveInventory(files.root) == targets)
        #expect(try OpenedContent(new).info == source.info && OpenedContent(new).linkCount == 1)
        #expect(try OpenedContent(new).attributes() == attrs)
        #expect(try Data(contentsOf: new) == data)
    }

    @Test func redirectedMonthIsReportedAndCannotContributeCandidates() throws {
        let files = try MultiAccountFixture()
        let outside = try files.incoming(0, "2026-11/original.pdf")
        try files.incoming(0, "2026-12/local.pdf")
        let account = try files.add(0)
        let saved = files.temporary.appendingPathComponent("outside")
        let november = outside.deletingLastPathComponent()
        try fm.moveItem(at: november, to: saved)
        try fm.createSymbolicLink(at: november, withDestinationURL: saved)
        let app = try session(files)

        let result = try app.previewHistoricalArchive(accountID: account.id, filter: filter("2026-11-01", "2026-12-31"))
        #expect(result.entries.map(\.relative) == ["2026-12/local.pdf"])
        #expect(result.issues.map(\.relative) == ["2026-11"])
        #expect(try allFiles(files.root).isEmpty)
    }

    @Test func previewRequiresMatchingAuthorizationAndAnActiveAccount() throws {
        let files = try MultiAccountFixture()
        try files.incoming(0)
        let account = try files.add(0)
        let wrongSource = try ApplicationSession(database: files.repository.url,
            rootAuthorization: { DirectoryLease(url: $0.url) },
            sourceAuthorization: { _ in DirectoryLease(url: files.sources[1]) })
        try wrongSource.store.enableHardLinks()
        try wrongSource.store.enableArchive()
        #expect(throws: SyncError.self) { try wrongSource.previewHistoricalArchive(accountID: account.id, filter: filter()) }
        try wrongSource.store.accounts.remove(account.id)
        #expect(throws: SyncError.self) { try wrongSource.previewHistoricalArchive(accountID: account.id, filter: filter()) }
    }
}
