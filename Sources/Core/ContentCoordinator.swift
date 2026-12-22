import Foundation

final class ContentCoordinator {
    let store: ContentRepository
    private let authorize: (Account) throws -> DirectoryLease
    private let intake: ReceiptIntake
    private let settleSeconds: TimeInterval
    private let acceptNewFiles: Bool?
    private let didCreateArchive: ((NewArchiveForTopics) -> Void)?
    private var workers: [String: ContentWorker] = [:]

    private var archives = [String:ArchiveWorker]()
    private var nextHealth = Date.distantPast
    var due: Bool { Date() >= nextHealth || archives.values.contains { $0.due } }
    func wake() {
        nextHealth = .distantPast
        for worker in archives.values { worker.events.rescan() }
    }

    func archiveWorker(accountID: String) -> ArchiveWorker? { archives[accountID] }

    init(store: ContentRepository, intake: ReceiptIntake = .weChat, settleSeconds: TimeInterval = 15, acceptNewFiles: Bool? = nil,
         didCreateArchive: ((NewArchiveForTopics) -> Void)? = nil,
         authorize: @escaping (Account) throws -> DirectoryLease) {
        self.intake = intake
        self.store = store; self.settleSeconds = settleSeconds
        self.acceptNewFiles = acceptNewFiles; self.authorize = authorize
        self.didCreateArchive = didCreateArchive
    }

    func scan() throws -> CoordinatorReport {
        let root = try AccountManager(repository: store.accounts).validatedRoot()
        let accounts = try store.accounts.accounts().filter { !$0.removed }
        workers = workers.filter { id, _ in accounts.contains { $0.id == id } }
        let current = try store.archiveOnly
        archives = archives.filter { id, worker in accounts.contains { $0.id == id && worker.account == $0 } }
        nextHealth = current ? Date().addingTimeInterval(60) : .distantPast
        let index = current ? ManagedRootIndex(root:root.url,enumerate:archiveInventory) : ManagedRootIndex(root:root.url)
        var result = CoordinatorReport()
        for account in accounts {
            var sourceValidated = false
            do {
                let lease = try authorize(account)
                defer { withExtendedLifetime(lease) {} }
                guard try canonicalDirectory(lease.url).path == canonicalDirectory(account.sourceURL).path,
                      try readFileInfo(lease.url.path)?.identity == account.sourceIdentity else { throw SyncError.message("账号源授权不匹配") }
                sourceValidated = true
                if current {
                    if archives[account.id] == nil {
                        archives[account.id] = ArchiveWorker(store:store, account:account, root:root.url,
                            intake:intake, settle:settleSeconds, lease:lease, didCreateArchive:didCreateArchive)
                    }
                    let worker = archives[account.id]!
                    try worker.scan(accept:acceptNewFiles ?? account.intakeEnabled,index:index)
                    result.accounts.append(AccountScanResult(accountID: account.id, paused: !account.intakeEnabled, report: worker.report, error:nil))
                    continue
                }
                #if ARCHIVE_ONLY
                throw SyncError.persistence("请先升级归档数据库")
                #else
                if workers[account.id] == nil { workers[account.id] = ContentWorker(store: store, accountID: account.id, intake: intake, settleSeconds: settleSeconds) }
                try workers[account.id]?.scan(index: index, acceptNewFiles: acceptNewFiles, lease: lease)
                result.accounts.append(AccountScanResult(accountID: account.id, paused: !account.intakeEnabled, report: workers[account.id]?.report, error: nil))
                #endif
            } catch let error as SQLiteStoreError { throw SyncError.persistenceFailure(error) }
            catch let error as SyncError {
                if case .persistence = error { throw error }
                archives.removeValue(forKey: account.id)
                workers.removeValue(forKey: account.id)
                result.accounts.append(AccountScanResult(accountID: account.id, paused: !account.intakeEnabled, report: nil, error: error.description, sourceUnavailable: !sourceValidated))
            } catch {
                archives.removeValue(forKey: account.id)
                workers.removeValue(forKey: account.id)
                result.accounts.append(AccountScanResult(accountID: account.id, paused: !account.intakeEnabled, report: nil, error: String(describing: error), sourceUnavailable: !sourceValidated))
            }
        }
        result.managedRootEnumerations = index.enumerations
        return result
    }
}
