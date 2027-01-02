import Foundation

/// Whether the loading screen must stay up so its opening animation can finish, whatever the session has answered.
/// True only for the first loading screen of a cold start: one value serves the whole app, and `finish()` ends it for good.
public struct LaunchIntro: Equatable, Sendable {
    /// How long the animation takes, in seconds.
    public static let duration: TimeInterval = 1.6
    /// How long the first frame stands still before that: iOS fades its launch screen out over it, and two wheels at different
    /// angles would show. `elapsed` is counted from after this.
    public static let handover: TimeInterval = 0.2

    public private(set) var isFinished = false

    public init() {}

    public mutating func finish() { isFinished = true }

    /// `elapsed`: seconds since the animation began. With Reduce Motion there is no animation to wait for.
    public func holds(elapsed: TimeInterval, reduceMotion: Bool) -> Bool {
        !isFinished && !reduceMotion && elapsed < Self.duration
    }
}
