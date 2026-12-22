import Foundation
import AppKit

let app = NSApplication.shared
app.finishLaunching()
do {
    let arguments = Array(CommandLine.arguments.dropFirst())
    let modes = ["--manual", "--manual-organization-smoke", "--manual-settings", "--manual-smoke", "--capture", "--historical"]
    guard arguments.count == 1 || (arguments.count == 2 && modes.contains(arguments[1])) else {
        throw SyncError.message("需要输出路径，可选 --manual、--manual-settings、--capture 或 --historical")
    }
    let output = URL(fileURLWithPath: arguments[0])
    if arguments.last == "--historical" {
        guard #available(macOS 14.4, *) else { throw SyncError.message("历史补归档窗口截图需要 macOS 14.4 或更高版本") }
        try desktopHistoricalArchiveTest(output: output)
    } else if arguments.last == "--manual" || arguments.last == "--manual-organization-smoke" {
        try desktopOrganizationPreview(autoClose: arguments.last == "--manual-organization-smoke")
    } else {
        try desktopPreviewTest(output: output, manual: arguments.last == "--manual-settings" || arguments.last == "--manual-smoke",
                               autoClose: arguments.last == "--manual-smoke", captureRequested: arguments.last == "--capture")
    }
} catch {
    fputs("界面隔离测试失败：\(error)\n", stderr)
    exit(1)
}
