import Foundation

/// What kind of thing an entry is; the app gives each tone one colour.
public enum EntryTone: Equatable, Sendable { case moneyIn, moneyOut, asked, correction, void, interest, plain }

extension LedgerRow {
    /// A reversed entry is void; a Reversal row is a correction whichever way it moved the money; interest that credits is
    /// its own tone; anything else follows the direction, so a type the app does not know is still money in or out.
    public var tone: EntryTone {
        if isReversed { return .void }
        if type == .reversal { return .correction }
        if type == .interest && direction == .credit { return .interest }
        return direction == .credit ? .moneyIn : .moneyOut
    }
}
