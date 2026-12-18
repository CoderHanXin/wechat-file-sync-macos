import Foundation
import Darwin

do {
    let command = try Command.parse(Array(CommandLine.arguments.dropFirst()))
    switch command {
    case .help: print(commandHelp)
    case .selfTest: try selfTest()
    case .application: runDesktop()
    case .previewRollback, .rollbackV5:
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("WeChatFileSync", isDirectory: true)
        try rollbackV5(database: support.appendingPathComponent("state.sqlite"), preview: command.readOnly)
    case .checkStopped: try checkApplicationStopped()
    case .disableLogin: try disableApplicationLogin()
    default:
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("WeChatFileSync", isDirectory: true)
        let lock: ProcessLock?
        let content: ContentRepository
        if command.readOnly {
            lock = nil
            content = try ContentRepository(url: support.appendingPathComponent("state.sqlite"), readOnly: true)
        } else {
            try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
            lock = try ProcessLock(url: support.appendingPathComponent("sync.lock"))
            content = try ContentRepository(url: support.appendingPathComponent("state.sqlite"))
            if try !content.archiveOnly {
                guard try content.accounts.accounts().isEmpty else { throw SyncError.message("请先在设置中确认升级到 0.8.0") }
                try content.enableArchive()
            }
        }
        defer { withExtendedLifetime(lock) {} }
        switch command {
        case .background: try runBackground(content: content)
        case .listAccounts: try listAccounts(content.accounts)
        case .check: try checkAccounts(content.accounts, diagnose: false)
        case .diagnose: try checkAccounts(content.accounts, diagnose: true)
        case .listFileIssues, .recoverOperations: try runContentCommand(command, store: content)
        default: try runConfiguration(command, repository: content.accounts)
        }
    }
} catch {
    fputs("微信下载同步失败：\(error)\n", stderr)
    exit(1)
}
