import Foundation

/// What a confirmation page says about one piece of money: before it is sent, or once it was. Words only: the models
/// that send build it from what they send, and it decides nothing.
public struct Receipt: Equatable, Sendable {
    public struct Line: Equatable, Sendable {
        public let label: String
        public let value: String
    }

    public let title: String
    public let amount: Cents
    /// Nil shows the amount without a sign (a request has not moved money).
    public let direction: Direction?
    public let tone: EntryTone
    public let lines: [Line]
    public let notes: [String]

    /// The lines whose value is known: an empty or missing one is left out, never shown blank.
    static func lines(_ all: [(label: String, value: String?)]) -> [Line] {
        all.compactMap { item in
            guard let value = item.value, !value.isEmpty else { return nil }
            return Line(label: item.label, value: value)
        }
    }
}
