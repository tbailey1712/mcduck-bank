import Foundation

/// One plain sentence per audit entry, from its action (or, for an entry copied from the old bank, its event type) and the
/// details it really has. Names come from the accounts; a uid with no account is "Someone" (actor) or "an account"
/// (target), never the raw uid. Amounts are left out when the entry has none. Nothing is shown from an entry except what
/// is worded here: no ids, keys or tokens. An action this table does not know shows as its raw text, so nothing is hidden.
public enum ActivityText {
    public static let someone = "Someone"
    public static let anAccount = "an account"
    public static let theBank = "The bank"
    public static let unknownActivity = "Unknown activity"

    /// "Pat" / "System" / "Someone": the short label under a sentence.
    public static func actorLabel(for entry: AuditEntry, names: [String: String]) -> String {
        if isSystem(entry.actorUid) { return "System" }
        return name(entry.actorUid, names) ?? someone
    }

    /// "9:42 AM", in the bank's Central time.
    public static func timeText(_ date: Date) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "America/Chicago")!
        let c = cal.dateComponents([.hour, .minute], from: date)
        let hour = c.hour ?? 0, minute = c.minute ?? 0
        let twelve = hour % 12 == 0 ? 12 : hour % 12
        return "\(twelve):" + (minute < 10 ? "0" : "") + "\(minute) " + (hour < 12 ? "AM" : "PM")
    }

    public static func sentence(for entry: AuditEntry, names: [String: String]) -> String {
        Writer(entry: entry, names: names).sentence()
    }

    /// The server's scheduled jobs (`system:interest`, `system:rate_check`) and the old app's `system` user.
    static func isSystem(_ uid: String?) -> Bool { uid == "system" || uid?.hasPrefix("system:") == true }

    static func name(_ uid: String?, _ names: [String: String]) -> String? {
        guard let uid, let n = names[uid]?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty else { return nil }
        return n
    }

    /// What a person typed as a description, trimmed; nil when empty or when it only repeats one of the type's own `defaults`
    /// ("Deposit" on a deposit). Used by both the sentence and the row.
    static func typedDescription(_ d: AuditDetails, defaults: [String] = []) -> String? {
        guard let t = d.text?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty,
              !defaults.contains(where: { $0.caseInsensitiveCompare(t) == .orderedSame }) else { return nil }
        return t
    }

    private struct Writer {
        let entry: AuditEntry
        let names: [String: String]
        var d: AuditDetails { entry.details }

        /// "Pat", "The bank", or "Someone".
        var actor: String {
            if ActivityText.isSystem(entry.actorUid) { return ActivityText.theBank }
            return ActivityText.name(entry.actorUid, names) ?? ActivityText.someone
        }
        var targetName: String? { ActivityText.name(entry.targetUid, names) }
        /// "Robin" or "an account".
        var target: String { targetName ?? ActivityText.anAccount }
        /// "Robin's" or "an account's".
        var targetPossessive: String { target + "'s" }
        /// "Robin's account" or "an account".
        var targetAccount: String { targetName.map { $0 + "'s account" } ?? ActivityText.anAccount }
        /// The actor and the target are the same person.
        var isSelf: Bool { entry.actorUid != nil && entry.actorUid == entry.targetUid }

        var money: String? { d.amount.map { Money.format($0) } }
        /// " $20.00" (with its leading space) or "".
        func with(_ prefix: String, _ suffix: String = "") -> String { money.map { prefix + $0 + suffix } ?? "" }

        /// ": reason." / "." — what a person typed, as written, closed with one full stop.
        func ending(_ text: String?) -> String {
            guard let t = text?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return "." }
            return ": " + t + (".!?".contains(t.last!) ? "" : ".")
        }

        /// "Request reopened: $20.00: Counted wrong" - only the parts the entry has.
        /// With the target's name known: "Robin's request reopened: ..." (`what` is "reopened" / "cancelled by banker").
        func managerChange(_ what: String) -> String {
            var parts = [targetName.map { "\($0)'s request \(what)" } ?? "Request \(what)"]
            if let money { parts.append(money) }
            if let t = d.reason?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty { parts.append(t) }
            return parts.joined(separator: ": ")
        }

        func rate(_ r: Decimal) -> String { Money.formatPercent(r) + " a year" }

        func sentence() -> String {
            let key = entry.action.lowercased()
            switch key {
            // MARK: written by the server (contract 3.9)
            case "account.create":
                if let n = targetName ?? ActivityText.name(entry.actorUid, names) { return "\(n)'s account was created." }
                return "An account was created."
            case "user_created":
                if let n = targetName { return "\(n)'s account was created." }
                return "An account was created."
            case "manager.promote":
                return isSelf ? "\(actor) became a manager." : "\(actor) made \(target) a manager."
            case "withdrawal_request.create", "withdrawal_request_created":
                return "\(actor) asked to withdraw " + (money ?? "money") + ending(d.text)
            case "withdrawal_request.cancel", "withdrawal_request_cancelled":
                let what = "a withdrawal request" + with(" for ")
                if isSelf || entry.targetUid == nil { return "\(actor) cancelled \(what)." }
                return "\(actor) cancelled \(targetPossessive) withdrawal request" + with(" for ") + "."
            case "withdrawal_request.reject", "withdrawal_request_rejected":
                return "\(actor) rejected \(targetPossessive) withdrawal" + with(" of ") + ending(d.reason)
            case "withdrawal_request.approve", "withdrawal_request_approved":
                return "\(actor) approved \(targetPossessive) withdrawal" + with(" of ") + "."
            case "transaction.create", "transaction_created": return created()
            case "transaction.reverse":
                return "\(actor) reversed " + (money.map { "a \($0) entry" } ?? "an entry") + " on \(targetAccount)" + ending(d.reason)
            case "rate_change.propose":
                guard let r = d.rate else { return "\(actor) proposed a rate change." }
                return "\(actor) proposed changing the rate to \(rate(r))."
            case "rate_change.supersede":
                // The server records `superseded_by: null` when the new rate equals the one in force: the proposal was withdrawn.
                return d.hasSuccessor == true ? "\(actor) replaced a pending rate change." : "\(actor) withdrew a pending rate change."
            case "rate_change.approve":
                guard let to = d.rate else { return "\(actor) approved a rate change." }
                if let from = d.previousRate, from == to { return "\(actor) approved keeping the rate at \(rate(to))." }
                if let from = d.previousRate { return "\(actor) approved changing the rate from \(rate(from)) to \(rate(to))." }
                return "\(actor) approved the new rate of \(rate(to))."
            case "rate_change.reject":
                guard let r = d.rate else { return "\(actor) rejected a rate change." }
                return "\(actor) rejected the proposed rate of \(rate(r))."
            case "bank.settings":
                switch d.allowNewUsers {
                case true?: return "\(actor) opened registration."
                case false?: return "\(actor) closed registration."
                case nil: return "\(actor) changed a bank setting."
                }
            case "account.interest_bearing":
                switch d.interestBearing {
                case true?: return "\(actor) turned interest on for \(targetAccount)."
                case false?: return "\(actor) turned interest off for \(targetAccount)."
                case nil: return "\(actor) changed interest on \(targetAccount)."
                }
            case "statements.send": return statements()

            // MARK: sign-in and a manager's change to a decided request
            case "auth.sign_in": return "Signed in"
            case "auth.sign_in_refused":
                let who = d.email?.trimmingCharacters(in: .whitespacesAndNewlines)
                return "Sign-in refused" + (who.flatMap { $0.isEmpty ? nil : ": " + $0 } ?? "")
            case "withdrawal_request.reopen": return managerChange("reopened")
            case "withdrawal_request.cancel_by_manager": return managerChange("cancelled by banker")

            // MARK: copied from the old bank (event_type)
            case "login_success": return "\(actor) signed in."
            case "login_failure": return "\(actor) could not sign in."
            case "logout": return "\(actor) signed out."
            case "transaction_edited": return "\(actor) edited an entry on \(targetAccount)."
            case "transaction_deleted":
                return "\(actor) deleted " + (money.map { "a \($0) entry" } ?? "an entry") + " from \(targetAccount)."
            case "user_updated":
                return entry.targetUid == nil ? "\(actor) updated an account." : "\(actor) updated \(targetAccount)."
            case "config_updated": return "\(actor) changed a bank setting."
            case "cloud_function_executed":
                switch d.functionName {
                case "calculateInterest"?: return "\(actor) ran the monthly interest."
                case "sendMonthlyStatements"?: return "\(actor) sent the monthly statements."
                default: return "\(actor) ran a bank job."
                }
            case "profile_updated": return "\(actor) updated their profile."
            case "unauthorized_access_attempt": return "\(actor) tried to do something they were not allowed to do."
            case "permission_denied": return "\(actor) was refused permission to do something."
            case "login_denied": return "\(actor) was not allowed to sign in."
            case "account_merged":
                if let n = ActivityText.name(entry.actorUid, names) { return "\(n)'s accounts were merged." }
                return "Two accounts were merged."
            default:
                let raw = entry.action.trimmingCharacters(in: .whitespacesAndNewlines)
                return raw.isEmpty ? ActivityText.unknownActivity : entry.action
            }
        }

        /// A manual entry, an interest payment, or an old transaction.
        func created() -> String {
            let type = d.entryType?.lowercased()
            // Wording of a description only when a person typed something other than the type's own default.
            func custom(_ defaults: String...) -> String? { ActivityText.typedDescription(d, defaults: defaults) }
            switch type {
            case "interest":
                return "Interest" + with(" of ") + " was paid to \(target)."
            case "deposit":
                return "\(actor) deposited " + (money ?? "money") + " into \(targetAccount)" + ending(custom("Deposit"))
            case "withdrawal":
                return "\(actor) withdrew " + (money ?? "money") + " from \(targetAccount)" + ending(custom("Withdrawal"))
            case "service_charge":
                return "\(actor) charged " + (money.map { "a \($0) service charge" } ?? "a service charge") + " to \(targetAccount)" + ending(custom("Service charge"))
            case "bankfee":
                return (money.map { "A \($0) bank fee" } ?? "A bank fee") + " was charged to \(targetAccount)."
            default:
                return "\(actor) added " + (money.map { "a \($0) entry" } ?? "an entry") + " to \(targetAccount)" + ending(custom())
            }
        }

        /// The entry is written when the statements are asked for, before anything is mailed (an account without an email is
        /// skipped, a refused message is a failure), so it says what was asked for, not what arrived.
        func statements() -> String {
            var month = ""
            if let y = d.year, let m = d.month, (1...12).contains(m) {
                month = " for " + ["January", "February", "March", "April", "May", "June", "July", "August", "September", "October",
                                   "November", "December"][m - 1] + " \(y)"
            }
            if entry.targetUid != nil { return "\(actor) asked for \(targetPossessive) statement\(month) to be sent." }
            return "\(actor) asked for statements\(month) to be sent."
        }
    }
}
