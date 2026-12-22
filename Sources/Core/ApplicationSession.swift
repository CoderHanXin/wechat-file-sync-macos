import Foundation

enum ApplicationSyncStatus: Equatable {
    case waiting, idle, processing, paused, retrying, needsAttention, savingLocationUnavailable
}

struct ApplicationSnapshot: Equatable {
    let root: ManagedRoot?
    let canChooseRoot: Bool
    let accounts: [Account]
    let readOnly: [String: Bool]
    let recoverable: [String: [ContentEntity]]
    let message: String
    var restorableArchives: [String: [ContentEntity]] = [:]
    var unavailableSources: Set<String> = []
    var syncStatus: ApplicationSyncStatus = .waiting
    var accountIssues: [String: String] = [:]
    var historicalArchive: HistoricalBatchProgress? = nil
}

/// The desktop worker calls this on one serial queue; UI callbacks never use its connection.
final class ApplicationSession {
    static let databaseBusyMessage = "状态库暂被占用，稍后会自动重试。"

    let store: ContentRepository
    private let lock: ProcessLock
    private let rootAuthorization: (ManagedRoot) throws -> DirectoryLease
    private let sourceAuthorization: (Account) throws -> DirectoryLease
    private let intake: ReceiptIntake
    private let settleSeconds: TimeInterval
    private var lease: DirectoryLease?
    private var coordinator: ContentCoordinator?
    private var halted = false
    private var unavailableSources: Set<String> = []
    private var syncStatus: ApplicationSyncStatus = .waiting
    private var accountIssues: [String: String] = [:]
    private var historicalArchiveRunning = false
    private(set) var historicalContinuationReady = false
    private(set) var message = "尚未检查目录"
    var didCreateArchive: ((NewArchiveForTopics) -> Void)?

    init(database: URL, rootAuthorization: @escaping (ManagedRoot) throws -> DirectoryLease,
         sourceAuthorization: @escaping (Account) throws -> DirectoryLease, intake: ReceiptIntake = .weChat,
         settleSeconds: TimeInterval = 15) throws {
        try FileManager.default.createDirectory(at: database.deletingLastPathComponent(), withIntermediateDirectories: true)
        lock = try ProcessLock(url: database.deletingLastPathComponent().appendingPathComponent("sync.lock"))
        store = try ContentRepository(url: database)
        self.rootAuthorization = rootAuthorization; self.sourceAuthorization = sourceAuthorization
        self.intake = intake
        self.settleSeconds = settleSeconds
        if let batch = try store.historicalBatchProgress(), batch.state == .running {
            try store.setHistoricalBatchPaused(batch.id, paused: true)
        }
    }

    /// Called before the desktop timer is created, even for a paused account.
    func prepareHardLinks(confirm: (Int, Int) -> Bool) throws {
        guard try !store.hardLinks else { return }
        let accounts = try store.accounts.accounts()
        if !accounts.isEmpty {
            var legacy = 0, failed = 0
            for account in accounts where !account.removed {
                legacy += try store.sources(account.id).filter { $0.active && $0.status == .linked }.count
                failed += try store.issues(account.id).filter { $0.message.contains("硬链接") }.count
            }
            guard confirm(legacy, failed) else {
                throw SyncError.message("升级已取消，同步未启动。重新打开应用可以再次选择。")
            }
        }
        try store.enableHardLinks()
    }

    var due: Bool { !halted && (historicalArchiveRunning || (coordinator?.due ?? true)) }
    func wake() { coordinator?.wake() }

