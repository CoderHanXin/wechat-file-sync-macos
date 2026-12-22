import Foundation

struct ArchiveFilenameKeywords: Equatable {
    let values: [String]

    init(_ values: [String]) {
        self.values = values.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    func firstMatch(in filename: String) -> String? {
        values.first { filename.range(of: $0, options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX")) != nil }
    }
}

struct ArchiveExclusions: Equatable {
    let keywords: ArchiveFilenameKeywords
    let fileExtensions: [String]

    init(keywords: [String] = [], fileExtensions: [String] = []) {
        self.keywords = ArchiveFilenameKeywords(keywords)
        var seen = Set<String>()
        self.fileExtensions = fileExtensions.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .map { ($0.hasPrefix(".") ? String($0.dropFirst()) : $0).lowercased() }
            .filter { seen.insert($0).inserted }
    }

    var isEmpty: Bool { keywords.values.isEmpty && fileExtensions.isEmpty }

    func firstMatch(in filename: String) -> ArchiveExclusionMatch? {
        if let word = keywords.firstMatch(in: filename) { return .keyword(word) }
        guard !fileExtensions.isEmpty else { return nil }
        let suffix = (filename as NSString).pathExtension.lowercased()
        return !suffix.isEmpty && fileExtensions.contains(suffix) ? .fileExtension(suffix) : nil
    }
}

enum ArchiveExclusionMatch: Equatable {
    case keyword(String), fileExtension(String)

    var kind: String {
        switch self {
        case .keyword: "keyword"
        case .fileExtension: "extension"
        }
    }

    var value: String {
        switch self {
        case .keyword(let value), .fileExtension(let value): value
        }
    }

    var detail: String {
        switch self {
        case .keyword(let word): "命中排除词「\(word)」"
        case .fileExtension(let suffix): "命中排除后缀「.\(suffix)」"
        }
    }
}

struct ArchiveExclusionSkip: Equatable {
    let relative: String
    let match: ArchiveExclusionMatch
}

// Reserved non-file keys let the v6 baseline keep these identities out of automatic
// intake, including with an older v6 binary. The JSON still decodes as Identity.
private let keywordSkipPrefix = temporaryPrefix + "keyword-skips/"

extension ContentRepository {
    private func archiveSettingsHasExtensions() throws -> Bool {
        try accounts.scalar("SELECT EXISTS(SELECT 1 FROM pragma_table_info('archive_settings') WHERE name='exclusion_extensions')") != 0
    }

    func archiveExclusions() throws -> ArchiveExclusions {
        guard try accounts.scalar("SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='archive_settings')") != 0 else {
            return ArchiveExclusions()
        }
        let extensionColumn = try archiveSettingsHasExtensions() ? "exclusion_extensions" : "NULL"
        var rules = ArchiveExclusions()
        try accounts.rows("SELECT exclusion_keywords,\(extensionColumn) FROM archive_settings WHERE id=1") { row in
            do {
                let decoder = JSONDecoder()
                let keywords = try decoder.decode([String].self, from: accounts.blob(row, 0))
                let extensions = accounts.blob(row, 1)
                let suffixes = extensions.isEmpty ? [] : try decoder.decode([String].self, from: extensions)
                rules = ArchiveExclusions(keywords: keywords, fileExtensions: suffixes)
            } catch { throw SyncError.persistence("归档排除设置无法解码，原设置已保留") }
        }
        return rules
    }

    func setArchiveExclusions(_ rules: ArchiveExclusions) throws {
        guard try archiveOnly else { throw SyncError.message("归档排除仅适用于归档模式") }
        guard rules.fileExtensions.allSatisfy({ !$0.isEmpty && !$0.contains(".") && !$0.contains("/") }) else {
            throw SyncError.message("每行填写一个文件的最后一段后缀，例如 zip 或 .zip")
        }
        guard try rules != archiveExclusions() else { return }
        let encoder = JSONEncoder()
        let keywords = try encoder.encode(rules.keywords.values)
        let suffixes = try encoder.encode(rules.fileExtensions)
        try atomic {
            try accounts.execute("""
                CREATE TABLE IF NOT EXISTS archive_settings(
                    id INTEGER PRIMARY KEY CHECK(id=1), exclusion_keywords BLOB NOT NULL)
                """)
            if try !archiveSettingsHasExtensions() {
                try accounts.execute("ALTER TABLE archive_settings ADD COLUMN exclusion_extensions BLOB")
            }
            try accounts.execute("""
                INSERT INTO archive_settings(id,exclusion_keywords,exclusion_extensions) VALUES(1,?,?)
                ON CONFLICT(id) DO UPDATE SET exclusion_keywords=excluded.exclusion_keywords,
                    exclusion_extensions=excluded.exclusion_extensions
                """, [.blob(keywords), .blob(suffixes)])
        }
    }

    func recordArchiveExclusionSkip(account: String, relative: String, identity: Identity, match: ArchiveExclusionMatch) throws {
        // Omit device from the key so the existing volume rebind can rewrite the payload's device.
        let key = "\(keywordSkipPrefix)\(identity.inode):\(identity.birthSeconds):\(identity.birthNanoseconds)"
        let encoded = try JSONEncoder().encode(identity)
        try atomic {
            try accounts.execute("""
                INSERT INTO baseline(account_id,relative,identity)
                VALUES(?,?,CAST(json_set(CAST(? AS TEXT),'$.keywordSkip',json_object('relative',?,'keyword',?,'kind',?)) AS BLOB))
                ON CONFLICT(account_id,relative) DO NOTHING
                """, [.text(account), .text(key), .blob(encoded), .text(relative), .text(match.value), .text(match.kind)])
        }
    }

    func archiveExclusionSkips(_ account: String) throws -> [ArchiveExclusionSkip] {
        var records: [ArchiveExclusionSkip] = []
        try accounts.rows("""
            SELECT json_extract(CAST(identity AS TEXT),'$.keywordSkip.relative'),
                   json_extract(CAST(identity AS TEXT),'$.keywordSkip.keyword'),
                   coalesce(json_extract(CAST(identity AS TEXT),'$.keywordSkip.kind'), 'keyword')
            FROM baseline WHERE account_id=? AND relative LIKE ? ORDER BY 1,relative
            """, [.text(account), .text(keywordSkipPrefix + "%")]) { row in
            let value = accounts.string(row, 1)
            let match: ArchiveExclusionMatch = accounts.string(row, 2) == "extension" ? .fileExtension(value) : .keyword(value)
            records.append(ArchiveExclusionSkip(relative: accounts.string(row, 0), match: match))
        }
        return records
    }
}
