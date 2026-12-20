import Foundation

extension LedgerRow {
    /// A reversed entry no longer counts; its reversal is another row (`reversedBy` is that row's id).
    public var isReversed: Bool { reversedBy != nil }

    /// The type's name; an unknown type shows exactly what the server sent.
    public var displayTitle: String {
        switch type {
        case .deposit?: return "Deposit"
        case .interest?: return "Interest"
        case .withdrawal?: return "Withdrawal"
        case .serviceCharge?: return "Service charge"
        case .bankfee?: return "Bank fee"
        case .reversal?: return "Reversal"
        case nil: return rawType
        }
    }

    /// The description, or nil when it is blank.
    public var descriptionText: String? {
        let t = description.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    /// The description for a list row: nil when blank or when it only repeats the type's name (the server stores the
    /// name when no description was given).
    public var historyDescription: String? {
        guard let d = descriptionText, d.caseInsensitiveCompare(displayTitle) != .orderedSame else { return nil }
        return d
    }

    public var dateText: String { DisplayText.shortDate(businessDate: businessDate) ?? businessDate }

    /// What VoiceOver reads for the whole row: type, description, amount, date, and "reversed".
    public var spokenSummary: String {
        var parts = [displayTitle]
        if let d = historyDescription { parts.append(d) }
        parts.append((direction == .credit ? "plus " : "minus ") + DisplayText.spoken(amount))
        parts.append(dateText)
        if isReversed { parts.append("reversed") }
        return parts.joined(separator: ", ")
    }
}

extension LedgerRow: Identifiable {}
