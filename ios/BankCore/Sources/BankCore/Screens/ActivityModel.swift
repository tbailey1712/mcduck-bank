import Foundation
import Observation

/// One line of the log, drawn like a Recent row: a title, a small second line, a "By:" line, a value and what a person typed. The plain
/// sentence stays for VoiceOver.
public struct ActivityItem: Equatable, Identifiable, Sendable {
    public let id: String
    public let sentence: String
    /// "Withdrawal approved"
    public let title: String
    /// Money, a rate, "On"/"Off" or a month; nil when the entry has no value.
    public let value: ActivityValue?
    /// What a person typed, trimmed; nil when there is none.
    public let note: String?
    /// "9:42 AM"
    public let timeText: String
    /// "Pat", "System" or "Someone".
    public let actorLabel: String
    /// "Robin · 9:42 AM". The name is left out when there is no target, or when the target's name is unknown and the target is also
    /// the doer; an unknown target who is not the doer shows "An account".
    public let subtitle: String
    /// "By: Pat"; nil when the doer is the person the subtitle names.
    public let byLine: String?
    /// What kind of entry it is; the app gives each tone one colour.
    public let tone: EntryTone
    /// One element for VoiceOver: what happened, the note when the sentence does not already carry it, and when.
    public var spoken: String {
        if let note, !sentence.contains(note) { return sentence + " " + note + " " + timeText }
        return sentence + " " + timeText
    }
}

/// One Central-time day of the log.
public struct ActivityDay: Equatable, Identifiable, Sendable {
    /// "2026-12-18"
    public let id: String
    /// "Today", "Yesterday" or "Dec 18, 2026".
    public let title: String
    public let items: [ActivityItem]
}

/// The manager's Activity tab: what happened in the bank, newest first, read from the server's audit log. Read only.
///
/// One list from two sources. Entries written by the new server (ordered by `created_at`) come first, a page at a time; when
/// they run out the list continues, inside `loadMore()`, with the archive copied from the old bank (ordered by `timestamp`).
/// The two need separate queries because each shape lacks the other's date field. Names in the sentences come from the
/// accounts listener; if it fails the sentences say "Someone" / "an account" and a notice says why.
@MainActor
@Observable
public final class ActivityModel {
    public static let pageSize = 30
    public static let skippedNotice = "Some entries could not be shown."
    public static let namesNotice = "Names could not be loaded."

    public private(set) var days: Loadable<[ActivityDay]> = .loading
    /// More entries may exist: false only once the archive is exhausted too. Stays true after a failed `loadMore()`.
    public private(set) var hasMore = false
    public private(set) var isLoadingMore = false
    /// The failure of the latest `loadMore()`; the entries stay.
    public private(set) var loadMoreError: BankError?
    /// The failure of the latest refresh; the old entries stay.
    public private(set) var refreshError: BankError?
    /// A page had documents that could not be read: the log is not the whole story.
    public private(set) var hasSkippedEntries = false
    /// The accounts could not be read, so the sentences cannot name people.
    public private(set) var namesUnavailable = false

    /// True only when both sources really answered with nothing (and nothing was unreadable).
    public var isEmpty: Bool {
        if case .loaded(let d) = days { return d.isEmpty && !hasSkippedEntries }
        return false
    }
    /// How many entries are loaded.
    public var entryCount: Int { pager.entries.count }

    /// Where reading has got to. A value, so a read that fails or goes stale never leaves it half changed.
    private struct Pager {
        enum Source { case new, archive }
        var entries: [AuditEntry] = []
        var seen: Set<String> = []
        var source = Source.new
        var cursor: AuditCursor?
        var exhausted = false
        var skipped = 0
    }

