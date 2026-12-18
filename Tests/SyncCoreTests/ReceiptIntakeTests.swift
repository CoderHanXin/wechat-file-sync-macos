import Darwin
import Foundation
import Testing
@testable import SyncCore

struct ReceiptIntakeTests {
    private func mark(_ url: URL, _ agent: String) throws {
        let data = Data("0083;6b1bad05;\(agent);".utf8)
        try systemCall(data.withUnsafeBytes {
            setxattr(url.path, "com.apple.quarantine", $0.baseAddress, data.count, 0, XATTR_NOFOLLOW)
        }, "设置模拟来源")
    }

    @Test func monthlyReceiptsOnly() throws {
        let f = try ContentFixture()
        try f.store.enableHardLinks()
        let accepted = ["2026-11/文件集.zip", "2026-01/no-marker.docx", "2026-12/empty-agent.pdf"]
        let rejected = ["2026-11/local.docx","2026-11/another.pdf","2026-11/文件集/file.pdf",
                        "2026-11/文件集/附件/a.docx","2026-11/received/f.pdf","root.zip",
                        "2026-00/a","2026-13/b","2026-1/c","other/d","202A-10/e"]
        let agents = ["WeChat",nil,"","Keka","OtherApp","Keka",nil,"WeChat"]
        var untouched = [URL: FileInfo]()
        for (index, name) in (accepted + rejected).enumerated() {
            let url = try f.files.incoming(0, name, text: name)
            if index < agents.count, let agent = agents[index] { try mark(url, agent) }
            if rejected.contains(name) { untouched[url] = try OpenedContent(url).info }
        }
        try f.worker.scan(acceptNewFiles: false)
        #expect(try f.store.entities(f.a.id).isEmpty)
        try f.worker.scan(); try f.worker.scan()
        f.restart(); try f.worker.scan(); try f.worker.scan()
        #expect(try Set(f.store.sources(f.a.id).map(\.relative)) == Set(accepted))
        #expect(try f.store.entities(f.a.id).count == 3)
        #expect(try f.store.issues(f.a.id).isEmpty)
        #expect(!f.worker.report.hasPendingIntake)
        for (url, info) in untouched {
            let current = try OpenedContent(url)
            #expect(current.info == info && current.linkCount == 1)
        }
    }

    @Test func markerAddedDuringSettlement() throws {
        let f = try ContentFixture(protect: false)
        try f.store.enableHardLinks()
        let file = try f.files.incoming(0, "2026-11/item")
        try f.worker.scan()
        try mark(file, "Keka")
        try f.worker.scan(); try f.worker.scan()
        #expect(try f.store.sources(f.a.id).isEmpty)
        #expect(f.worker.observations.isEmpty && f.worker.hashes.isEmpty)
        try mark(file, "WeChat")
        try f.worker.scan(); try f.worker.scan()
        #expect(try OpenedContent(file).linkCount == 2)
        try mark(file, "OtherApp")
        try f.worker.scan()
        #expect(try f.store.sources(f.a.id).first?.active == true)
        #expect(try OpenedContent(file).linkCount == 2)
    }

    @Test func outOfScopeAliasProtectsSharedPermissions() throws {
        let f = try ContentFixture()
        try f.store.enableHardLinks()
        let nested = try f.files.incoming(0, "2026-11/expanded/file")
        let direct = f.a.sourceURL.appendingPathComponent("2026-11/file")
        try systemCall(link(nested.path, direct.path), "测试硬链接")
        let original = try OpenedContent(nested).info
        try f.worker.scan(); try f.worker.scan()
        #expect(try f.store.sources(f.a.id).isEmpty)
        #expect(try OpenedContent(nested).info == original)
        #expect(f.worker.report.issues.count == 1)
        try FileManager.default.removeItem(at: nested)
        try f.worker.scan(); try f.worker.scan()
        #expect(try f.store.sources(f.a.id).count == 1)
        #expect(try f.store.issues(f.a.id).isEmpty)
    }

    @Test func siblingMonthVisibleWithoutFollowingSymlinks() throws {
        let f = try ContentFixture()
        _ = try f.sync("legacy")
        _ = try f.sync("alias")
        _ = try f.files.incoming(1,"2026-12/external")
        try systemCall(symlink(f.b.source, f.a.sourceURL.appendingPathComponent("2026-10").path), "模拟目录链接")
        _ = try f.files.incoming(0,"2026-11/a")
        let names = try fileEntries(f.a.sourceURL, includingLinks: true)
        #expect(Set(names.keys) == ["legacy","alias","2026-10","2026-11/a"])
    }

    @Test func corruptAttributeDoesNotCountAsMissing() {
        #expect(!ReceiptIntake.weChat.acceptsOrigin(Data([255])))
        #expect(!ReceiptIntake.weChat.acceptsOrigin(Data("Keka".utf8)))
        #expect(!ReceiptIntake.weChat.acceptsOrigin(Data("0083;1;FakeWeChat;".utf8)))
    }
}