    func scan() throws {
        historicalContinuationReady = false
        guard !halted else { return }
        var failureStatus = ApplicationSyncStatus.needsAttention
        do {
            guard let root = try store.accounts.root() else { message = "先添加微信账号，再选择文件保存位置"; return }
            failureStatus = .savingLocationUnavailable
            if let lease {
                let directory = try canonicalDirectory(lease.url)
                guard try directory.path == canonicalDirectory(root.url).path,
                      try readFileInfo(directory.path)?.identity == root.identity else { throw SyncError.message("管理根目录授权不匹配") }
            } else {
                lease = try authorizedRootAccess(root)
            }
            failureStatus = .needsAttention
            let manager = AccountManager(repository: store.accounts)
            var setupErrors: [String] = []
            for setup in try store.accounts.pendingSetups() where !setup.account.removed {
                do {
                    let source = try sourceAuthorization(setup.account)
                    defer { withExtendedLifetime(source) {} }
                    try manager.recover(setup)
                } catch let error as SQLiteStoreError { throw error }
                catch let error as SyncError {
                    if case .persistence = error { throw error }
                    setupErrors.append("\(setup.account.name)：\(error)")
                } catch { setupErrors.append("\(setup.account.name)：\(error)") }
            }
            if coordinator == nil {
                coordinator = ContentCoordinator(store: store, intake: intake, settleSeconds: settleSeconds,
                    didCreateArchive: { [weak self] in self?.didCreateArchive?($0) }, authorize: sourceAuthorization)
            }
            let report = try coordinator!.scan()
            if historicalArchiveRunning { try advanceHistoricalArchive(after: report) }
            unavailableSources = Set(report.accounts.filter(\.sourceUnavailable).map(\.accountID))
            let accountMessages = report.accounts.map { result in
                var messages = result.error.map { [$0] } ?? []
                messages += (result.report?.issues ?? []).map { "\($0.relative)：\($0.message)" }
                return (result.accountID, messages)
            }
            accountIssues = Dictionary(uniqueKeysWithValues: accountMessages.compactMap { id, messages in
                messages.first.map { (id, $0) }
            })
            let errors = setupErrors + accountMessages.flatMap { $0.1 }
            if !errors.isEmpty {
                syncStatus = .needsAttention
                message = "需要处理：\(errors.prefix(3).joined(separator: "；"))"
            } else if report.accounts.isEmpty {
                syncStatus = .waiting
                message = "请添加微信账号"
            } else if report.accounts.allSatisfy(\.paused) {
                syncStatus = .paused
                message = "新文件同步已暂停，重新开启后会补同步。"
            } else if report.accounts.contains(where: { $0.report?.hasPendingIntake == true }) {
                syncStatus = .processing
                message = "已发现新文件，正在等待写入完成、校验或保存。"
            } else {
                syncStatus = .idle
                message = "已检查微信文件夹，当前没有待处理的新文件。"
            }
        } catch where isDatabaseBusy(error) {
            waitForDatabase()
            throw error
        } catch let error as SyncError {
            if case .persistence = error { halted = true; failureStatus = .needsAttention }
            resetScan(error.description, status: failureStatus)
            throw error
        } catch let error as SQLiteStoreError {
            halted = true; scanFailed("状态保存失败，已停止同步：\(error)")
            throw error
        } catch {
            resetScan(String(describing: error), status: failureStatus)
            throw error
        }
    }

    private func resetScan(_ reason: String, status: ApplicationSyncStatus) {
        coordinator = nil; lease = nil
        unavailableSources = []
        accountIssues = [:]
        syncStatus = status; message = reason
    }

    private func scanFailed(_ reason: String) {
        resetScan(reason, status: .needsAttention)
    }

    func waitForDatabase() {
        guard !halted else { return }
        resetScan(Self.databaseBusyMessage, status: .retrying)
    }

    func stopScanning(_ reason: String) {
        halted = true
        scanFailed(reason)
    }

    func change(_ action: (ContentRepository) throws -> Void) throws {
        // Release observation jobs before changing configuration; durable jobs remain in SQLite.
        coordinator = nil; lease = nil
        try action(store)
        halted = false
        unavailableSources = []
        accountIssues = [:]
        syncStatus = .waiting
        message = "设置已保存，等待下一次检查"
    }

    func setArchiveExclusions(_ rules: ArchiveExclusions) throws {
        try change { try $0.setArchiveExclusions(rules) }
    }

    func startHistoricalArchive(_ confirmed: HistoricalArchivePreview) throws -> String {
        guard !halted else { throw SyncError.message("同步状态需要检查，暂时无法开始补归档") }
        let id = try store.startHistoricalBatch(confirmed)
        historicalArchiveRunning = true
        return id
    }

    func pauseHistoricalArchive(_ id: String) throws {
        try store.setHistoricalBatchPaused(id, paused: true)
        historicalArchiveRunning = false
    }

    func resumeHistoricalArchive(_ id: String) throws {
        guard !halted else { throw SyncError.message("同步状态需要检查，暂时无法继续补归档") }
        try store.setHistoricalBatchPaused(id, paused: false)
        historicalArchiveRunning = true
    }

    private func advanceHistoricalArchive(after report: CoordinatorReport) throws {
        guard let batch = try store.historicalBatchProgress(), batch.state == .running, let coordinator else {
            historicalArchiveRunning = false
            return
        }
        let account = report.accounts.first { $0.accountID == batch.accountID }
        guard let worker = coordinator.archiveWorker(accountID: batch.accountID), account?.error == nil else {
            try store.setHistoricalBatchPaused(batch.id, paused: true, notice: account?.error ?? "请恢复管理此账号后继续补归档")
            historicalArchiveRunning = false
            return
        }
        // Normal intake and its stability window take priority across every account.
        guard !report.accounts.contains(where: { $0.report?.hasPendingIntake == true }) else { return }
        guard !coordinator.due else { return }
        guard let file = try store.nextHistoricalFile(batch.id) else {
            throw SyncError.persistence("历史补归档剩余文件与进度不一致")
        }
        let index = ManagedRootIndex(root: worker.root, enumerate: archiveInventory)
        // A single file per queue turn lets an already queued pause run before another file is picked up.
        do { try worker.advanceHistoricalFile(file, index: index) }
        catch let error as SyncError {
            if case .persistence = error { throw error }
            try store.setHistoricalBatchPaused(batch.id, paused: true, notice: error.description)
        }
        historicalArchiveRunning = try store.historicalBatchProgress()?.state == .running
        historicalContinuationReady = historicalArchiveRunning
    }