    @ObservationIgnored private let reads: BankReading
    @ObservationIgnored private let failures: FailureReporter
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private var pager = Pager()
    @ObservationIgnored private var names: [String: String] = [:]
    @ObservationIgnored private var namesFailed = false
    @ObservationIgnored private var namesListener: Listening?
    /// Identifies the running names listener; it is separate from `generation` because a refresh or retry must not silence it.
    @ObservationIgnored private var namesGeneration = 0
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var started = false
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    /// A first page (start, retry, refresh) is awaited: the old cursor must not be used until it has arrived.
    @ObservationIgnored private var isReloading = false

    public init(reads: BankReading, now: @escaping @Sendable () -> Date = { Date() }, reporter: ErrorReporting = NoOpReporter()) {
        self.reads = reads
        self.failures = FailureReporter(screen: "activity", reporter: reporter)
        self.now = now
    }

    /// Reads the first page and listens for names (once; later calls do nothing until `stop()`).
    public func start() {
        guard !started else { return }
        started = true
        generation += 1
        let gen = generation
        isReloading = true
        refreshError = nil
        listenForNames()
        loadTask = Task { [weak self] in await self?.loadFirstPage(gen) }
    }

    /// Drops whatever is in flight; a page that arrives later is ignored.
    public func stop() {
        guard started else { return }
        started = false
        generation += 1
        isLoadingMore = false
        isReloading = false
        loadTask?.cancel()
        stopListeningForNames()
    }

    /// After a first-page error: back to loading, then the first page again.
    public func retry() {
        guard started else { start(); return }
        generation += 1
        let gen = generation
        isLoadingMore = false
        isReloading = true
        loadTask?.cancel()
        pager = Pager()
        hasMore = false; hasSkippedEntries = false; loadMoreError = nil; refreshError = nil
        days = .loading
        relistenForNamesIfFailed()
        loadTask = Task { [weak self] in await self?.loadFirstPage(gen) }
    }

    /// Pull to refresh: the first page again; the old entries stay on screen until it arrives. After a failed first page this
    /// is the same as `retry()`.
    public func refresh() async {
        guard started else { return }
        if case .loaded = days {} else { retry(); await waitForLoad(); return }
        generation += 1
        let gen = generation
        isLoadingMore = false
        isReloading = true
        loadTask?.cancel()
        refreshError = nil
        relistenForNamesIfFailed()
        var fresh = Pager()
        do {
            try await fill(&fresh)
            guard live(gen) else { return }
            pager = fresh
            hasSkippedEntries = fresh.skipped > 0
            loadMoreError = nil
            isReloading = false
            publish()
        } catch is CancellationError {
            guard live(gen) else { return }
            isReloading = false   // the pull was cancelled: the old entries stay, and that is not an error
        } catch {
            guard live(gen) else { return }
            isReloading = false
            failures.failed(error, action: "refresh")
            refreshError = Self.bankError(error)
        }
    }

    /// The next page, when the last entry appears or "Load more" is pressed (also the retry after a failure). New entries
    /// first; once they run out, the archive. Does nothing while another load is running or when everything is loaded.
    public func loadMore() async {
        guard started, hasMore, !isLoadingMore, !isReloading, case .loaded = days else { return }
        isLoadingMore = true
        loadMoreError = nil
        let gen = generation
        var next = pager
        do {
            try await fill(&next)
            guard live(gen) else { return }
            pager = next
            if next.skipped > 0 { hasSkippedEntries = true }
            publish()
        } catch is CancellationError {
            guard live(gen) else { return }
        } catch {
            guard live(gen) else { return }
            failures.failed(error, action: "loadMore")
            loadMoreError = Self.bankError(error)
        }
        isLoadingMore = false
    }

    /// Lets a test wait for the first-page load that is running.
    func waitForLoad() async {
        while let t = loadTask {
            await t.value
            if loadTask == t { break }
        }
    }

    // MARK: - Private

    private func live(_ gen: Int) -> Bool { gen == generation && started }

    private static func bankError(_ error: Error) -> BankError {
        (error as? BankError) ?? .retryable(code: "unknown", message: "Something went wrong. Try again.")
    }

