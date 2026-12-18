import Foundation
import Darwin

extension ContentRepository {
    // Only count distinct, live directory entries. A stored row alone never authorizes chmod.
    func verifiedLinks(_ entity: ContentEntity, at target: URL, extra: URL? = nil) throws -> Int {
        let account = try accounts.account(entity.accountID)
        guard !account.removed, try readFileInfo(account.source)?.identity == account.sourceIdentity,
              try readFileInfo(target.path)?.identity == entity.identity else {
            throw SyncError.message("共享文件位置已变化")
        }
        var count = 1
        for source in try sources(account.id) where source.active && source.entityID == entity.id && source.hardLinked == true {
            let path = try hardPath(account.sourceURL, source.relative)
            guard let info = try readFileInfo(path.path), info.regular, info.identity == entity.identity else {
                throw SyncError.message("已登记的微信入口发生变化，暂不修改共享文件")
            }
            count += 1
        }
        if let extra {
            guard try readFileInfo(extra.path)?.identity == entity.identity else { throw SyncError.message("准备链接已变化") }
            count += 1
        }
        return count
    }
}

// Reject redirected parents even if their destination still lies inside the granted root.
func hardPath(_ scope: URL, _ relative: String) throws -> URL {
    let url = try checkedFile(scope, relative: relative)
    let parent = url.deletingLastPathComponent()
    if try readFileInfo(parent.path) != nil {
        guard try canonicalDirectory(parent).path == parent.path else { throw SyncError.message("硬链接父目录已重定向") }
    }
    return url
}

struct HardLinkOperations {
    let store: ContentRepository
    let account: Account
    let root: URL
    let checkpoint: ((ContentCheckpoint) throws -> Void)?

    func validateRoots() throws {
        let current = try AccountManager(repository: store.accounts).validatedRoot()
        guard current.url.path == root.path, try store.accounts.account(account.id) == account,
              !account.removed, try readFileInfo(account.source)?.identity == account.sourceIdentity,
              current.identity.device == account.sourceIdentity.device else {
            throw SyncError.message("硬链接需要有效且位于同一磁盘卷的两个授权目录")
        }
    }

    func validateLegacyTarget(_ relative: String, entity: ContentEntity) throws {
        let previous = try hardPath(root, relative)
        if let current = try readFileInfo(previous.path), current.identity != entity.identity {
            throw SyncError.message("旧软链接指向的位置已被其他文件占用，保留原状")
        }
    }

    func archiveFolder() throws -> URL {
        let folder = try hardPath(root, account.archiveRelative)
        guard let expected = account.archiveIdentity, try readFileInfo(folder.path)?.identity == expected else {
            throw SyncError.message("账号归档目录不可用，新文件同步暂停")
        }
        return folder
    }

    func validateGroup(_ members: [String], file: OpenedContent, additional: Int = 0) throws {
        guard !members.isEmpty, Set(members).count == members.count,
              file.linkCount == members.count + additional else {
            throw SyncError.message("有未确认归属的硬链接，已保留全部原文件和权限")
        }
        for relative in members {
            let url = try hardPath(account.sourceURL, relative)
            guard try readFileInfo(url.path) == file.info else { throw SyncError.message("微信文件组已变化") }
        }
        try file.validate()
    }

    func run(_ original: ContentOperation) throws {
        try validateRoots()
        guard let op = try store.operations(account.id).first(where: { $0.id == original.id }) else { return }
        guard let entity = try store.entities(account.id).first(where: { $0.id == op.entityID }) else {
            throw SyncError.persistence("缺少硬链接归档记录")
        }
        let target = try hardPath(root, entity.relative)
        if op.kind == .permission {
            try ReadOnlyPolicy(store: store, checkpoint: checkpoint).apply(entity, at: target, protect: op.protect)
            return
        }
        if op.kind == .restoreLink {
            try LinkRecovery(store: store, checkpoint: checkpoint).run(op)
            return
        }
        guard let source = try store.sources(account.id).first(where: { $0.id == op.sourceID && $0.entityID == entity.id && $0.active }),
              let expected = op.expected else { throw SyncError.persistence("缺少硬链接来源记录") }
        let path = try hardPath(account.sourceURL, source.relative)
        switch op.kind {
        case .archiveHard:
            try archive(op, entity: entity, source: source, path: path, target: target)
        case .convertHard, .mergeHard:
            try exchange(op, entity: entity, source: source, path: path, target: target, expected: expected)
        default: throw SyncError.persistence("有未完成的旧版本操作")
        }
    }