    func savedRootAccess() throws -> DirectoryLease {
        guard let root = try store.accounts.root() else { throw SyncError.message("请先选择文件保存位置") }
        return try authorizedRootAccess(root)
    }

    func archiveRestoreCandidates(accountID: String) throws -> [ContentEntity] {
        try withArchiveRestoreWorker(accountID: accountID) { try $0.restoreCandidates() }
    }

    func restoreArchives(_ selected: [ContentEntity], accountID: String) throws -> ArchiveWorker.RestoreResult {
        try withArchiveRestoreWorker(accountID: accountID) { try $0.restore(selected) }
    }

    private func withArchiveRestoreWorker<T>(accountID: String, _ action: (ArchiveWorker) throws -> T) throws -> T {
        let root = try savedRootAccess()
        let account = try store.accounts.account(accountID)
        guard !account.removed else { throw SyncError.message("请先恢复管理此账号") }
        let source = try sourceAuthorization(account)
        defer { withExtendedLifetime((root, source)) {} }
        let configured = try AccountManager(repository: store.accounts).validatedRoot()
        return try action(ArchiveWorker(store: store, account: account, root: configured.url, intake: intake, watch: false))
    }

    private func authorizedRootAccess(_ root: ManagedRoot) throws -> DirectoryLease {
        let access = try rootAuthorization(root)
        try AccountManager(repository: store.accounts).refreshAuthorizedRoot(access.url, previous: root)
        return access
    }

    func previewHistoricalArchive(accountID: String, filter: HistoricalArchiveFilter) throws -> HistoricalArchivePreview {
        let account = try store.accounts.account(accountID)
        guard !account.removed, let root = try store.accounts.root() else {
            throw SyncError.message("请先选择受管理的微信账号和保存位置")
        }
        let rootAccess = try rootAuthorization(root)
        defer { withExtendedLifetime(rootAccess) {} }
        let sourceAccess = try sourceAuthorization(account)
        defer { withExtendedLifetime(sourceAccess) {} }
        try root.validateAccess(to: rootAccess.url)
        guard try canonicalDirectory(sourceAccess.url).path == account.source,
              try readFileInfo(sourceAccess.url.path)?.identity == account.sourceIdentity else {
            throw SyncError.message("账号源授权不匹配")
        }
        // The normal scan may reconcile the authorized root. A preview only validates it.
        return try ArchiveWorker(store: store, account: account, root: root.url, intake: intake, watch: false)
            .previewHistory(filter)
    }

    func withArchiveOrganizer<T>(accountID: String, _ action: (ArchiveOrganizer) throws -> T) throws -> T {
        guard !halted, let root = try store.accounts.root() else {
            throw SyncError.message("请核对账号归档目录的授权")
        }
        let account = try store.accounts.account(accountID)
        let access = try rootAuthorization(root)
        defer { withExtendedLifetime(access) {} }
        let organizer = try ArchiveOrganizer(store: store, account: account, root: root, authorizedURL: access.url)
        return try action(organizer)
    }

    func requestArchiveReconciliation(accountID: String) {
        coordinator?.archiveWorker(accountID: accountID)?.events.rescan()
    }

    func snapshot() throws -> ApplicationSnapshot {
        let accounts = try store.accounts.accounts()
        var defaults: [String: Bool] = [:]
        var lost: [String: [ContentEntity]] = [:]
        var archives: [String: [ContentEntity]] = [:]
        let archiveOnly = try store.archiveOnly
        for account in accounts {
            if archiveOnly {
                archives[account.id] = try store.restorable(account.id)
                continue
            }
            defaults[account.id] = try store.readOnlyDefault(account.id)
            let sources = try store.sources(account.id)
            let entities = try store.entities(account.id)
            let surviving = Set(sources.filter { $0.active && $0.status == .linked && $0.hardLinked == true }.map(\.entityID))
            archives[account.id] = entities.filter { ($0.status == .missing || $0.status == .conflict) && surviving.contains($0.id) }
            lost[account.id] = entities.filter { entity in
                sources.contains { $0.entityID == entity.id && !$0.active && $0.endReason != .external && $0.endReason != .reused }
            }
        }
        return ApplicationSnapshot(root: try store.accounts.root(), canChooseRoot: try store.accounts.canChooseRoot(),
            accounts: accounts, readOnly: defaults, recoverable: lost, message: message,
            restorableArchives: archives, unavailableSources: unavailableSources, syncStatus: syncStatus, accountIssues: accountIssues,
            historicalArchive: try archiveOnly ? store.historicalBatchProgress() : nil)
    }
}
