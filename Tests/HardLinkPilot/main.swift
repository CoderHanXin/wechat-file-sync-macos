import AppKit
import Darwin

// This executable has no desktop, configuration or production database entry point.
let cli = CommandLine.arguments.contains("--self-test")
func finish(_ ok: Bool, _ detail: String) -> Never {
    print(detail)
    if !cli {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        app.finishLaunching()
        app.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = ok ? "硬链接隔离测试通过" : "硬链接隔离测试未通过"
        alert.informativeText = detail + "\n仅使用临时样本，未接入微信和正式同步记录。"
        alert.runModal()
    }
    exit(ok ? 0 : 1)
}
do {
    guard Bundle.main.bundleIdentifier == "local.hxl.HardLinkSyncPilot",
          NSHomeDirectory().hasSuffix("/Containers/local.hxl.HardLinkSyncPilot/Data") else {
        throw SyncError.message("需要在独立应用沙盒内运行")
    }
    print("Isolated container \(NSHomeDirectory())")
    let summary = try hardLinkSelfTest(history: 134, aliases: 5, groups: Array(repeating: 2, count: 43) + [3,4])
    finish(true,summary)
} catch { finish(false,String(describing: error)) }
