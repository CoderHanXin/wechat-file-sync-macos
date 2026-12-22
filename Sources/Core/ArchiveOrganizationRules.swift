import Foundation

enum ArchiveRuleMatch: String, Codable, Sendable, CaseIterable {
    case any, all
    var title: String { self == .any ? "任一关键词" : "全部关键词" }
}

struct ArchiveRuleDraft: Equatable, Sendable {
    let match: ArchiveRuleMatch
    let keywords: [String]
    let destination: Int
}

struct ArchiveOrganizationRule: Codable, Equatable, Identifiable {
    let id: String
    let accountID: String
    let match: ArchiveRuleMatch
    let keywords: [String]
    let folder: ArchiveOrganizationFolder
    var enabled: Bool

    static func normalize(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter {
            !$0.isEmpty && seen.insert($0.folding(options: .caseInsensitive, locale: nil)).inserted
        }
    }

    static func validKeywords(_ values: [String]) -> Bool {
        !values.isEmpty && values.count <= 20 && values.allSatisfy {
            !$0.isEmpty && $0.count <= 160 && !$0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        }
    }

    static func literalAnyKeywords(from request: String) -> [String]? {
        let phrase = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let prefix = ["文件名包含", "包含"].first(where: { phrase.hasPrefix($0) }) else { return nil }
        let entries = String(phrase.dropFirst(prefix.count)).components(separatedBy: CharacterSet(charactersIn: "、，,"))
            .map { $0.trimmingCharacters(in: .whitespaces) }
        let instructionWords = ["同时", "全部", "并且", "或者", "或", "且", "不含", "不包含", "排除", "除外",
                                "除了", "移到", "放到", "放入", "移入", "移至", "归入", "归档到", "改名", "删除", "后缀", "文件类型"]
        guard entries.count >= 2, validKeywords(entries), entries.allSatisfy({ entry in
            entry.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == "." }
                && !instructionWords.contains(where: { entry.contains($0) })
        }) else { return nil }
        let keywords = normalize(entries)
        return keywords.count >= 2 ? keywords : nil
    }

    func matches(_ filename: String) -> Bool {
        guard enabled, !keywords.isEmpty else { return false }
        func contains(_ keyword: String) -> Bool { filename.range(of: keyword, options: .caseInsensitive) != nil }
        return match == .any ? keywords.contains(where: contains) : keywords.allSatisfy(contains)
    }

    static func uniqueMatch(in rules: [Self], for filename: String) -> Self? {
        var hit: Self?
        for rule in rules where rule.matches(filename) {
            guard hit == nil else { return nil }
            hit = rule
        }
        return hit
    }
}
