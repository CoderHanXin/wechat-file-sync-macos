import Foundation

extension ContentWorker {
    func scanHardLinks(account: Account, root: URL, index: ManagedRootIndex,
                       accept: Bool, lease: DirectoryLease?) throws {
        guard try store.accounts.scalar("SELECT count(*) FROM hard_upgrade WHERE plan IS NOT NULL") == 0 else {
            throw SyncError.persistence("回退期间禁止同步")
        }
        let runner = HardLinkOperations(store: store, account: account, root: root, checkpoint: checkpoint)
        try runner.validateRoots()
        for op in try store.operations(accountID) {
            try process(op.id) {
                if op.kind == .mergeHard || op.kind == .convertHard || op.kind == .permission {
                    if var entity = try store.entities(accountID).first(where: { $0.id == op.entityID }),
                       try readFileInfo(hardPath(root, entity.relative).path)?.identity != entity.identity,
                       let moved = try index.find(entity.identity) {
                        entity.relative = moved
                        try store.atomic { try store.put(entity) }
                    }
                }
                try runner.run(op)
            }
        }
        let pending = try store.operations(accountID)
        let busy = Set(pending.map(\.entityID) + pending.compactMap(\.recoveryTargetID))
        let sources = try store.sources(accountID)
        let checkReturned = clock() >= nextRecoveryScan
        if checkReturned { nextRecoveryScan = clock().addingTimeInterval(recoveryInterval) }
        let grouped = Dictionary(grouping: sources, by: \.entityID)
        for var entity in try store.entities(accountID) where !busy.contains(entity.id) && entity.status != .pending {
            let rows = grouped[entity.id] ?? []
            let legacy = rows.filter { $0.active && $0.hardLinked != true && $0.status == .linked }
            let cleaned = rows.filter { !$0.active && $0.endReason == .toolCleaned }
            try process(entity.relative) {
                let previous = entity
                var target = try hardPath(root, entity.relative)
                var info = try readFileInfo(target.path)
                // Hard links do not depend on the archive name. Search only on first loss,
                // during old-link recovery or when a subsequent user action needs the path.
                if info?.identity != entity.identity,
                   ((checkReturned && (!legacy.isEmpty || !cleaned.isEmpty)) || (entity.status != .missing && entity.status != .conflict)),
                   let moved = try index.find(entity.identity) {
                    entity.relative = moved
                    target = try hardPath(root, moved)
                    info = try readFileInfo(target.path)
                }
                let available = info?.identity == entity.identity && info?.regular == true
                if !available {
                    entity.status = info == nil ? .missing : .conflict
                    entity.verifiedToken = nil
                } else if entity.status == .missing || entity.status == .conflict || info != entity.info {
                    entity.status = .unchecked; entity.info = info; entity.verifiedToken = nil
                }
                if entity != previous {
                    try store.atomic { try store.put(entity) }
                }
                for var row in rows where row.active && row.status != .pending {
                    let file = try hardPath(account.sourceURL, row.relative)
                    guard let actual = try readFileInfo(file.path) else {
                        row.active = false; row.status = .detached; row.endReason = .external
                        try store.atomic { try store.put(row); try store.clearHardIssue(accountID, row.relative) }
                        continue
                    }
                    if row.hardLinked == true && actual.regular && actual.identity == entity.identity {
                        if row.status != .linked {
                            row.status = .linked
                            try store.atomic { try store.put(row); try store.clearHardIssue(accountID, row.relative) }
                        }
                        continue
                    }
                    try process(row.relative) {
                        guard row.hardLinked != true, row.status == .linked, actual.symbolicLink,
                              linkTarget(file.path) == root.appendingPathComponent(row.linkRelative).path else {
                            row.status = .conflict
                            try store.atomic { try store.put(row) }
                            throw SyncError.message("微信入口被替换，保留两边文件，未覆盖")
                        }
                        guard available else { throw SyncError.message("原归档位置不明，保留旧软链接") }
                        try runner.validateLegacyTarget(row.linkRelative, entity: entity)
                        let archived = try OpenedContent(target, identity: entity.identity, scope: root)
                        guard try archived.linkCount == store.verifiedLinks(entity, at: target) else {
                            throw SyncError.message("历史归档存在未确认的其他硬链接，暂缓转换")
                        }
                        let op = ContentOperation(id: UUID().uuidString, accountID: accountID, entityID: entity.id,
                            sourceID: row.id, kind: .convertHard, temporary: temporaryPrefix + UUID().uuidString,
                            expected: actual, digest: nil, protect: false, linkTargets: [row.linkRelative])
                        try store.atomic { try store.put(op) }
                        try checkpoint?(.planSaved)
                        try runner.run(op)
                    }
                }
                if available {
                    for row in cleaned {
                        try process(row.relative) { try LinkRecovery(store: store, checkpoint: checkpoint).automatic(row, entity: entity) }
                    }
                }
            }
        }
        guard accept else { observations = [:]; hashes = [:]; return }
        let archive = try runner.archiveFolder()
        let entries = try fileEntries(account.sourceURL, includingLinks: true)
        let current = entries.filter { $0.value.regular }
        let old = try store.accounts.loadState(accountID)
        var state = old
        let known = Set(old.baseline.values)
        for (name, info) in current where old.baseline[name] != nil || known.contains(info.identity) {
            state.baseline[name] = info.identity
        }
        for name in old.baseline.keys where entries[name] == nil {
            if try readFileInfo(hardPath(account.sourceURL, name).path) == nil { state.baseline.removeValue(forKey: name) }
        }
        if state != old {
            let adapter = AccountStateStore(repository: store.accounts, accountID: accountID)
            _ = try adapter.load()
            do { try adapter.save(state) } catch { throw SyncError.persistenceFailure(error) }
        }
        let active = try store.sources(accountID).filter(\.active)
        let tracked = Set(active.map(\.relative))
        let groups = Dictionary(grouping: current.keys, by: { current[$0]!.identity })
        var candidates = [[String]]()
        var ignored = Set<String>()
        for names in groups.values {
            let fresh = names.filter { !tracked.contains($0) }
            guard !fresh.isEmpty, !names.contains(where: { state.baseline[$0] != nil }) else { continue }
            // Keep known aliases for link-count checks. Never grant permission to
            // change a shared inode through an out-of-scope, untracked name.
            let eligible = fresh.filter(ReceiptIntake.isMonthlyFile)
            if fresh.count != eligible.count { ignored.formUnion(Set(fresh).subtracting(eligible)) }
            guard let first = eligible.min() else { continue }
            do {
                let url = try hardPath(account.sourceURL, first)
                guard try intake.acceptsOrigin(OpenedContent.quarantineNoFollow(url)) else {
                    ignored.formUnion(fresh)
                    continue
                }
                guard eligible.count == fresh.count else {
                    try issue(first, "文件与同步范围外的入口共用硬链接，已保留原文件和权限")
                    continue
                }
                candidates.append(names.sorted())
            } catch let error as SQLiteStoreError { throw SyncError.persistenceFailure(error) }
            catch { try issue(first, String(describing: error)) }
        }
        candidates.sort { $0[0] < $1[0] }
        let pendingNames = Set(candidates.map { $0[0] })
        observations = observations.filter { pendingNames.contains($0.key) }
        hashes = hashes.filter { pendingNames.contains($0.key) }
        var budget = hashBudget
        for names in candidates {
            let relative = names[0]
            guard let info = current[relative] else { continue }
            guard let observation = observations[relative], observation.info == info else {
                hashes.removeValue(forKey: relative)
                observations[relative] = Observation(info: info, firstSeen: clock())
                report.hasPendingIntake = true
                continue
            }
            guard clock().timeIntervalSince(observation.firstSeen) >= settleSeconds,
                  budget > 0, hashes.isEmpty || hashes[relative] != nil else {
                report.hasPendingIntake = true
                continue
            }
            var keep = false
            do {
                if hashes[relative] == nil {
                    let url = try hardPath(account.sourceURL, relative)
                    let job = try ContentHashJob(url: url, identity: info.identity, lease: lease, scope: account.sourceURL)
                    // Refuse unknown aliases before starting an expensive hash.
                    guard try job.file.linkCount == names.count || (job.file.linkCount == names.count + 1 &&
                        (store.entities(accountID)).contains(where: { $0.identity == info.identity })) else {
                        throw SyncError.message("有未确认归属的硬链接，已保留全部原文件和权限")
                    }
                    hashes[relative] = job
                }
                if let job = hashes[relative], let digest = try job.advance(budget: &budget) {
                    try admitHard(names, info: info, digest: digest, file: job.file, archive: archive, runner: runner, index: index)
                } else {
                    report.hasPendingIntake = true; keep = true
                }
            } catch let error as SQLiteStoreError { throw SyncError.persistenceFailure(error) }
            catch let error as SyncError {
                if case .persistence = error { throw error }
                try issue(relative, error.description)
            } catch { try issue(relative, String(describing: error)) }
            if !keep { observations[relative] = nil; hashes[relative] = nil }
        }
        let opIDs = Set(try store.operations(accountID).map(\.id))
        for issue in try store.issues(accountID) where !report.issues.contains(where: { $0.relative == issue.relative }) {
            if pendingNames.contains(issue.relative) || opIDs.contains(issue.relative) { report.issues.append(issue) }
            else if (entries[issue.relative] == nil || ignored.contains(issue.relative)) && !tracked.contains(issue.relative) {
                try store.recordIssue(accountID, relative: issue.relative, message: nil)
            }
        }
    }

