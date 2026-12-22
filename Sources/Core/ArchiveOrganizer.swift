import Darwin
import Foundation

struct ArchiveOrganizationFile: Equatable {
    let entityID: String
    let relative: String  // Within this account's archive folder.
    let identity: Identity

    var name: String { (relative as NSString).lastPathComponent }
    var folder: String { (relative as NSString).deletingLastPathComponent }
}

struct ArchiveOrganizationFolder: Codable, Equatable {
    static let rootName = "账号根目录"

    let relative: String
    let identity: Identity

    var name: String { relative.isEmpty ? Self.rootName : (relative as NSString).lastPathComponent }
    var indentation: Int { max(0, relative.split(separator: "/").count - 1) }

    static func precedes(_ first: Self, _ second: Self) -> Bool {
        let lhs = first.relative.split(separator: "/")
        let rhs = second.relative.split(separator: "/")
        for (left, right) in zip(lhs, rhs) where left != right {
            let comparison = String(left).localizedStandardCompare(String(right))
            return comparison == .orderedSame ? left < right : comparison == .orderedAscending
        }
        return lhs.count < rhs.count
    }
}

struct ArchiveOrganizationScope {
    let files: [ArchiveOrganizationFile]
    let folders: [ArchiveOrganizationFolder]

    func filteredFiles(includeSubfolders: Bool, keyword: String) -> [ArchiveOrganizationFile] {
        let query = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        return files.filter { file in
            (includeSubfolders || file.folder.isEmpty) && (query.isEmpty || file.name.localizedStandardContains(query))
        }
    }
}

enum ArchiveOrganizationTarget {
    case existing(ArchiveOrganizationFolder)
    case topic(String)
    case trash
}

struct ArchiveOrganizationMove {
    let file: ArchiveOrganizationFile
    let target: ArchiveOrganizationTarget
}

struct ArchiveOrganizationResult {
    var moved = 0
    var alreadyThere = 0
    var issues: [String] = []
    var notAttempted = 0
}

/// The authorized archive is the only scope for organization. No source file access is needed.
struct ArchiveOrganizer {
    let store: ContentRepository
    let account: Account
    private let archive: URL
    private let archiveIdentity: Identity

    init(store: ContentRepository, account: Account, root: ManagedRoot, authorizedURL: URL) throws {
        try root.validateAccess(to: authorizedURL)
        guard try store.archiveOnly, !account.removed, account.rootID == root.id,
              let identity = account.archiveIdentity, identity.device == root.identity.device else {
            throw SyncError.message("账号归档目录不可用")
        }
        self.store = store
        self.account = account
        archive = try HardLinkOperations(store: store, account: account, root: root.url, checkpoint: nil).archiveFolder()
        archiveIdentity = identity
    }

    func scope() throws -> ArchiveOrganizationScope {
        var paths = [String: FileInfo]()
        var aliases = [Identity: [String]]()
        let folders = try folders { relative, info in
            paths[relative] = info
            aliases[info.identity, default: []].append(relative)
        }
        var included = Set<String>()
        var files: [ArchiveOrganizationFile] = []
        for entity in try store.entities(account.id) where entity.status != .pending {
            guard let previous = accountPath(entity.relative) else { continue }
            let relative: String
            if paths[previous]?.identity == entity.identity {
                relative = previous
            } else if let matches = aliases[entity.identity], matches.count == 1 {
                relative = matches[0]
            } else {
                continue
            }
            let file = ArchiveOrganizationFile(entityID: entity.id, relative: relative, identity: entity.identity)
            guard included.insert(relative).inserted else { continue }
            files.append(file)
        }
        files.sort { $0.relative.localizedStandardCompare($1.relative) == .orderedAscending }
        return ArchiveOrganizationScope(files: files, folders: folders)
    }

