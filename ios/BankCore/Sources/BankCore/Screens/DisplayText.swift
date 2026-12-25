import Foundation

/// Wording helpers that screens share and tests can pin.
public enum DisplayText {
    /// "1 account could not be read." / "2 accounts could not be read."; nil when nothing was skipped.
    public static func couldNotBeRead(_ count: Int, one: String, many: String) -> String? {
        count <= 0 ? nil : "\(count) \(count == 1 ? one : many) could not be read."
    }

    private static let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]

    /// "12/23/2026": two-digit month and day, four-digit year, in the given zone (the device's), whatever the locale.
    public static func numericDate(_ date: Date, in zone: TimeZone = .current) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = zone
        let c = cal.dateComponents([.year, .month, .day], from: date)
        func pad(_ n: Int, _ w: Int) -> String { String(repeating: "0", count: max(0, w - String(n).count)) + String(n) }
        return pad(c.month ?? 0, 2) + "/" + pad(c.day ?? 0, 2) + "/" + pad(c.year ?? 0, 4)
    }

    /// "Last Login: 12/23/2026", or "Last Login: never" when the account has no recorded sign-in.
    public static func lastLogin(_ date: Date?, in zone: TimeZone = .current) -> String {
        "Last Login: " + (date.map { numericDate($0, in: zone) } ?? "never")
    }

    /// "2026-12-01" -> "Dec 1". Nil when the text is not a calendar date.
    public static func shortDate(businessDate: String) -> String? {
        let parts = businessDate.split(separator: "-")
        guard parts.count == 3, parts[0].count == 4, let m = Int(parts[1]), let d = Int(parts[2]),
              (1...12).contains(m), (1...31).contains(d) else { return nil }
        return "\(months[m - 1]) \(d)"
    }

    private static let longMonths = ["January", "February", "March", "April", "May", "June", "July", "August",
                                     "September", "October", "November", "December"]

    private static func ymd(_ businessDate: String) -> (y: Int, m: Int, d: Int)? {
        let parts = businessDate.split(separator: "-")
        guard parts.count == 3, parts[0].count == 4, let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]),
              (1...12).contains(m), (1...31).contains(d) else { return nil }
        return (y, m, d)
    }

    /// "2026-12-01" -> "December 2026". Nil when the text is not a calendar date.
    public static func monthTitle(businessDate: String) -> String? {
        guard let p = ymd(businessDate) else { return nil }
        return "\(longMonths[p.m - 1]) \(p.y)"
    }

    /// "2026-11-19" -> "Nov 19, 2026". Nil when the text is not a calendar date.
    public static func longDate(businessDate: String) -> String? {
        guard let p = ymd(businessDate) else { return nil }
        return "\(months[p.m - 1]) \(p.d), \(p.y)"
    }

    /// "Sent today" or "Sent Dec 14", by the bank's Central-time calendar day.
    public static func sentText(createdAt: Date, now: Date) -> String {
        let day = CentralDate.string(from: createdAt)
        if day == CentralDate.today(now: now) { return "Sent today" }
        return "Sent " + (shortDate(businessDate: day) ?? day)
    }

    /// Up to two capital letters for a missing photo: "Robin Smith" -> "RS", "Robin" -> "R".
    public static func initials(_ name: String) -> String {
        let words = name.split(whereSeparator: { $0.isWhitespace || $0 == "@" || $0 == "." })
        let letters = words.prefix(2).compactMap { $0.first }.map { String($0).uppercased() }
        return letters.isEmpty ? "?" : letters.joined()
    }

    /// What VoiceOver reads for an amount: "20 dollars and 5 cents".
    public static func spoken(_ cents: Cents) -> String {
        let magnitude = cents.value.magnitude
        let dollars = Int(magnitude / 100), rest = Int(magnitude % 100)
        var parts: [String] = []
        if dollars > 0 || rest == 0 { parts.append("\(grouped(dollars)) \(dollars == 1 ? "dollar" : "dollars")") }
        if rest > 0 { parts.append("\(rest) \(rest == 1 ? "cent" : "cents")") }
        return (cents.value < 0 ? "minus " : "") + parts.joined(separator: " and ")
    }

    private static func grouped(_ n: Int) -> String {
        var out = ""
        for (i, ch) in String(n).reversed().enumerated() {
            if i > 0 && i % 3 == 0 { out.append(",") }
            out.append(ch)
        }
        return String(out.reversed())
    }
}