    private func listenForNames() {
        namesGeneration += 1
        let token = namesGeneration
        namesListener = reads.accounts { [weak self] value in
            MainActor.assumeIsolated {
                guard let self, self.started, token == self.namesGeneration else { return }
                switch value {
                case .loading: return
                case .failed:
                    self.failures.failed(value, action: "names")
                    self.namesFailed = true
                case .loaded(let accounts):
                    self.namesFailed = false
                    var map: [String: String] = [:]
                    for a in accounts {
                        let n = a.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
                        let label = n.isEmpty ? a.email.trimmingCharacters(in: .whitespacesAndNewlines) : n
                        if !label.isEmpty { map[a.id] = label }
                    }
                    self.names = map
                }
                self.namesUnavailable = self.namesFailed && self.names.isEmpty
                if case .loaded = self.days { self.publish() }
            }
        }
    }

    private func stopListeningForNames() {
        namesGeneration += 1
        namesListener?.stop()
        namesListener = nil
    }

    /// A listener that reported an error is finished; Retry and refresh must listen again, or names stay missing until sign-out.
    private func relistenForNamesIfFailed() {
        guard namesFailed else { return }
        stopListeningForNames()
        listenForNames()
    }

    private func loadFirstPage(_ gen: Int) async {
        var fresh = Pager()
        do {
            try await fill(&fresh)
            guard !Task.isCancelled, live(gen) else { return }
            pager = fresh
            hasSkippedEntries = fresh.skipped > 0
            loadMoreError = nil
            isReloading = false
            publish()
        } catch {
            guard !Task.isCancelled, live(gen) else { return }
            isReloading = false
            failures.failed(error, action: "firstPage")
            // A list already on screen (the tab was left and came back) is not blanked by a failed re-read.
            if case .loaded = days { refreshError = Self.bankError(error) } else { days = .failed(Self.bankError(error)) }
        }
    }

    /// Reads pages into `p` until one adds an entry or both sources are used up. A new-entries page that adds nothing, or
    /// is the last, continues straight into the archive; the archive is asked only after the new source says it has no more.
    private func fill(_ p: inout Pager) async throws {
        while !p.exhausted {
            let page = try await reads.auditPage(archive: p.source == .archive, after: p.cursor, limit: Self.pageSize)
            try Task.checkCancellation()
            var added = false
            for e in page.entries where p.seen.insert(e.id).inserted { p.entries.append(e); added = true }
            p.skipped += page.skipped
            failures.skipped(count: page.skipped, details: page.skippedFailures, action: "skipped", fallbackCollection: "audit")
            if let next = page.next {
                p.cursor = next
            } else if p.source == .new {
                p.source = .archive
                p.cursor = nil
            } else {
                p.exhausted = true
            }
            if added { break }
        }
    }

    /// The list as shown: Central days newest first, entries in the order they were loaded.
    private func publish() {
        hasMore = !pager.exhausted
        let current = now()
        let today = CentralDate.string(from: current)
        let yesterday = CentralDate.date(from: today).map { CentralDate.string(from: $0.addingTimeInterval(-86_400)) }
        var order: [String] = []
        var byDay: [String: [ActivityItem]] = [:]
        for e in pager.entries {
            let key = CentralDate.string(from: e.at)
            if byDay[key] == nil { order.append(key) }
            let row = ActivityText.row(for: e, names: names)
            byDay[key, default: []].append(ActivityItem(
                id: e.id, sentence: ActivityText.sentence(for: e, names: names), title: row.title, value: row.value, note: row.note,
                timeText: ActivityText.timeText(e.at), actorLabel: ActivityText.actorLabel(for: e, names: names),
                subtitle: ActivityText.detail(for: e, names: names),
                byLine: ActivityText.byLine(for: e, names: names), tone: row.tone))
        }
        days = .loaded(order.sorted(by: >).map { key in
            let title = key == today ? "Today" : key == yesterday ? "Yesterday" : (DisplayText.longDate(businessDate: key) ?? key)
            return ActivityDay(id: key, title: title, items: byDay[key]!)
        })
    }
}
