import Foundation

/// Receipt eligibility for new files and explicit historical intake. Maintenance
/// and recovery still use the complete directory inventory and original identity.
struct ReceiptIntake {
    let agent: String
    static let weChat = ReceiptIntake(agent: "WeChat")

    static func monthName(_ date: Date, calendar: Calendar = Calendar(identifier: .gregorian)) -> String {
        String(format: "%04d-%02d", calendar.component(.year, from: date), calendar.component(.month, from: date))
    }

    static func isMonthlyFile(_ relative: String) -> Bool {
        let parts = relative.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[1].isEmpty, parts[1] != ".", parts[1] != ".." else { return false }
        let month = parts[0]
        guard month.utf8.count == 7, month.dropFirst(4).first == "-",
              month.utf8.prefix(4).allSatisfy({ (48...57).contains($0) }),
              month.utf8.suffix(2).allSatisfy({ (48...57).contains($0) }),
              let number = Int(month.suffix(2)) else { return false }
        return (1...12).contains(number)
    }

    func acceptsOrigin(_ quarantine: Data?) -> Bool {
        guard let quarantine, !quarantine.isEmpty else { return true }
        guard let text = String(data: quarantine, encoding: .utf8) else { return false }
        let fields = text.split(separator: ";", maxSplits: 3, omittingEmptySubsequences: false)
        guard fields.count >= 3 else { return false }
        let agent = fields[2].trimmingCharacters(in: .whitespacesAndNewlines)
        return agent.isEmpty || agent.caseInsensitiveCompare(self.agent) == .orderedSame
    }
}
