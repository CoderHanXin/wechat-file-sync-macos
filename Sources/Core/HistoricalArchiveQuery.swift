import Foundation

struct HistoricalArchiveFilter: Equatable {
    let start: Date
    let end: Date
    var includeKeywords: [String] = []
    var timeZone: TimeZone = .current
}

enum HistoricalArchiveStatus: Hashable {
    case eligible, alreadyArchived, requiresRestore, excluded, dateNeedsReview, skipped

    // Multiple names for the same identity count once. An exclusion on a matching
    // name takes precedence over any other eligible name in this preview.
    fileprivate var aliasPriority: Int {
        switch self {
        case .excluded: return 3
        case .eligible: return 2
        case .dateNeedsReview: return 1
        default: return 0
        }
    }
}

struct HistoricalArchiveEntry: Equatable {
    let relative: String
    let identity: Identity
    var status: HistoricalArchiveStatus
    var detail: String? = nil
    var alternateRelatives: [String] = []
}

struct HistoricalArchivePreview {
    let accountID: String
    let entries: [HistoricalArchiveEntry]
    let issues: [ScanIssue]
    let exclusions: ArchiveExclusions

    var counts: [HistoricalArchiveStatus: Int] {
        entries.reduce(into: [:]) { $0[$1.status, default: 0] += 1 }
    }
}

private struct HistoricalArchiveDates {
    let calendar: Calendar
    let days: Range<Date>
    let months: ClosedRange<String>
    let partialMonths: Set<String>

    init(_ filter: HistoricalArchiveFilter) throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = filter.timeZone
        guard filter.start.timeIntervalSinceReferenceDate.isFinite, filter.end.timeIntervalSinceReferenceDate.isFinite else {
            throw SyncError.message("补归档日期范围无效")
        }
        let first = calendar.startOfDay(for: filter.start)
        guard let lastDay = calendar.dateInterval(of: .day, for: filter.end), first <= lastDay.start,
              let firstMonth = calendar.dateInterval(of: .month, for: first),
              let lastMonth = calendar.dateInterval(of: .month, for: lastDay.start) else {
            throw SyncError.message("补归档日期范围无效")
        }
        let startName = ReceiptIntake.monthName(first, calendar: calendar)
        let endName = ReceiptIntake.monthName(lastDay.start, calendar: calendar)
        guard ReceiptIntake.isMonthlyFile(startName + "/x"), ReceiptIntake.isMonthlyFile(endName + "/x"),
              startName <= endName else { throw SyncError.message("补归档日期范围无效") }
        self.calendar = calendar
        days = first..<lastDay.end
        months = startName...endName
        var partial = Set<String>()
        if first > firstMonth.start { partial.insert(startName) }
        if lastDay.end < lastMonth.end { partial.insert(endName) }
        partialMonths = partial
    }

    func status(for identity: Identity, month: String) -> HistoricalArchiveStatus? {
        guard partialMonths.contains(month) else { return .eligible }
        guard identity.birthSeconds != 0 || identity.birthNanoseconds != 0 else { return .dateNeedsReview }
        let created = Date(timeIntervalSince1970: TimeInterval(identity.birthSeconds))
        guard ReceiptIntake.monthName(created, calendar: calendar) == month else { return .dateNeedsReview }
        return days.contains(created) ? .eligible : nil
    }
}

/// Called with the account and archive directory already validated and authorized.
struct HistoricalArchiveQuery {
    let store: ContentRepository
    let account: Account
    let root: URL
    let intake: ReceiptIntake
    private let fm = FileManager.default

