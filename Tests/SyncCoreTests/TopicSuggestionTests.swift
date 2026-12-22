import Foundation
import Testing

@testable import SyncCore

struct TopicSuggestionTests {
    private let route = MagpieTopicRoute(model: "codex/test-model", accountPin: "codex/test-account")

    @Test func plainKeywordListsKeepBothWordsAndLeaveOtherInstructionsToTheDraftModel() {
        #expect(ArchiveOrganizationRule.literalAnyKeywords(from: "包含法人库、法人综合库") == ["法人库", "法人综合库"])
        #expect(ArchiveOrganizationRule.literalAnyKeywords(from: "文件名包含 两地材料， 异地材料 ") == ["两地材料", "异地材料"])
        for request in ["同时包含采购和盖章", "包含合同、发票，移到备查", "包含合同、发票，排除样本",
                        "包含合同、", "包含合同、发票或报价"] {
            #expect(ArchiveOrganizationRule.literalAnyKeywords(from: request) == nil)
        }
    }

    @Test func aLegacyConnectionDoesNotEnableMovingFiles() throws {
        let fixture = try MultiAccountFixture()
        let url = fixture.temporary.appendingPathComponent("legacy-topics.sqlite")
        do {
            let db = try SQLiteConnection(url: url)
            try db.execute("CREATE TABLE settings(id INTEGER PRIMARY KEY CHECK(id=1), route BLOB NOT NULL)")
            try db.execute("INSERT INTO settings(id,route) VALUES(1,?)", [.blob(try JSONEncoder().encode(route))])
            try db.execute("""
                CREATE TABLE suggestions(sequence INTEGER PRIMARY KEY, account_id TEXT NOT NULL, entity_id TEXT NOT NULL,
                    filename TEXT NOT NULL, status TEXT NOT NULL, topic TEXT, UNIQUE(account_id,entity_id))
                """)
            try db.execute("INSERT INTO suggestions(account_id,entity_id,filename,status) VALUES('a','legacy','旧文件.pdf','pending')")
            try db.execute("INSERT INTO suggestions(account_id,entity_id,filename,status,topic) VALUES('a','saved','旧主题.pdf','suggested','旧主题')")
        }
        let store = try TopicSuggestionStore(url: url)
        #expect(store.settings == ArchiveTopicSettings(route: route, automaticallyOrganize: false))
        #expect(try store.cached(accountID: "a", names: ["旧主题.pdf"]) == ["旧主题.pdf": .topic("旧主题")])
        try store.configure(route, automaticallyOrganize: true)
        #expect(try store.next() == nil)
        let new = NewArchiveForTopics(accountID: "a", entityID: "current", originalName: "新主题.pdf", archiveRelative: "微信文件/示例/新主题.pdf")
        try store.enqueue(new)
        #expect(try store.next() == new)
        try store.dropUnfinished(accountID: "a", entityIDs: [new.entityID])
        #expect(try store.next() == nil)
        #expect(try store.cached(accountID: "a", names: ["旧主题.pdf"]) == ["旧主题.pdf": .topic("旧主题")])
    }

    @Test func optInQueueAndInterruptedCallAreIndependentPerAccount() throws {
        let fixture = try MultiAccountFixture()
        let url = fixture.temporary.appendingPathComponent("topics.sqlite")
        let first = NewArchiveForTopics(accountID: "a", entityID: "one", originalName: "可信数据空间_方案.pdf")
        let second = NewArchiveForTopics(accountID: "b", entityID: "two", originalName: "会议纪要.pdf")
        let third = NewArchiveForTopics(accountID: "b", entityID: "three", originalName: "传统村落保护.pdf")
        do {
            let store = try TopicSuggestionStore(url: url)
            try store.enqueue(first)
            #expect(try store.next() == nil)
            try store.configure(route)
            try store.enqueue(first)
            try store.enqueue(first)
            try store.enqueue(second)
            try store.enqueue(third)
            #expect(try store.next() == first)
            try store.markStarted(first)
            try store.finish(first, result: .success("可信数据空间"))
            #expect(try store.recent(accountID: "a").map(\.topic) == ["可信数据空间"])
            #expect(try store.next() == second)
            try store.markStarted(second)
        }
        let reopened = try TopicSuggestionStore(url: url)
        #expect(reopened.route == route)
        #expect(try reopened.recent(accountID: "b").map(\.status) == [.pending, .unavailable])
        #expect(try reopened.next() == third)
        try reopened.configure(nil)
        try reopened.finish(second, result: .success("不应覆盖"))
        #expect(try reopened.next() == nil)
        #expect(try reopened.recent(accountID: "b").map(\.status) == [.unavailable])
        #expect(try reopened.recent(accountID: "a").map(\.topic) == ["可信数据空间"])
    }

