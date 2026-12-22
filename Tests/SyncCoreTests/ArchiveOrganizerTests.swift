import Darwin
import Foundation
import Testing

@testable import SyncCore

private struct OrganizationFixture {
    let files: MultiAccountFixture
    let account: Account
    let other: Account
    let session: ApplicationSession
    let folder: URL

    init() throws {
        files = try MultiAccountFixture()
        account = try files.add(0)
        other = try files.add(1)
        folder = files.target(account).deletingLastPathComponent()
        session = try ApplicationSession(database: files.repository.url,
            rootAuthorization: { DirectoryLease(url: $0.url) },
            sourceAuthorization: { DirectoryLease(url: $0.sourceURL) }, settleSeconds: 0)
        try session.store.enableHardLinks()
        try session.store.enableArchive()
    }

    func sync() throws {
        session.wake()
        try session.scan()
        try session.scan()
    }

    func subfolder(_ relative: String) throws -> URL {
        let folder = folder.appendingPathComponent(relative, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    func scope(includeSubfolders: Bool = false, keyword: String = "") throws -> ArchiveOrganizationScope {
        try session.withArchiveOrganizer(accountID: account.id) {
            let scope = try $0.scope()
            return ArchiveOrganizationScope(files: scope.filteredFiles(includeSubfolders: includeSubfolders, keyword: keyword),
                                            folders: scope.folders)
        }
    }

    func organize(_ moves: [ArchiveOrganizationMove]) throws -> ArchiveOrganizationResult {
        try session.withArchiveOrganizer(accountID: account.id) { $0.organize(moves) }
    }
}

struct ArchiveOrganizerTests {
    @Test func trashMovesOnlyVerifiedArchiveAndKeepsItMissingUntilRestored() throws {
        let f = try OrganizationFixture()
        let original = try f.files.incoming(0, "2026-11/选中的归档.pdf")
        let untouched = try f.files.incoming(0, "2026-11/另一个归档.pdf")
        let originalInfo = try #require(try readFileInfo(original.path))
        try f.sync()
        let selected = try #require(f.scope(keyword: original.lastPathComponent).files.first)
        let request = ArchiveOrganizationMove(file: selected, target: .trash)
        let entry = f.files.target(f.account, original.lastPathComponent)
        let simulatedTrash = f.files.temporary.appendingPathComponent("废纸篓样本.pdf")

        try f.session.withArchiveOrganizer(accountID: f.account.id) { organizer -> Void in
            #expect(throws: SyncError.self) {
                try organizer.move(request) { _ in throw SyncError.message("无法访问废纸篓") }
            }
            #expect(try readFileInfo(entry.path) == originalInfo)
            let moved = try organizer.move(request) { url in
                #expect(url.path == entry.path)
                try FileManager.default.moveItem(at: url, to: simulatedTrash)
            }
            #expect(moved)
        }
        f.session.requestArchiveReconciliation(accountID: f.account.id)
        try f.sync()
        #expect(try readFileInfo(original.path) == originalInfo)
        #expect(try readFileInfo(simulatedTrash.path) == originalInfo)
        #expect(try readFileInfo(entry.path) == nil)
        #expect(try readFileInfo(f.files.target(f.account, untouched.lastPathComponent).path)?.identity == readFileInfo(untouched.path)?.identity)
        #expect(try f.session.store.entities(f.account.id).first { $0.id == selected.entityID }?.status == .missing)
        #expect(try f.session.store.sources(f.account.id).contains { $0.entityID == selected.entityID && $0.active })

        try Data("replacement".utf8).write(to: entry)
        try f.session.withArchiveOrganizer(accountID: f.account.id) { organizer -> Void in
            #expect(throws: SyncError.self) {
                try organizer.move(request) { _ in Issue.record("同名替换文件不得进入废纸篓") }
            }
        }
        #expect(try Data(contentsOf: entry) == Data("replacement".utf8))
        #expect(try readFileInfo(simulatedTrash.path) == originalInfo)
    }