    private func archive(_ original: ContentOperation, entity originalEntity: ContentEntity,
                         source: ContentSource, path: URL, target: URL) throws {
        var op = original, entity = originalEntity
        let members = op.members ?? []
        let rows = try store.sources(account.id).filter { $0.entityID == entity.id && $0.active }
        guard Set(rows.map(\.relative)) == Set(members), members.contains(source.relative),
              try archiveFolder().path == target.deletingLastPathComponent().path else {
            throw SyncError.message("归档计划和来源不一致")
        }
        if op.phase == .planned {
            let file = try OpenedContent(path, identity: entity.identity, scope: account.sourceURL)
            guard file.info == op.expected, try readFileInfo(target.path) == nil, try file.digest() == op.digest else {
                throw SyncError.message("归档位置已占用或来源已变化，保留原文件")
            }
            try validateGroup(members, file: file)
            if op.protect { try file.validatePermissionSupport(knownLinks: members.count) }
            // Persist intent first. On an ambiguous crash never recreate an entry the user may have removed.
            op.phase = .installing
            try store.atomic { try store.put(op) }
            try validateRoots()
            try file.validate()
            _ = try archiveFolder()
            if link(path.path, target.path) != 0 {
                let code = errno
                op.phase = .planned
                try store.atomic { try store.put(op) }
                throw SyncError.system("创建归档硬链接", code)
            }
            try checkpoint?(.recoveryInstalled)
        }
        let present = try readFileInfo(target.path)
        guard present == nil || present?.identity == entity.identity else { throw SyncError.message("归档位置已替换，未覆盖") }
        // WeChat may have removed one or all names after link() but before commit.
        // Only detach absent paths. A different object at a recorded path must remain untouched.
        var survivors: [String] = []
        for member in members {
            guard let actual = try readFileInfo(hardPath(account.sourceURL, member).path) else { continue }
            guard actual.identity == entity.identity else { throw SyncError.message("归档期间来源被替换，保留现场") }
            survivors.append(member)
        }
        if survivors.count != members.count {
            guard let present else { throw SyncError.message("归档中断后部分入口消失，保留记录") }
            let copy = try OpenedContent(target, identity: entity.identity, scope: root)
            guard copy.linkCount == survivors.count + 1, try copy.digest() == op.digest else {
                throw SyncError.message("中断后的归档内容或链接数量已变化")
            }
            try store.atomic {
                for var row in rows where !survivors.contains(row.relative) {
                    row.active = false; row.status = .detached; row.endReason = .external
                    try store.put(row); try store.clearHardIssue(account.id, row.relative)
                }
                if let next = survivors.first, let nextRow = rows.first(where: { $0.relative == next }) {
                    op.sourceID = nextRow.id; op.members = survivors
                    try store.put(op)
                } else {
                    entity.info = present; entity.status = .ready
                    try store.put(entity); try store.finish(op)
                }
            }
            if !survivors.isEmpty { try run(op) }
            else if op.protect { try ReadOnlyPolicy(store: store, checkpoint: checkpoint).apply(entity, at: target, protect: true) }
            return
        }
        let current = try OpenedContent(path, identity: entity.identity, scope: account.sourceURL)
        try validateGroup(members, file: current, additional: present == nil ? 0 : 1)
        guard try current.digest() == op.digest else { throw SyncError.message("归档期间内容改变，已保留各入口") }
        if present != nil && op.protect {
            try ReadOnlyPolicy(store: store, checkpoint: checkpoint).apply(entity, at: target, protect: true)
            guard let updated = try store.entities(account.id).first(where: { $0.id == entity.id }) else { throw SyncError.persistence("保护记录缺失") }
            entity = updated
        }
        let final = try OpenedContent(path, identity: entity.identity, scope: account.sourceURL)
        try validateGroup(members, file: final, additional: present == nil ? 0 : 1)
        guard try readFileInfo(target.path)?.identity == present?.identity else { throw SyncError.message("归档入口发生变化") }
        entity.status = present == nil ? .missing : .ready
        entity.info = final.info
        entity.verifiedToken = nil
        try store.atomic {
            try store.put(entity)
            for var row in rows {
                row.status = .linked
                try store.put(row)
                try store.clearHardIssue(account.id, row.relative)
            }
            try store.finish(op)
        }
        try checkpoint?(.completed)
    }