    func folders(recordFile: ((String, FileInfo) -> Void)? = nil) throws -> [ArchiveOrganizationFolder] {
        var folders = [ArchiveOrganizationFolder(relative: "", identity: archiveIdentity)]
        var walkFailure: Error?
        guard let walk = FileManager.default.enumerator(at: archive, includingPropertiesForKeys: [.isDirectoryKey],
            errorHandler: { _, error in walkFailure = error; return false }) else {
            throw SyncError.message("无法列出账号归档目录")
        }
        let prefix = archive.path + "/"
        for case let url as URL in walk {
            if recordFile == nil, (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == false { continue }
            guard url.path.hasPrefix(prefix), let info = try readFileInfo(url.path) else { continue }
            if info.identity.device != archiveIdentity.device {
                if info.directory { walk.skipDescendants() }
                continue
            }
            let relative = String(url.path.dropFirst(prefix.count))
            if info.directory {
                folders.append(ArchiveOrganizationFolder(relative: relative, identity: info.identity))
            } else if info.regular {
                recordFile?(relative, info)
            }
        }
        if let walkFailure { throw walkFailure }
        try verifyDirectory("", identity: archiveIdentity)
        return folders.sorted(by: ArchiveOrganizationFolder.precedes)
    }

    func createFolder(named input: String, in parent: ArchiveOrganizationFolder) throws -> ArchiveOrganizationFolder {
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isTopicName(name), !name.contains(":") else {
            throw SyncError.message("请输入有效的文件夹名称。")
        }
        let top = open(archive.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard top >= 0 else { throw SyncError.system("打开账号归档目录", errno) }
        defer { close(top) }
        guard try statDirectory(top).identity == archiveIdentity else { throw SyncError.message("账号归档目录已变化") }
        let folder = try directory(parent.relative, relativeTo: top)
        defer { close(folder) }
        guard try statDirectory(folder).identity == parent.identity else {
            throw SyncError.message("上级文件夹已变化，请返回并重新选择。")
        }
        try verifyDirectory(parent.relative, identity: parent.identity)
        if mkdirat(folder, name, 0o755) != 0 {
            let error = errno
            guard error != EEXIST else { throw SyncError.message("已有同名项目，请返回选择已有文件夹，或换一个名称。") }
            throw SyncError.system("创建文件夹", error)
        }
        let relative = parent.relative.isEmpty ? name : parent.relative + "/" + name
        let created = try directory(relative, relativeTo: top)
        defer { close(created) }
        let identity = try statDirectory(created).identity
        try verifyDirectory(parent.relative, identity: parent.identity)
        try verifyDirectory(relative, identity: identity)
        return ArchiveOrganizationFolder(relative: relative, identity: identity)
    }

    func validateDestination(_ candidate: ArchiveOrganizationFolder) throws {
        guard !candidate.relative.isEmpty else { throw SyncError.message("请选择账号内已有的子文件夹。") }
        let top = open(archive.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard top >= 0 else { throw SyncError.system("打开账号归档目录", errno) }
        defer { close(top) }
        guard try statDirectory(top).identity == archiveIdentity else { throw SyncError.message("账号归档目录已变化") }
        let folder = try directory(candidate.relative, relativeTo: top)
        defer { close(folder) }
        guard try statDirectory(folder).identity == candidate.identity else {
            throw SyncError.message("目标文件夹已变化，请重新选择。")
        }
    }

    func automaticCandidate(_ job: NewArchiveForTopics) throws -> ArchiveOrganizationFile? {
        guard job.accountID == account.id, let recorded = job.archiveRelative,
              let relative = accountPath(recorded), !relative.contains("/"),
              let entity = try entity(job.entityID), entity.status == .ready, entity.relative == recorded,
              let info = try readFileInfo(try hardPath(archive, relative).path),
              info.regular, info.identity == entity.identity else { return nil }
        return ArchiveOrganizationFile(entityID: entity.id, relative: relative, identity: entity.identity)
    }

    func organize(_ moves: [ArchiveOrganizationMove]) -> ArchiveOrganizationResult {
        var result = ArchiveOrganizationResult()
        for (index, request) in moves.enumerated() {
            do {
                if try move(request) { result.moved += 1 } else { result.alreadyThere += 1 }
            } catch {
                result.issues.append("\(request.file.name)：\(error)")
                if error is SQLiteStoreError || isDatabaseBusy(error) {
                    result.notAttempted = moves.count - index - 1
                    break
                }
            }
        }
        return result
    }

    /// True when moved, false when the verified entry is already in the requested folder.
    func move(_ request: ArchiveOrganizationMove, trashItem: (URL) throws -> Void = {
        try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
    }) throws -> Bool {
        let file = request.file
        guard validRelativePath(file.relative), file.identity.device == archiveIdentity.device,
              var entity = try entity(file.entityID), entity.status != .pending,
              entity.identity == file.identity, let recorded = accountPath(entity.relative)
        else { throw SyncError.message("归档记录已变化，请重新检查范围") }
        if recorded != file.relative,
           try readFileInfo(try hardPath(archive, recorded).path)?.identity == file.identity {
            throw SyncError.message("归档位置已变化，请重新检查范围")
        }

        let top = open(archive.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard top >= 0 else { throw SyncError.system("打开账号归档目录", errno) }
        defer { close(top) }
        guard try statDirectory(top).identity == archiveIdentity else {
            throw SyncError.message("账号归档目录已变化")
        }
        let from = try directory(file.folder, relativeTo: top)
        defer { close(from) }
        let fromIdentity = try statDirectory(from).identity
        try verifyDirectory(file.folder, identity: fromIdentity)
        try verifyFile(file, in: from)

        let target: String
        let destinationIdentity: Identity?
        switch request.target {
        case .trash:
            let url = try hardPath(archive, file.relative)
            try verifyDirectory(file.folder, identity: fromIdentity)
            try verifyFile(file, in: from)
            try trashItem(url)
            // Reconcile the same way as a Finder removal, including any remaining archive aliases.
            return true
        case .existing(let folder):
            target = folder.relative
            destinationIdentity = folder.identity
        case .topic(let name):
            guard Self.isTopicName(name) else { throw SyncError.message("主题名称不能用作文件夹") }
            target = name
            destinationIdentity = nil
            if mkdirat(top, name, 0o755) != 0, errno != EEXIST {
                throw SyncError.system("创建主题文件夹", errno)
            }
        }
        let to = try directory(target, relativeTo: top)
        defer { close(to) }
        let toIdentity = try statDirectory(to).identity
        guard destinationIdentity == nil || destinationIdentity == toIdentity else {
            throw SyncError.message("目标文件夹已变化，请重新检查范围")
        }
        try verifyDirectory(target, identity: toIdentity)

        let moved = fromIdentity != toIdentity
        if moved {
            let folder = target.isEmpty ? archive : archive.appendingPathComponent(target, isDirectory: true)
            let name = try unusedDestination(folder, name: file.name).lastPathComponent
            try verifyDirectory(file.folder, identity: fromIdentity)
            try verifyDirectory(target, identity: toIdentity)
            try verifyFile(file, in: from)
            try systemCall(renameatx_np(from, file.name, to, name, UInt32(RENAME_EXCL)), "移动归档硬链接")
            let newPath = target.isEmpty ? name : target + "/" + name
            let movedFile = ArchiveOrganizationFile(entityID: file.entityID, relative: newPath, identity: file.identity)
            try verifyDirectory(target, identity: toIdentity)
            try verifyFile(movedFile, in: to)
            entity.relative = account.archiveRelative + "/" + newPath
        } else {
            entity.relative = account.archiveRelative + "/" + file.relative
        }
        entity.status = .ready
        try store.put(entity)
        return moved
    }

    static func isTopicName(_ name: String) -> Bool {
        validRelativePath(name) && !name.contains("/") && !name.hasPrefix(".") && name.utf8.count <= Int(NAME_MAX)
            && name == name.trimmingCharacters(in: .whitespacesAndNewlines)
            && name.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
    }

    private func entity(_ id: String) throws -> ContentEntity? {
        try store.entities(account.id, matching: "AND id=?", [.text(id)]).first
    }

    private func accountPath(_ relative: String) -> String? {
        let prefix = account.archiveRelative + "/"
        return relative.hasPrefix(prefix) ? String(relative.dropFirst(prefix.count)) : nil
    }

    private func directory(_ relative: String, relativeTo top: Int32) throws -> Int32 {
        guard relative.isEmpty || validRelativePath(relative) else { throw SyncError.message("目标目录超出当前账号范围") }
        var fd = dup(top)
        guard fd >= 0 else { throw SyncError.system("打开归档子目录", errno) }
        for part in relative.split(separator: "/") {
            let next = openat(fd, String(part), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            let error = errno
            close(fd)
            guard next >= 0 else { throw SyncError.system("打开归档子目录", error) }
            fd = next
        }
        return fd
    }

    private func statDirectory(_ fd: Int32) throws -> FileInfo {
        var value = stat()
        try systemCall(fstat(fd, &value), "核对归档目录")
        let info = fileInfo(value)
        guard info.directory, info.identity.device == archiveIdentity.device else {
            throw SyncError.message("归档整理限于账号目录所在磁盘卷")
        }
        return info
    }

    private func verifyDirectory(_ relative: String, identity: Identity) throws {
        guard try readFileInfo(archive.path)?.identity == archiveIdentity else { throw SyncError.message("账号归档目录已变化") }
        let url = relative.isEmpty ? archive : archive.appendingPathComponent(relative, isDirectory: true)
        guard try canonicalDirectory(url).path == url.path, try readFileInfo(url.path)?.identity == identity else {
            throw SyncError.message("归档子目录已变化")
        }
    }

    private func verifyFile(_ file: ArchiveOrganizationFile, in parent: Int32) throws {
        var value = stat()
        guard fstatat(parent, file.name, &value, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw SyncError.message("文件已经移动或删除，请重新检查范围")
        }
        let info = fileInfo(value)
        guard info.regular, info.identity == file.identity else { throw SyncError.message("文件已被替换，请重新检查范围") }
    }
}