    @Test func onlyNewAutomaticHardLinksPublishOriginalNames() throws {
        let fixture = try MultiAccountFixture()
        let historical = try fixture.incoming(0, "2026-11/历史凭证.pdf")
        let day = try #require(ISO8601DateFormatter().date(from: "2026-11-05T12:00:00Z"))
        try FileManager.default.setAttributes([.creationDate: day], ofItemAtPath: historical.path)
        let account = try fixture.add(0)
        let app = try ApplicationSession(database: fixture.repository.url,
            rootAuthorization: { DirectoryLease(url: $0.url) },
            sourceAuthorization: { DirectoryLease(url: $0.sourceURL) }, settleSeconds: 0)
        try app.store.enableHardLinks()
        try app.store.enableArchive()
        var emitted: [NewArchiveForTopics] = []
        app.didCreateArchive = { emitted.append($0) }
        let fresh = try fixture.incoming(0, "2026-11/可信数据空间_接入规范.pdf")
        app.wake()
        try app.scan()
        try app.scan()
        let entry = try #require(emitted.first)
        #expect(entry.accountID == account.id)
        #expect(entry.originalName == fresh.lastPathComponent)
        #expect(try readFileInfo(fixture.target(account, fresh.lastPathComponent).path)?.identity == readFileInfo(fresh.path)?.identity)

        let filter = HistoricalArchiveFilter(start: day, end: day, timeZone: .gmt)
        let preview = try app.previewHistoricalArchive(accountID: account.id, filter: filter)
        _ = try app.startHistoricalArchive(preview)
        app.wake()
        try app.scan()
        #expect(try app.snapshot().historicalArchive?.archived == 1)

        try FileManager.default.removeItem(at: fixture.target(account, fresh.lastPathComponent))
        let archive = ArchiveWorker(store: app.store, account: account, root: fixture.root, settle: 0, watch: false,
                                    didCreateArchive: { emitted.append($0) })
        try archive.scan(accept: true, index: ManagedRootIndex(root: fixture.root))
        _ = try archive.restore(entry.entityID)
        #expect(emitted == [entry])
    }

    @Test func acceptsOnlyAnExplicitBoundedTopicOrNoSuggestion() throws {
        #expect(try MagpieTopics.parse("可信数据空间\n", filename: "可信数据空间_接入规范.pdf") == "可信数据空间")
        #expect(try MagpieTopics.parse("NONE", filename: "会议纪要.docx") == nil)
        #expect(throws: MagpieTopicError.self) { try MagpieTopics.parse("另一个主题", filename: "会议纪要.docx") }
        #expect(throws: MagpieTopicError.self) { try MagpieTopics.parse("文件名：会议纪要", filename: "会议纪要.docx") }
        #expect(!MagpieTopicRoute(model: "openai/test-model", accountPin: "codex/test-account").isCodex)
        #expect(!MagpieTopicRoute(model: "codex/test-model", accountPin: "codex/test\naccount").isCodex)
    }

    @Test func otherNamesCanOnlyExplainAnExplicitUnambiguousAlias() throws {
        let context = ["园区改造（简称园改）-方案.docx"]
        #expect(try MagpieTopics.parse("园区改造", filename: "进度表-园改.pdf", relatedFilenames: context) == "园区改造")
        #expect(try MagpieTopics.parse("园区改造", filename: "会议纪要.docx", relatedFilenames: context) == nil)
        #expect(try MagpieTopics.parse("园区改造", filename: "园改-会议纪要.docx",
                                      relatedFilenames: context + ["园林改造（简称园改）-预算.xlsx"]) == nil)
    }

    @Test func batchMatchesExplicitIDsAndLeavesInvalidItemsForRetry() throws {
        let names = ["可信数据空间-方案.pdf", "会议纪要.docx", "政务数据共享-计划.docx", "园改-预算.pdf",
                     "个人信息保护-提纲.pdf", "说明.txt", "附件.pdf", "情况说明.docx"]
        let output = """
            [{"id":2,"topic":null},{"id":1,"topic":"可信数据空间"},
             {"id":3,"topic":"政务数据共享"},{"id":4,"topic":"可信数据空间"},
             {"id":3,"topic":null},{"id":6},{"id":7,"topic":true},
             {"id":8,"topic":"NONE"},{"id":-2,"topic":null},{"id":99,"topic":null},false]
            """
        #expect(try MagpieTopics.parseBatch(output, filenames: names) == [1: .topic("可信数据空间"), 2: .unknown])
        #expect(throws: MagpieTopicError.self) { try MagpieTopics.parseBatch("[{\"id\":1", filenames: names) }
    }
}