    // A legacy symlink and a duplicate regular file use the same atomic exchange.
    // Only the latter is destructive, so it needs a second full comparison before unlink.
    private func exchange(_ original: ContentOperation, entity: ContentEntity, source originalSource: ContentSource,
                          path: URL, target: URL, expected: FileInfo) throws {
        var op = original, source = originalSource
        let temp = path.deletingLastPathComponent().appendingPathComponent(op.temporary)
        let legacy = op.kind == .convertHard
        let oldTarget = root.appendingPathComponent(op.linkTargets?.first ?? source.linkRelative).path
        func bounds() throws {
            try validateRoots()
            _ = try hardPath(account.sourceURL, source.relative)
            _ = try hardPath(root, entity.relative)
            guard try readFileInfo(target.path)?.identity == entity.identity else { throw SyncError.message("原归档已变化") }
        }
        func verifyOld(_ old: URL, extra: URL?) throws -> (OpenedContent?, OpenedContent) {
            try bounds()
            let archived = try OpenedContent(target, identity: entity.identity, scope: root)
            guard try readFileInfo(old.path) == expected else { throw SyncError.message("待转换入口已变化，未清理") }
            if legacy {
                let count = try store.verifiedLinks(entity, at: target, extra: extra)
                guard archived.linkCount == count else {
                    throw SyncError.message("历史归档存在未确认的其他硬链接，暂缓转换")
                }
                try validateLegacyTarget(op.linkTargets?.first ?? source.linkRelative, entity: entity)
                guard expected.symbolicLink, linkTarget(old.path) == oldTarget else { throw SyncError.message("旧软链接已改变") }
                return (nil, archived)
            }
            let incoming = try OpenedContent(old, identity: expected.identity, scope: account.sourceURL)
            let siblings = (op.members ?? []).filter { $0 != source.relative }
            for name in siblings {
                guard try readFileInfo(hardPath(account.sourceURL, name).path) == expected else { throw SyncError.message("重复文件组发生变化") }
            }
            let count = try store.verifiedLinks(entity, at: target, extra: extra)
            guard try archived.digest() == op.digest, try incoming.digest() == op.digest,
                  try incoming.sameBytes(as: archived),
                  try incoming.compatibleMetadata(with: archived, swappedQuarantine: op.swappedQuarantine,
                                                  incomingLinks: siblings.count + 1, archivedLinks: count) else {
                throw SyncError.message("重复文件内容或附加属性已变化，保留原件")
            }
            return (incoming, archived)
        }
        if op.phase == .rollback {
            try bounds()
            if try readFileInfo(path.path)?.identity == entity.identity,
               try readFileInfo(temp.path)?.identity == expected.identity {
                try systemCall(renamex_np(path.path, temp.path, UInt32(RENAME_SWAP)), "退回重复来源")
            }
            guard try readFileInfo(path.path)?.identity == expected.identity,
                  try readFileInfo(temp.path)?.identity == entity.identity else { throw SyncError.message("回退位置发生变化") }
            try systemCall(unlink(temp.path), "清理回退准备链接")
            source.active = false; source.status = .detached; source.hardLinked = nil
            try store.atomic { try store.put(source); try store.finish(op) }
            return
        }
        if op.phase == .planned, try readFileInfo(path.path) == expected {
            if try readFileInfo(temp.path) == nil {
                _ = try verifyOld(path, extra: nil)
                try systemCall(link(target.path, temp.path), "准备硬链接")
                try checkpoint?(.recoveryPrepared)
            }
            guard try readFileInfo(temp.path)?.identity == entity.identity else { throw SyncError.message("临时路径被占用") }
            let (old, archived) = try verifyOld(path, extra: temp)
            if let old, try old.attributes()["com.apple.quarantine"] == nil {
                op.swappedQuarantine = try OpenedContent.quarantineNoFollow(temp)
                try store.atomic { try store.put(op) }
            }
            try bounds()
            try old?.validate(); try archived.validate()
            guard try readFileInfo(path.path) == expected,
                  try readFileInfo(temp.path)?.identity == entity.identity else { throw SyncError.message("交换前路径已变化") }
            try systemCall(renamex_np(path.path, temp.path, UInt32(RENAME_SWAP)), "交换硬链接")
            try checkpoint?(.swapped)
        }
        try bounds()
        guard try readFileInfo(path.path)?.identity == entity.identity else { throw SyncError.message("微信位置发生变化，保留现场") }
        if op.phase == .cleanup, try readFileInfo(temp.path) == nil {
            try store.atomic { try store.finish(op); try store.clearHardIssue(account.id, source.relative) }
            return
        }
        let verified: (OpenedContent?, OpenedContent)
        do {
            verified = try verifyOld(temp, extra: source.hardLinked == true ? nil : path)
        } catch let error as SyncError {
            if case .persistence = error { throw error }
            if !legacy, try readFileInfo(temp.path)?.identity == expected.identity {
                op.phase = .rollback
                try store.atomic { try store.put(op) }
                try run(op)
            }
            throw error
        }
        source.hardLinked = true; source.status = .linked; source.linkRelative = entity.relative
        op.phase = .cleanup; op.error = nil
        try store.atomic { try store.put(source); try store.put(op) }
        try checkpoint?(.associationSaved)
        try bounds()
        try verified.0?.validate(); try verified.1.validate()
        guard try readFileInfo(path.path)?.identity == entity.identity,
              try readFileInfo(temp.path) == expected else { throw SyncError.message("清理前入口已变化") }
        try systemCall(unlink(temp.path), "清理已核验的临时对象")
        try checkpoint?(.duplicateRemoved)
        try store.atomic { try store.finish(op); try store.clearHardIssue(account.id, source.relative) }
        try checkpoint?(.completed)
    }
}