    private func admitHard(_ names: [String], info: FileInfo, digest: String, file: OpenedContent,
                           archive: URL, runner: HardLinkOperations, index: ManagedRootIndex) throws {
        let first = names[0]
        let root = runner.root
        // A download can gain a quarantine marker while it settles.
        guard try intake.acceptsOrigin(OpenedContent.quarantineNoFollow(file.url)) else { return }
        try file.validate()
        guard file.info == info else { throw SyncError.message("来源发生变化") }
        try runner.validateRoots()
        let entities = try store.entities(accountID)
        let active = try store.sources(accountID).filter(\.active)
        let busy = Set(try store.operations(accountID).map(\.entityID))
        func row(_ name: String, _ entity: ContentEntity, pending: Bool, hard: Bool) -> ContentSource {
            ContentSource(id: UUID().uuidString, accountID: accountID, relative: name, entityID: entity.id,
                originalName: URL(fileURLWithPath: name).lastPathComponent, receivedIdentity: info.identity,
                receivedDigest: digest, status: pending ? .pending : .linked, active: true, linkRelative: entity.relative,
                hardLinked: hard)
        }
        if let existing = entities.first(where: { $0.identity == info.identity }) {
            guard !busy.contains(existing.id), existing.status != .pending,
                  active.allSatisfy({ !names.contains($0.relative) || ($0.entityID == existing.id && $0.status == .linked) }) else {
                throw SyncError.message("微信来源正在处理或存在冲突")
            }
            let located = try readFileInfo(hardPath(root, existing.relative).path)?.identity == info.identity
            try runner.validateGroup(names, file: file, additional: located ? 1 : 0)
            // A new alias of an old receipt is not permission to resurrect a deleted archive.
            try store.atomic {
                for name in names where !active.contains(where: { $0.relative == name }) {
                    try store.put(row(name, existing, pending: false, hard: true))
                    try store.clearHardIssue(accountID, name)
                }
            }
            return
        }
        guard !active.contains(where: { names.contains($0.relative) }) else { throw SyncError.message("已有微信记录占用来源") }
        try runner.validateGroup(names, file: file)
        // Retain the original inode of each failed v4 group, even for byte-identical receipts.
        let repairing = try names.contains { name in
            try store.accounts.scalar("""
                SELECT count(*) FROM hard_prior JOIN content_issues USING(account_id,relative)
                WHERE account_id=? AND relative=? AND instr(content_issues.message,'硬链接') > 0
                """,
                [.text(accountID), .text(name)]) != 0
        }
        for var entity in entities where !repairing && entity.repairedGroup == nil && !busy.contains(entity.id) && entity.status != .pending {
            var target = try hardPath(root, entity.relative)
            if try readFileInfo(target.path)?.identity != entity.identity {
                guard entity.info?.size == info.size, let moved = try index.find(entity.identity) else { continue }
                entity.relative = moved; target = try hardPath(root, moved)
                try store.atomic { try store.put(entity) }
            }
            guard let actual = try readFileInfo(target.path), actual.regular, actual.identity == entity.identity, actual.size == info.size else { continue }
            let archived = try OpenedContent(target, identity: entity.identity, scope: root)
            if entity.verifiedToken == archived.token, let known = entity.digest, known != digest { continue }
            let checksum = try archived.digest()
            entity.info = archived.info; entity.digest = checksum; entity.verifiedToken = archived.token
            entity.status = active.contains { $0.entityID == entity.id && $0.receivedDigest != nil && $0.receivedDigest != checksum } ? .modified : .ready
            try store.atomic { try store.put(entity) }
            guard digest == checksum, try file.sameBytes(as: archived) else { continue }
            let count = try store.verifiedLinks(entity, at: target)
            guard try file.compatibleMetadata(with: archived, incomingLinks: names.count, archivedLinks: count) else {
                // Content is identical but metadata is not interchangeable. Keep both originals.
                continue
            }
            // Merge one name at a time. Remaining siblings are re-observed as a smaller group.
            let source = row(first, entity, pending: true, hard: false)
            let op = ContentOperation(id: UUID().uuidString, accountID: accountID, entityID: entity.id,
                sourceID: source.id, kind: .mergeHard, temporary: temporaryPrefix + UUID().uuidString,
                expected: info, digest: digest, protect: false, members: names)
            try store.atomic { try store.put(source); try store.put(op) }
            try checkpoint?(.planSaved)
            try runner.run(op)
            try store.recordIssue(accountID, relative: first, message: nil)
            return
        }
        let protect = try store.readOnlyDefault(accountID)
        if protect { try file.validatePermissionSupport(knownLinks: names.count) }
        let target = try unusedDestination(archive, name: file.url.lastPathComponent)
        var entity = ContentEntity(id: UUID().uuidString, accountID: accountID, relative: try relativePath(target, in: root),
            identity: info.identity, info: info, digest: digest, status: .pending)
        if repairing {
            entity.repairedGroup = RepairedGroup(archive: entity.relative, paths: names, mode: info.mode & 0o7777, digest: digest)
        }
        let rows = names.map { row($0, entity, pending: true, hard: true) }
        let op = ContentOperation(id: UUID().uuidString, accountID: accountID, entityID: entity.id, sourceID: rows[0].id,
            kind: .archiveHard, temporary: temporaryPrefix + UUID().uuidString, expected: info, digest: digest,
            protect: protect, members: names)
        try file.validate()
        try store.atomic {
            try store.put(entity)
            for source in rows { try store.put(source) }
            try store.put(op)
        }
        try checkpoint?(.planSaved)
        try runner.run(op)
    }
}
