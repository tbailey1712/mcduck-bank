import Foundation

/// What sits on the right of an Activity row.
public enum ActivityValue: Equatable, Sendable {
    /// Direction nil: money that did not move (a request, a reversal).
    case money(Cents, Direction?)
    /// "4.25%", "On", "Off", "Dec 2026".
    case text(String)
}

/// The parts of an Activity row, drawn like a Recent transaction row: a title, a small second line, a value, a note.
/// The sentence (`ActivityText.sentence`) stays for VoiceOver.
public struct ActivityRowText: Equatable, Sendable {
    public let title: String
    /// The name of the person the entry is about, when it has a target whose name is known.
    public let about: String?
    public let value: ActivityValue?
    /// What a person typed, trimmed; nil when empty or when it only repeats the type's default.
    public let note: String?

    public init(title: String, about: String?, value: ActivityValue?, note: String?) {
        self.title = title; self.about = about; self.value = value; self.note = note
    }
}

extension ActivityText {
    public static func row(for entry: AuditEntry, names: [String: String]) -> ActivityRowText {
        RowWriter(entry: entry, names: names).row()
    }

    /// "Robin · 9:42 AM · Pat", "9:05 AM · Pat", "Robin · 7:58 AM" (the doer is left out when it is the person named),
    /// "An account · 9:42 AM · Pat" (a target whose name is not known and who is not the doer), "9:42 AM · Someone" (no target,
    /// or the doer and the target are the same uid and the name is not known, as with a refused sign-in).
    public static func detail(for entry: AuditEntry, names: [String: String]) -> String {
        let about = name(entry.targetUid, names)
        var parts: [String] = []
        if let about { parts.append(about) } else if entry.targetUid != nil, entry.actorUid != entry.targetUid { parts.append(anAccount.prefix(1).uppercased() + anAccount.dropFirst()) }
        parts.append(timeText(entry.at))
        if !(about != nil && entry.actorUid != nil && entry.actorUid == entry.targetUid) {
            parts.append(actorLabel(for: entry, names: names))
        }
        return parts.joined(separator: " · ")
    }

    /// Mirrors `Writer.sentence()`: one switch over the lower-cased action, in the same order.
    private struct RowWriter {
        let entry: AuditEntry
        let names: [String: String]
        var d: AuditDetails { entry.details }

        /// An amount, when the entry has one. `direction` nil: the money did not move.
        func money(_ direction: Direction?) -> ActivityValue? { d.amount.map { .money($0, direction) } }
        /// What a person typed, trimmed.
        func typed(_ s: String?) -> String? {
            guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
            return t
        }
        func rate(_ r: Decimal?) -> ActivityValue? { r.map { .text(Money.formatPercent($0)) } }

        func row() -> ActivityRowText {
            let about = ActivityText.name(entry.targetUid, names)
            func make(_ title: String, _ value: ActivityValue? = nil, _ note: String? = nil) -> ActivityRowText {
                ActivityRowText(title: title, about: about, value: value, note: note)
            }
            switch entry.action.lowercased() {
            // MARK: written by the server (contract 3.9)
            case "account.create", "user_created": return make("Account created")
            case "manager.promote": return make("Made a manager")
            case "withdrawal_request.create", "withdrawal_request_created":
                return make("Withdrawal requested", money(nil), typed(d.text))
            case "withdrawal_request.cancel", "withdrawal_request_cancelled":
                return make("Request cancelled", money(nil))
            case "withdrawal_request.reject", "withdrawal_request_rejected":
                return make("Withdrawal rejected", money(nil), typed(d.reason))
            case "withdrawal_request.approve", "withdrawal_request_approved":
                return make("Withdrawal approved", money(.debit))
            case "transaction.create", "transaction_created": return created(make)
            case "transaction.reverse": return make("Entry reversed", money(nil), typed(d.reason))
            case "rate_change.propose": return make("Rate change proposed", rate(d.rate))
            case "rate_change.supersede":
                return make(d.hasSuccessor == true ? "Rate change replaced" : "Rate change withdrawn")
            case "rate_change.approve":
                if let to = d.rate, let from = d.previousRate, from == to { return make("Rate kept", rate(to)) }
                if let to = d.rate, let from = d.previousRate {
                    return make("Rate change approved", .text(Money.formatPercent(from) + " \u{2192} " + Money.formatPercent(to)))
                }
                return make("Rate change approved", rate(d.rate))
            case "rate_change.reject": return make("Rate change rejected", rate(d.rate))
            case "bank.settings":
                switch d.allowNewUsers {
                case true?: return make("Registration opened")
                case false?: return make("Registration closed")
                case nil: return make("Bank setting changed")
                }
            case "account.interest_bearing":
                switch d.interestBearing {
                case true?: return make("Interest turned on", .text("On"))
                case false?: return make("Interest turned off", .text("Off"))
                case nil: return make("Interest changed")
                }
            case "statements.send": return make("Statements requested", month())

            // MARK: sign-in and a manager's change to a decided request
            case "auth.sign_in": return make("Signed in")
            case "auth.sign_in_refused", "login_denied": return make("Sign-in refused", nil, typed(d.email))
            case "withdrawal_request.reopen": return make("Request reopened", money(nil), typed(d.reason))
            case "withdrawal_request.cancel_by_manager": return make("Request cancelled by banker", money(nil), typed(d.reason))

            // MARK: copied from the old bank (event_type)
            case "login_success": return make("Signed in")
            case "login_failure": return make("Sign-in failed")
            case "logout": return make("Signed out")
            case "transaction_edited": return make("Entry edited")
            case "transaction_deleted": return make("Entry deleted", money(nil))
            case "user_updated": return make("Account updated")
            case "config_updated": return make("Bank setting changed")
            case "cloud_function_executed":
                switch d.functionName {
                case "calculateInterest"?: return make("Monthly interest run")
                case "sendMonthlyStatements"?: return make("Statements sent")
                default: return make("Bank job run")
                }
            case "profile_updated": return make("Profile updated")
            case "unauthorized_access_attempt", "permission_denied": return make("Permission refused")
            case "account_merged": return make("Accounts merged")
            default:
                let raw = entry.action.trimmingCharacters(in: .whitespacesAndNewlines)
                return make(raw.isEmpty ? ActivityText.unknownActivity : entry.action)
            }
        }

        /// A manual entry, an interest payment, or an old transaction.
        func created(_ make: (String, ActivityValue?, String?) -> ActivityRowText) -> ActivityRowText {
            func custom(_ defaults: String...) -> String? { ActivityText.typedDescription(d, defaults: defaults) }
            switch d.entryType?.lowercased() {
            case "interest": return make("Interest paid", money(.credit), nil)
            case "deposit": return make("Deposit", money(.credit), custom("Deposit"))
            case "withdrawal": return make("Withdrawal", money(.debit), custom("Withdrawal"))
            case "service_charge": return make("Service charge", money(.debit), custom("Service charge"))
            case "bankfee": return make("Bank fee", money(.debit), nil)
            default: return make("Entry added", money(nil), custom())
            }
        }

        /// "Dec 2026", or nil when the entry has no valid year and month.
        func month() -> ActivityValue? {
            guard let y = d.year, let m = d.month, (1...12).contains(m) else { return nil }
            let short = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
            return .text("\(short[m - 1]) \(y)")
        }
    }
}