extension ContentRepository {
    func clearHardIssue(_ account: String, _ relative: String) throws {
        try accounts.execute("DELETE FROM content_issues WHERE account_id=? AND relative=?", [.text(account), .text(relative)])
    }
}

extension HardLinkOperations {
    /// Explicit action only. Never infer a request to restore from a still-present WeChat path.
    func restoreArchive(_ id: String) throws -> URL {
        try validateRoots()
        guard try store.hardLinks, var entity = try store.entities(account.id).first(where: { $0.id == id }),
              entity.status == .missing || entity.status == .conflict,
              try !store.operations(account.id).contains(where: { $0.entityID == id || $0.recoveryTargetID == id }) else {
            throw SyncError.message("文件状态已变化，请重新检查")
        }
        if let moved = try ManagedRootIndex(root: root).find(entity.identity) {
            entity.relative = moved; entity.status = .unchecked
            try store.atomic { try store.put(entity) }
            return try hardPath(root, moved)
        }
        let rows = try store.sources(account.id).filter { $0.entityID == id && $0.active }
        guard let first = rows.first, rows.allSatisfy({ $0.status == .linked && $0.hardLinked == true }) else {
            throw SyncError.message("没有可用的微信文件，或仍存在未确认的入口")
        }
        let file = try OpenedContent(hardPath(account.sourceURL, first.relative), identity: entity.identity, scope: account.sourceURL)
        try validateGroup(rows.map(\.relative), file: file)
        let target = try unusedDestination(archiveFolder(), name: root.appendingPathComponent(entity.relative).lastPathComponent)
        entity.relative = try relativePath(target, in: root)
        entity.digest = try file.digest()
        let op = ContentOperation(id: UUID().uuidString, accountID: account.id, entityID: id, sourceID: first.id,
            kind: .archiveHard, temporary: temporaryPrefix + UUID().uuidString, expected: file.info,
            digest: entity.digest, protect: false, members: rows.map(\.relative))
        try store.atomic { try store.put(entity); try store.put(op) }
        try checkpoint?(.planSaved)
        try run(op)
        guard try readFileInfo(target.path)?.identity == entity.identity else { throw SyncError.message("归档入口已移除") }
        return target
    }
}
