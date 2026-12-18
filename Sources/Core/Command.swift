import Foundation

enum Command: Equatable {
    case application, background, checkStopped, disableLogin, help, selfTest, check, diagnose, listAccounts, configure
    case addAccount(String?), pauseAccount(String), resumeAccount(String), renameAccount(String, String)
    case removeAccount(String), restoreAccount(String), reauthorizeAccount(String), reauthorizeRoot, recoverAccounts
    case previewRollback, rollbackV5
    case listFileIssues(String?), recoverOperations(String?)

    var readOnly: Bool {
        switch self { case .help, .selfTest, .diagnose, .previewRollback, .check, .listAccounts, .listFileIssues: return true; default: return false }
    }

    static func parse(_ arguments: [String]) throws -> Command {
        switch arguments {
        case []: return .application
        case ["--preview-rollback"]: return .previewRollback
        case ["--rollback-v5"]: return .rollbackV5
        case ["--background"]: return .background
        case ["--check-stopped"]: return .checkStopped
        case ["--disable-login-item"]: return .disableLogin
        case ["--help"], ["-h"]: return .help
        case ["--self-test"]: return .selfTest
        case ["--check"]: return .check
        case ["--diagnose"]: return .diagnose
        case ["--list-accounts"]: return .listAccounts
        case ["--configure"]: return .configure
        case ["--add-account"]: return .addAccount(nil)
        case ["--reauthorize-root"]: return .reauthorizeRoot
        case ["--recover-accounts"]: return .recoverAccounts
        case ["--list-file-issues"]: return .listFileIssues(nil)
        case ["--recover-operations"]: return .recoverOperations(nil)
        default: break
        }
        if arguments.count == 2, !arguments[1].isEmpty, !arguments[1].hasPrefix("--") {
            let id = arguments[1]
            switch arguments[0] {
            case "--pause-account": return .pauseAccount(id)
            case "--resume-account": return .resumeAccount(id)
            case "--remove-account": return .removeAccount(id)
            case "--restore-account": return .restoreAccount(id)
            case "--reauthorize-account": return .reauthorizeAccount(id)
            case "--list-file-issues": return .listFileIssues(id)
            case "--recover-operations": return .recoverOperations(id)
            default: break
            }
        }
        if arguments.count == 3, arguments[0] == "--add-account", arguments[1] == "--name", !arguments[2].isEmpty {
            return .addAccount(arguments[2])
        }
        if arguments.count == 4, arguments[0] == "--rename-account", arguments[2] == "--name", !arguments[1].isEmpty, !arguments[3].isEmpty {
            return .renameAccount(arguments[1], arguments[3])
        }
        throw SyncError.message("命令或参数无效；使用 --help 查看用法")
    }
}

let commandHelp = """
微信文件同步
  无参数                             启动菜单栏与设置窗口
  --background                      仅运行命令行同步（诊断用途）
  --configure                        首次配置管理根目录并添加账号
  --add-account [--name 备注]          添加微信账号（弹窗授权）
  --list-accounts                    只读列出账号和未完成配置
  --pause-account ID                 仅暂停该账号的新文件同步
  --resume-account ID                恢复新文件同步，补同步暂停期间的新文件
  --rename-account ID --name 备注     修改备注，归档文件夹不改名
  --remove-account ID                移除管理及当前授权，保留文件、链接和记录
  --restore-account ID               显式恢复原账号并重新授权
  --reauthorize-account ID           重新授权原账号目录
  --reauthorize-root                 重新授权原管理根目录
  --recover-accounts                 恢复未完成的账号配置
  --list-file-issues [ID]             只读列出内容、来源及未完成操作状态
  --preview-rollback                 核对 v6 回退条件与备份
  --rollback-v5                   仅回退数据库至 v5，保留当前文件
  --recover-operations [ID]           仅恢复记录中的操作，不接纳新文件
  --check-stopped                    安装辅助：确认应用与同步写入已停止
  --disable-login-item               卸载辅助：停止后注销登录启动
  --check                            只读检查授权及账号目录
  --diagnose                         只读核对授权与磁盘卷
  --self-test                        仅使用临时样本自检

CLI 写入命令前须先退出菜单栏应用或停止后台；设置窗口会按顺序保存配置。
"""