    @Test func listsFreshFoldersAndCreatesOnlyInVerifiedAccountDirectories() throws {
        let f = try OrganizationFixture()
        let original = try f.files.incoming(0, "2026-11/会议纪要.pdf")
        try f.sync()
        let otherFolder = f.files.target(f.other).deletingLastPathComponent()
        try f.session.withArchiveOrganizer(accountID: f.account.id) { organizer in
            let oldScope = try organizer.scope()
            let available = try f.subfolder("Finder 新建")
            let alias = f.folder.appendingPathComponent("其他账号入口")
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: otherFolder)
            let folders = try organizer.folders()
            #expect(folders.map(\.relative) == ["", "Finder 新建"])
            #expect(oldScope.folders.map(\.relative) == [""])
            let root = try #require(folders.first)
            let parent = try #require(folders.last)
            let top = try organizer.createFolder(named: "业务资料", in: root)
            let child = try organizer.createFolder(named: "会议纪要", in: parent)
            #expect(top.relative == "业务资料")
            #expect(child.relative == "Finder 新建/会议纪要")
            #expect(try organizer.folders().contains(child))
            #expect(throws: SyncError.self) { try organizer.createFolder(named: "会议纪要", in: parent) }
            #expect(throws: SyncError.self) { try organizer.createFolder(named: original.lastPathComponent, in: root) }
            #expect(throws: SyncError.self) { try organizer.createFolder(named: "../越界", in: root) }
            let outside = ArchiveOrganizationFolder(relative: "其他账号入口", identity: try #require(readFileInfo(otherFolder.path)?.identity))
            #expect(throws: SyncError.self) { try organizer.createFolder(named: "越界", in: outside) }
            #expect(try readFileInfo(otherFolder.appendingPathComponent("越界").path) == nil)
            try FileManager.default.moveItem(at: available, to: f.folder.appendingPathComponent("Finder 改名"))
            _ = try f.subfolder("Finder 新建")
            #expect(throws: SyncError.self) { try organizer.createFolder(named: "目标变化", in: parent) }
            #expect(try readFileInfo(available.appendingPathComponent("目标变化").path) == nil)
            #expect(try organizer.scope().files == oldScope.files)
            #expect(try readFileInfo(f.folder.appendingPathComponent(original.lastPathComponent).path)?.identity
                == readFileInfo(original.path)?.identity)
        }
    }

    @Test func findsCurrentNameAndOffersEmptyFinderFoldersWithinOneAccount() throws {
        let f = try OrganizationFixture()
        let one = try f.files.incoming(0, "2026-11/会议纪要.pdf")
        let two = try f.files.incoming(0, "2026-11/数据空间旧名.pdf")
        try f.files.incoming(1, "2026-11/另一个账号.pdf")
        try f.sync()
        let existing = try f.subfolder("Finder 创建/资料")
        let destination = try f.subfolder("Finder 创建/空目录")
        let actual = existing.appendingPathComponent("数据空间新名.pdf")
        try FileManager.default.moveItem(at: f.files.target(f.account, two.lastPathComponent), to: actual)
        try Data("manual content".utf8).write(to: f.folder.appendingPathComponent("非微信归档.pdf"))

        let top = try f.scope()
        #expect(top.files.map(\.name) == [one.lastPathComponent])
        #expect(top.folders.map(\.relative).contains("Finder 创建/空目录"))
        let nested = try f.scope(includeSubfolders: true, keyword: "空间新名")
        let selected = try #require(nested.files.first)
        #expect(nested.files.count == 1)
        #expect(selected.relative == "Finder 创建/资料/数据空间新名.pdf")
        let target = try #require(nested.folders.first { $0.relative == "Finder 创建/空目录" })
        let previous = try readFileInfo(two.path)
        let originalSources = try f.session.store.sources(f.account.id)
        let result = try f.organize([ArchiveOrganizationMove(file: selected, target: .existing(target))])
        #expect(result.moved == 1 && result.issues.isEmpty)
        #expect(try readFileInfo(actual.path) == nil)
        #expect(try readFileInfo(destination.appendingPathComponent(selected.name).path) == previous)
        #expect(try readFileInfo(two.path) == previous)
        #expect(try f.session.store.sources(f.account.id) == originalSources)
        #expect(try f.session.store.entities(f.account.id).first { $0.id == selected.entityID }?.relative ==
            f.account.archiveRelative + "/Finder 创建/空目录/数据空间新名.pdf")
    }

    @Test func automaticCandidateReusesTopFolderAndSkipsAChangedEntry() throws {
        let f = try OrganizationFixture()
        let folder = try f.subfolder("可信数据空间")
        let file = try f.files.incoming(0, "2026-11/可信数据空间-方案.pdf")
        let other = try f.files.incoming(0, "2026-11/可信数据空间-纪要.pdf")
        var jobs: [NewArchiveForTopics] = []
        f.session.didCreateArchive = { jobs.append($0) }
        try f.sync()
        try Data("existing".utf8).write(to: folder.appendingPathComponent(file.lastPathComponent))
        let changed = try f.subfolder("用户选的目录")
        try FileManager.default.moveItem(at: f.files.target(f.account, other.lastPathComponent),
                                         to: changed.appendingPathComponent(other.lastPathComponent))
        try f.session.withArchiveOrganizer(accountID: f.account.id) { organizer in
            let job = try #require(jobs.first { $0.originalName == file.lastPathComponent })
            let laterMoved = try #require(jobs.first { $0.originalName == other.lastPathComponent })
            let candidate = try #require(try organizer.automaticCandidate(job))
            #expect(try organizer.automaticCandidate(laterMoved) == nil)
            #expect(try organizer.move(ArchiveOrganizationMove(file: candidate, target: .topic("可信数据空间"))))
        }
        #expect(try String(contentsOf: folder.appendingPathComponent(file.lastPathComponent), encoding: .utf8) == "existing")
        let renamed = folder.appendingPathComponent("可信数据空间-方案 (微信 2).pdf")
        #expect(try readFileInfo(renamed.path)?.identity == readFileInfo(file.path)?.identity)
        #expect(try readFileInfo(changed.appendingPathComponent(other.lastPathComponent).path)?.identity == readFileInfo(other.path)?.identity)
    }

    @Test func refusesStaleFilesRedirectedFoldersAndCrossAccountTargets() throws {
        let f = try OrganizationFixture()
        let original = try f.files.incoming(0, "2026-11/sample.pdf")
        try f.sync()
        let inner = try f.subfolder("资料")
        let initial = try f.scope()
        let file = try #require(initial.files.first)
        let target = try #require(initial.folders.first { $0.relative == "资料" })
        let otherFolder = f.files.target(f.other).deletingLastPathComponent()
        try FileManager.default.moveItem(at: inner, to: f.folder.appendingPathComponent("原资料"))
        try FileManager.default.createSymbolicLink(at: inner, withDestinationURL: otherFolder)
        let outside = ArchiveOrganizationFolder(relative: "../" + otherFolder.lastPathComponent,
                                                identity: try #require(try readFileInfo(otherFolder.path)).identity)
        let invalid = try f.organize([ArchiveOrganizationMove(file: file, target: .existing(target)),
                                      ArchiveOrganizationMove(file: file, target: .existing(outside)),
                                      ArchiveOrganizationMove(file: file, target: .topic("../资料"))])
        #expect(invalid.moved == 0 && invalid.issues.count == 3)
        let oldName = f.files.target(f.account, original.lastPathComponent)
        try FileManager.default.removeItem(at: oldName)
        try Data("replacement".utf8).write(to: oldName)
        let replacement = try f.organize([ArchiveOrganizationMove(file: file, target: .topic("新主题"))])
        #expect(replacement.moved == 0 && replacement.issues.count == 1)
        #expect(try readFileInfo(f.folder.appendingPathComponent("新主题").path) == nil)
        #expect(try String(contentsOf: original, encoding: .utf8) == "original")
        #expect(try FileManager.default.contentsOfDirectory(atPath: otherFolder.path).isEmpty)
    }

    @Test func scanReconcilesACompletedMoveAfterThePathWriteFails() throws {
        let f = try OrganizationFixture()
        let source = try f.files.incoming(0, "2026-11/sample.pdf")
        try f.sync()
        let file = try #require(try f.scope().files.first)
        let before = try readFileInfo(source.path)
        try f.session.store.accounts.execute("""
            CREATE TRIGGER fixture_fail_path BEFORE UPDATE OF relative ON entities
            WHEN NEW.relative != OLD.relative
            BEGIN SELECT RAISE(FAIL, 'simulated path write failure'); END
            """)
        let outcome = try f.organize([ArchiveOrganizationMove(file: file, target: .topic("主题"))])
        #expect(outcome.issues.count == 1)
        let destination = f.folder.appendingPathComponent("主题/sample.pdf")
        #expect(try readFileInfo(destination.path) == before)
        #expect(try f.session.store.entities(f.account.id).first?.relative == f.account.archiveRelative + "/sample.pdf")
        try f.session.store.accounts.execute("DROP TRIGGER fixture_fail_path")
        try f.sync()
        #expect(try f.session.store.entities(f.account.id).first?.relative == f.account.archiveRelative + "/主题/sample.pdf")
        #expect(try readFileInfo(source.path) == before)
    }
}