    func preview(_ filter: HistoricalArchiveFilter) throws -> HistoricalArchivePreview {
        let dates = try HistoricalArchiveDates(filter)
        let include = ArchiveFilenameKeywords(filter.includeKeywords)
        let exclude = try store.archiveExclusions()
        let folders = try fm.contentsOfDirectory(atPath: account.source).sorted()
        var issues: [ScanIssue] = []
        var matches: [Identity: HistoricalArchiveEntry] = [:]

        for month in folders where dates.months.contains(month) && ReceiptIntake.isMonthlyFile(month + "/x") {
            let folder = account.sourceURL.appendingPathComponent(month, isDirectory: true)
            let folderIdentity: Identity
            let names: [String]
            do {
                folderIdentity = try monthIdentity(folder)
                names = try fm.contentsOfDirectory(atPath: folder.path).sorted()
            } catch {
                issues.append(ScanIssue(relative: month, message: String(describing: error)))
                continue
            }
            var monthEntries: [HistoricalArchiveEntry] = []
            for name in names where !name.hasPrefix(".") && (include.values.isEmpty || include.firstMatch(in: name) != nil) {
                let relative = month + "/" + name
                let file = folder.appendingPathComponent(name)
                let info: FileInfo
                do {
                    guard let current = try readFileInfo(file.path), current.regular else { continue }
                    info = current
                } catch {
                    issues.append(ScanIssue(relative: relative, message: String(describing: error)))
                    continue
                }
                guard let status = dates.status(for: info.identity, month: month),
                      try store.wasPresent(account.id, info.identity) else { continue }
                monthEntries.append(inspect(file, relative: relative, info: info, dateStatus: status, exclude: exclude))
            }
            do {
                guard try monthIdentity(folder) == folderIdentity else { throw SyncError.message("检查归档范围时，月份目录已变化") }
            } catch {
                issues.append(ScanIssue(relative: month, message: String(describing: error)))
                continue
            }
            for entry in monthEntries {
                if let previous = matches[entry.identity], previous.status.aliasPriority >= entry.status.aliasPriority {
                    if previous.status == .eligible, entry.status == .eligible {
                        matches[entry.identity]?.alternateRelatives.append(entry.relative)
                    }
                    continue
                }
                matches[entry.identity] = entry
            }
        }

        let index = ManagedRootIndex(root: root, enumerate: archiveInventory)
        let entries = try matches.values.sorted { $0.relative < $1.relative }.map { entry in
            try checkArchive(entry, index: index)
        }
        return HistoricalArchivePreview(accountID: account.id, entries: entries, issues: issues, exclusions: exclude)
    }

    private func monthIdentity(_ folder: URL) throws -> Identity {
        guard let info = try readFileInfo(folder.path), info.directory,
              info.identity.device == account.sourceIdentity.device,
              try canonicalDirectory(folder).path == folder.path else {
            throw SyncError.message("月份目录无效、已重定向或不在同一磁盘卷")
        }
        return info.identity
    }

    private func inspect(_ file: URL, relative: String, info: FileInfo, dateStatus: HistoricalArchiveStatus,
                         exclude: ArchiveExclusions) -> HistoricalArchiveEntry {
        var entry = HistoricalArchiveEntry(relative: relative, identity: info.identity, status: dateStatus)
        do {
            guard info.identity.device == account.sourceIdentity.device else {
                throw SyncError.message("文件与微信目录不在同一磁盘卷")
            }
            let source = try hardPath(account.sourceURL, relative)
            guard try intake.acceptsOrigin(OpenedContent.quarantineNoFollow(source)) else {
                throw SyncError.message("来源标记不符合归档条件")
            }
            guard try readFileInfo(file.path) == info else { throw SyncError.message("检查归档范围时，微信文件已变化") }
            if dateStatus == .dateNeedsReview {
                entry.detail = "本机创建日期缺失或与微信目录月份不一致"
            } else if let match = exclude.firstMatch(in: file.lastPathComponent) {
                entry.status = .excluded
                entry.detail = match.detail
            }
        } catch {
            entry.status = .skipped
            entry.detail = String(describing: error)
        }
        return entry
    }

    private func checkArchive(_ original: HistoricalArchiveEntry, index: ManagedRootIndex) throws -> HistoricalArchiveEntry {
        guard original.status == .eligible, let recorded = try store.matchingArchive(account.id, original.identity) else {
            return original
        }
        var entry = original
        do {
            let observed = try observedArchive(recorded, in: root, index: index)
            if observed.status == .ready {
                entry.status = .alreadyArchived
                entry.detail = observed.relative
            } else if recorded.status == .pending {
                entry.status = .skipped
                entry.detail = "归档操作尚待核对"
            } else {
                entry.status = .requiresRestore
                entry.detail = "已有归档记录，请使用「重新归档」"
            }
        } catch {
            entry.status = .skipped
            entry.detail = String(describing: error)
        }
        return entry
    }
}
