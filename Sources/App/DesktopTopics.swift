import Foundation

struct DesktopTopicSnapshot {
    let settings: ArchiveTopicSettings?
    let accounts: [Account]
    let feedback: String?
}

struct DesktopOrganizationScope {
    let scope: ArchiveOrganizationScope
    let cached: [String: ArchiveTopicSuggestion]
    let route: MagpieTopicRoute?
}

struct DesktopOrganizationRules {
    let rules: [ArchiveOrganizationRule]
    let folders: [ArchiveOrganizationFolder]
    let route: MagpieTopicRoute?
}

/// Accessed only on the desktop worker queue.
final class DesktopTopics: @unchecked Sendable {
    typealias Classifier = @Sendable (String, MagpieTopicRoute) async throws -> String?
    private let queue: DispatchQueue
    private let database: URL
    private weak var session: ApplicationSession?
    private var store: TopicSuggestionStore?
    private var feedback: String?

    init(queue: DispatchQueue, database: URL, session: ApplicationSession) {
        self.queue = queue
        self.database = database
        self.session = session
        if FileManager.default.fileExists(atPath: database.path) {
            do { store = try TopicSuggestionStore(url: database) }
            catch { feedback = "暂时无法读取文件整理设置。" }
        }
    }

    func schedule(_ archive: NewArchiveForTopics) {
        do {
            guard let store, let rule = try matchedRule(for: archive, in: store) else { return }
            queue.async { [weak self] in self?.applyRule(rule, to: archive) }
        } catch { feedback = "暂时无法读取自动整理规则。" }
    }

    private func matchedRule(for archive: NewArchiveForTopics, in store: TopicSuggestionStore) throws -> ArchiveOrganizationRule? {
        let rules = try store.organizationRules(accountID: archive.accountID)
        return ArchiveOrganizationRule.uniqueMatch(in: rules, for: archive.originalName)
    }

    private func applyRule(_ rule: ArchiveOrganizationRule, to archive: NewArchiveForTopics) {
        do {
            guard let store, let session, try matchedRule(for: archive, in: store) == rule else { return }
            try session.withArchiveOrganizer(accountID: archive.accountID) { organizer in
                guard let file = try organizer.automaticCandidate(archive) else { return }
                _ = try organizer.move(ArchiveOrganizationMove(file: file, target: .existing(rule.folder)))
            }
        } catch {
            session?.requestArchiveReconciliation(accountID: archive.accountID)
            feedback = "有新归档未能移动，请核对规则的目标文件夹。"
        }
    }

    func snapshot(accounts: [Account]) -> DesktopTopicSnapshot {
        DesktopTopicSnapshot(settings: store?.settings, accounts: accounts, feedback: feedback)
    }

    private func writableStore() throws -> TopicSuggestionStore {
        if let store { return store }
        let opened = try TopicSuggestionStore(url: database)
        store = opened
        return opened
    }

    func configure(_ route: MagpieTopicRoute?, automaticallyOrganize: Bool) throws {
        try writableStore().configure(route, automaticallyOrganize: automaticallyOrganize)
        feedback = nil
    }

    func preview(accountID: String, includeSuggestions: Bool) throws -> DesktopOrganizationScope {
        guard let session else { throw SyncError.message("请等待同步服务启动。") }
        let scope = try session.withArchiveOrganizer(accountID: accountID) { try $0.scope() }
        let cached = includeSuggestions
            ? (try? store?.cached(accountID: accountID, names: Set(scope.files.map { $0.name }))) ?? [:]
            : [:]
        return DesktopOrganizationScope(scope: scope, cached: cached, route: store?.route)
    }

    func rules(accountID: String, includeFolders: Bool) throws -> DesktopOrganizationRules {
        guard let session else { throw SyncError.message("请等待同步服务启动。") }
        let folders = try includeFolders ? session.withArchiveOrganizer(accountID: accountID) { try $0.folders().filter { !$0.relative.isEmpty } } : []
        return DesktopOrganizationRules(rules: try store?.organizationRules(accountID: accountID) ?? [],
                                        folders: folders, route: store?.route)
    }

    func saveRule(_ rule: ArchiveOrganizationRule, validateFolder: Bool = true) throws {
        guard ArchiveOrganizationRule.validKeywords(rule.keywords), let session else {
            throw SyncError.message("请填写有效的文件名关键词。")
        }
        if validateFolder {
            try session.withArchiveOrganizer(accountID: rule.accountID) { try $0.validateDestination(rule.folder) }
        }
        try writableStore().saveOrganizationRule(rule)
        feedback = nil
    }

    func removeRule(id: String, accountID: String) throws {
        try store?.removeOrganizationRule(id: id, accountID: accountID)
        feedback = nil
    }

    func saveManual(accountID: String, suggestions: [(ArchiveOrganizationFile, ArchiveTopicSuggestion)]) throws {
        try store?.recordManual(accountID: accountID, suggestions: suggestions)
    }

    func apply(accountID: String, moves: [ArchiveOrganizationMove]) throws -> ArchiveOrganizationResult {
        guard let session else { throw SyncError.message("请等待同步服务启动。") }
        return try session.withArchiveOrganizer(accountID: accountID) { organizer in
            let result = organizer.organize(moves)
            if !result.issues.isEmpty || moves.contains(where: {
                if case .trash = $0.target { return true }
                return false
            }) {
                session.requestArchiveReconciliation(accountID: accountID)
            }
            return result
        }
    }
}
