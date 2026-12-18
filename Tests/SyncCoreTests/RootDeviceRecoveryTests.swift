import Foundation
import Testing
@testable import SyncCore

struct RootDeviceRecoveryTests {
    private func changeRecordedDevice(_ repository: AccountRepository, legacy: Bool = false) throws -> ManagedRoot {
        let root = try #require(try repository.root())
        let old = root.identity
        let changed = Identity(device: old.device + 100, inode: old.inode,
                               birthSeconds: old.birthSeconds, birthNanoseconds: old.birthNanoseconds)
        try repository.rebindRootDevice(from: root, to: ManagedRoot(id: root.id, path: root.path,
            identity: changed, bookmark: root.bookmark, volumeUUID: root.volumeUUID))
        if legacy {
            try repository.execute("UPDATE managed_roots SET identity=CAST(json_remove(CAST(identity AS TEXT),'$.volumeUUID') AS BLOB)")
        }
        return try #require(try repository.root())
    }

    @Test func legacyRootCanBeReauthorizedThenKeepFollowingAnExistingLink() throws {
        let f = try ContentFixture()
        let source = try f.sync("archived.txt", "keep me")
        let target = try #require(linkTarget(source.path))
        let moved = f.files.root.appendingPathComponent("renamed.txt")
        try FileManager.default.moveItem(atPath: target, toPath: moved.path)
        let repo = f.store.accounts
        let original = try #require(try repo.root())
        let stale = try changeRecordedDevice(repo, legacy: true)
        #expect(try repo.account(f.a.id).archiveIdentity?.device == stale.identity.device)
        #expect(try f.store.entities(f.a.id).first?.identity.device == stale.identity.device)
        #expect(try f.store.sources(f.a.id).first?.receivedIdentity.device == stale.identity.device)
        let session = try ApplicationSession(database: repo.url, rootAuthorization: { DirectoryLease(url: $0.url) },
            sourceAuthorization: { DirectoryLease(url: $0.sourceURL) }, settleSeconds: 0)
        #expect(throws: (any Error).self) { try session.scan() }
        #expect(try session.snapshot().syncStatus == .savingLocationUnavailable)
        #expect(try repo.root() == stale)

        let bookmark = Data("refreshed root bookmark".utf8)
        try session.change { try AccountManager(repository: $0.accounts).configureRoot(f.files.root, bookmark: bookmark) }
        #expect(try repo.root()?.identity == original.identity)
        #expect(try repo.root()?.volumeUUID == original.volumeUUID)
        #expect(try repo.root()?.bookmark == bookmark)
        #expect(try repo.account(f.a.id) == f.a)
        try session.scan()
        #expect(try session.snapshot().syncStatus == .idle)
        #expect(linkTarget(source.path) == moved.path)
        #expect(try String(contentsOf: source, encoding: .utf8) == "keep me")
        let newFile = try f.files.incoming(0, "new.txt", text: "new reception")
        try session.scan()
        try session.scan()
        #expect(linkTarget(newFile.path) != nil)
    }

    @Test func bookmarkedVolumeCanRecoverAutomaticallyAndRejectsAnotherVolume() throws {
        let f = try ContentFixture()
        let repo = f.store.accounts
        let original = try #require(try repo.root())
        let stale = try changeRecordedDevice(repo)
        let session = try ApplicationSession(database: repo.url, rootAuthorization: { DirectoryLease(url: $0.url) },
            sourceAuthorization: { DirectoryLease(url: $0.sourceURL) }, settleSeconds: 0)
        try session.scan()
        #expect(try session.snapshot().syncStatus == .idle)
        #expect(try repo.root() == original)

        let differentVolume = UUID()
        try repo.execute("""
            UPDATE managed_roots SET identity=CAST(json_set(CAST(identity AS TEXT),
                '$.device', ?, '$.volumeUUID', ?) AS BLOB)
            """, [.integer(Int64(stale.identity.device)), .text(differentVolume.uuidString)])
        let manager = AccountManager(repository: repo)
        #expect(throws: (any Error).self) { try manager.configureRoot(f.files.root, bookmark: Data("new".utf8)) }
        #expect(try repo.root()?.volumeUUID == differentVolume)
        #expect(try repo.root()?.identity == stale.identity)
    }

    @Test func failedDeviceRefreshRollsBackAccountsAndInFlightRecords() throws {
        let f = try ContentFixture()
        let source = try f.sync("archived.txt")
        let repo = f.store.accounts
        let entity = try #require(try f.store.entities(f.a.id).first)
        let info = try #require(entity.info)
        let operation = ContentOperation(id: UUID().uuidString, accountID: f.a.id, entityID: entity.id,
            sourceID: nil, kind: .permission, temporary: temporaryPrefix + "permission", expected: info,
            digest: nil, protect: false, installedIdentity: entity.identity)
        try f.store.put(operation)
        let stateStore = AccountStateStore(repository: repo, accountID: f.a.id)
        var state = try stateStore.load()
        state.baseline["existing.txt"] = info.identity
        state.transfers["legacy.txt"] = Transfer(destination: entity.relative, temporary: temporaryPrefix + "legacy",
            identity: entity.identity, phase: .planned, observedInfo: info)
        try stateStore.save(state)
        let pending = AccountSetup(account: f.b, baseline: ["month/file \"1\".txt": info.identity],
            temporaryRelative: temporaryPrefix + "archive", directoryIdentity: f.b.archiveIdentity)
        try repo.reserve(pending)

        let stale = try changeRecordedDevice(repo, legacy: true)
        let before = try repo.loadState(f.a.id)
        let pendingBefore = try repo.pendingSetups()
        let operationsBefore = try f.store.operations(f.a.id)
        #expect(before.sourceIdentity.device == stale.identity.device)
        #expect(before.baseline["existing.txt"]?.device == stale.identity.device)
        #expect(before.transfers["legacy.txt"]?.identity.device == stale.identity.device)
        #expect(before.transfers["legacy.txt"]?.observedInfo?.identity.device == stale.identity.device)
        #expect(pendingBefore.first?.directoryIdentity?.device == stale.identity.device)
        #expect(pendingBefore.first?.baseline.values.first?.device == stale.identity.device)
        #expect(operationsBefore.first?.expected?.identity.device == stale.identity.device)
        #expect(operationsBefore.first?.installedIdentity?.device == stale.identity.device)
        try repo.execute("""
            CREATE TRIGGER abort_device_refresh BEFORE UPDATE ON managed_roots
            BEGIN SELECT RAISE(ABORT, 'device refresh rollback'); END
            """)
        let manager = AccountManager(repository: repo)
        let fresh = Data("new bookmark".utf8)
        #expect(throws: (any Error).self) { try manager.configureRoot(f.files.root, bookmark: fresh) }
        #expect(try repo.root() == stale)
        #expect(try repo.loadState(f.a.id) == before)
        #expect(try repo.pendingSetups() == pendingBefore)
        #expect(try f.store.operations(f.a.id) == operationsBefore)

        try repo.execute("DROP TRIGGER abort_device_refresh")
        try manager.configureRoot(f.files.root, bookmark: fresh)
        #expect(try repo.loadState(f.a.id) == state)
        #expect(try repo.pendingSetups() == [pending])
        #expect(try f.store.operations(f.a.id) == [operation])
        #expect(try f.store.entities(f.a.id) == [entity])
        #expect(linkTarget(source.path) != nil)
    }
}
