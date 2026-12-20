import Foundation

public enum CentralDate {
    private static var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "America/Chicago")!
        return c
    }

    public static func today(now: Date) -> String { string(from: now) }

    public static func string(from date: Date) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return pad(c.year!, 4) + "-" + pad(c.month!, 2) + "-" + pad(c.day!, 2)
    }

    /// A real calendar date in YYYY-MM-DD form that is not after today in Central time.
    public static func isValidBusinessDate(_ s: String, now: Date) -> Bool {
        let scalars = Array(s.unicodeScalars)
        guard scalars.count == 10, scalars[4] == "-", scalars[7] == "-" else { return false }
        for (i, u) in scalars.enumerated() where i != 4 && i != 7 {
            guard ("0"..."9").contains(u) else { return false }
        }
        let y = Int(s.prefix(4))!, m = Int(s.dropFirst(5).prefix(2))!, d = Int(s.suffix(2))!
        guard y >= 1 else { return false }
        let cal = calendar
        guard let date = cal.date(from: DateComponents(year: y, month: m, day: d, hour: 12)) else { return false }
        let back = cal.dateComponents([.year, .month, .day], from: date)
        guard back.year == y, back.month == m, back.day == d else { return false }
        return s <= today(now: now)
    }

    /// Noon on that Central calendar day (so no zone change can move it to another day); nil if it is not a real date.
    public static func date(from s: String) -> Date? {
        let scalars = Array(s.unicodeScalars)
        guard scalars.count == 10, scalars[4] == "-", scalars[7] == "-",
              let y = Int(s.prefix(4)), let m = Int(s.dropFirst(5).prefix(2)), let d = Int(s.suffix(2)), y >= 1 else { return nil }
        let cal = calendar
        guard let date = cal.date(from: DateComponents(year: y, month: m, day: d, hour: 12)) else { return nil }
        return string(from: date) == s ? date : nil
    }

    private static func pad(_ n: Int, _ width: Int) -> String {
        let s = String(n)
        return String(repeating: "0", count: max(0, width - s.count)) + s
    }
}
