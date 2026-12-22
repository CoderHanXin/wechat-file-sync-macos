import Darwin
import Foundation

/// The sole receipt-side filesystem mutation in v6. Directory descriptors pin both parents.
/// Never unlink a contested entry, even if a concurrent rename defeats the postcondition.
struct ArchiveLink {
    let account: Account
    let root: URL
    let intake: ReceiptIntake

    private func identity(_ value: stat) -> Identity {
        Identity(
            device: UInt64(value.st_dev), inode: UInt64(value.st_ino),
            birthSeconds: Int64(value.st_birthtimespec.tv_sec), birthNanoseconds: Int64(value.st_birthtimespec.tv_nsec))
    }

    func create(_ source: String, expected: FileInfo, target: String, restoring: Bool, didLink: (() -> Void)? = nil) throws {
        guard validRelativePath(source), validRelativePath(target), expected.regular,
            let archiveID = account.archiveIdentity, archiveID.device == expected.identity.device,
            account.sourceIdentity.device == archiveID.device
        else { throw SyncError.message("硬链接目录或文件身份无效") }
        let url = try hardPath(account.sourceURL, source)
        let dest = try hardPath(root, target)
        let folder = try hardPath(root, account.archiveRelative)
        guard dest.deletingLastPathComponent().path == folder.path,
            try readFileInfo(account.source)?.identity == account.sourceIdentity,
            try canonicalDirectory(account.sourceURL).path == account.source
        else { throw SyncError.message("文件所在位置已变化") }
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let from = open(url.deletingLastPathComponent().path, flags)
        guard from >= 0 else { throw SyncError.system("核对微信目录", errno) }
        defer { close(from) }
        let to = open(folder.path, flags)
        guard to >= 0 else { throw SyncError.system("核对归档目录", errno) }
        defer { close(to) }
        var info = stat()
        guard fstat(to, &info) == 0, identity(info) == archiveID,
            fstat(from, &info) == 0, try readFileInfo(url.deletingLastPathComponent().path)?.identity == identity(info),
            try readFileInfo(url.path) == expected,
            try restoring || intake.acceptsOrigin(OpenedContent.quarantineNoFollow(url)),
            fstatat(from, url.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == 0, identity(info) == expected.identity,
            info.st_mode == expected.mode, info.st_size == expected.size,
            info.st_mtimespec.tv_sec == expected.modifiedSeconds,
            info.st_mtimespec.tv_nsec == expected.modifiedNanoseconds
        else { throw SyncError.message("来源或归档目录在建链前发生变化") }
        try systemCall(linkat(from, url.lastPathComponent, to, dest.lastPathComponent, 0), "创建归档硬链接")
        didLink?()
        guard fstatat(to, dest.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == 0, identity(info) == expected.identity,
            try readFileInfo(dest.path)?.identity == expected.identity,
            try readFileInfo(url.path)?.identity == expected.identity
        else { throw SyncError.message("建链期间文件发生变化，请核对归档") }
    }
}
