import SwiftUI
import BankCore

/// The manager's Activity tab (design: manager_activity_mobile and its empty, loading and error states): what happened in the
/// bank, newest first, one row per entry (title, who and when, "By:" the doer, a value, a quoted note) like a Recent row, under a Central-time
/// day header. Read only. Pages in as the end comes into view, with an explicit "Load more" and a Retry row after a failed page.
struct ActivityView: View {
    let model: ActivityModel
    @State private var sentinelVisible = false
    @State private var isRefreshing = false
    @Environment(\.horizontalSizeClass) private var sizeClass

    /// Pull to refresh does not exist on the Mac (and is awkward with a keyboard on iPad): a button, also Cmd-R.
    private var showsRefreshButton: Bool {
        #if os(macOS)
        true
        #else
        sizeClass == .regular
        #endif
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.section) {
                HStack {
                    Text("Activity")
                        .textStyle(Theme.Typography.headlineLgMobile)
                        .foregroundStyle(Theme.onSurface)
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    if showsRefreshButton {
                        Button {
                            isRefreshing = true
                            Task { await model.refresh(); isRefreshing = false }
                        } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                            .keyboardShortcut("r", modifiers: .command)
                            .disabled(isRefreshing)
                    }
                }
                if let error = model.refreshError {
                    Text("Couldn't refresh. " + ErrorStateView.message(for: error))
                        .textStyle(Theme.Typography.labelSm)
                        .foregroundStyle(Theme.softRed)
                }
                if model.namesUnavailable {
                    Text(ActivityModel.namesNotice)
                        .textStyle(Theme.Typography.labelSm)
                        .foregroundStyle(Theme.onSurfaceVariant)
                }
                LoadableContent(state: model.days, isEmpty: { _ in model.isEmpty },
                                errorTitle: "Couldn't load activity", retry: model.retry,
                                loading: { SkeletonRows(rows: 3) },
                                empty: {
                                    EmptyStateView(symbol: "clock.arrow.circlepath", title: "No activity yet",
                                                   message: "Approvals, deposits, and rate changes will be recorded here.")
                                }) { days in
                    // Lazy: an entry's onAppear means it scrolled into view, so only the first page loads until then.
                    LazyVStack(alignment: .leading, spacing: Theme.Spacing.section) {
                        ForEach(days) { day in dayView(day) }
                        footer.id("footer")
                        // The next page is read when this reaches the screen (and again if a page leaves it still there).
                        Color.clear.frame(height: 1)
                            .onAppear { sentinelVisible = true; loadNext() }
                            .onDisappear { sentinelVisible = false }
                            .onChange(of: model.entryCount) { _, _ in if sentinelVisible { loadNext() } }
                    }
                }
            }
            .padding(.horizontal, Theme.Spacing.pageMargin)
            .padding(.vertical, Theme.Spacing.gutterLg)
            .frame(maxWidth: 640)
            .frame(maxWidth: .infinity)
        }
        .background(Theme.surface)
        .onAppear { model.start() }
        .onDisappear { model.stop() }   // the names listener and any read in flight end with the screen; coming back reads again
        .refreshable { await model.refresh() }
        #if DEBUG
        // `-showRowCount` (screenshots only): how many entries are loaded, to show that paging is lazy.
        .overlay(alignment: .topTrailing) {
            if DebugLaunch.arguments.contains("-showRowCount") {
                Text("\(model.entryCount) entries loaded").font(.caption2).padding(4).background(.black.opacity(0.7)).padding(.top, 48)
            }
        }
        #endif
    }

    private func dayView(_ day: ActivityDay) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.gutterSm) {
            Text(day.title)
                .textStyle(Theme.Typography.labelMd)
                .foregroundStyle(Theme.onSurfaceVariant)
                .padding(.horizontal, Theme.Spacing.gutterXs)
                .accessibilityAddTraits(.isHeader)
            VStack(spacing: 0) {
                ForEach(day.items) { item in
                    ActivityRow(item: item)
                    if item.id != day.items.last?.id { Divider().overlay(Theme.outlineVariant) }
                }
            }
            .card()
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.lg))
        }
    }

    private func loadNext() {
        guard model.loadMoreError == nil else { return }   // after a failure only the Retry row asks again
        Task { await model.loadMore() }
    }

    /// Under the list: a retry row after a failed page, a spinner while loading, "Load more", and, when some entries could
    /// not be read, one plain line saying so.
    @ViewBuilder private var footer: some View {
        VStack(spacing: Theme.Spacing.gutterMd) {
            if let error = model.loadMoreError {
                VStack(spacing: Theme.Spacing.gutterSm) {
                    Text("Couldn't load more. " + ErrorStateView.message(for: error))
                        .textStyle(Theme.Typography.bodyMd)
                        .foregroundStyle(Theme.onSurfaceVariant)
                        .multilineTextAlignment(.center)
                    Button { Task { await model.loadMore() } } label: {
                        Label("Retry", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(SecondaryButtonStyle())
                }
            } else if model.isLoadingMore {
                ProgressView().tint(Theme.gold)
                    .accessibilityLabel("Loading more")
            } else if model.hasMore {
                Button("Load more") { Task { await model.loadMore() } }
                    .buttonStyle(SecondaryButtonStyle())
            }
            if model.hasSkippedEntries {
                Text(ActivityModel.skippedNotice)
                    .textStyle(Theme.Typography.labelSm)
                    .foregroundStyle(Theme.onSurfaceVariant)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, Theme.Spacing.gutterSm)
    }
}

/// One entry drawn like a Recent row: the title, then who and when, then "By:" the doer (when not already named), then a quoted
/// note when a person typed one; the money, rate
/// or On/Off on the right. A single element for VoiceOver, reading the full sentence.
private struct ActivityRow: View {
    let item: ActivityItem
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Group {
            if typeSize.isAccessibilitySize {
                // As in a Recent row: no room beside the title, so the value goes under the text.
                VStack(alignment: .leading, spacing: Theme.Spacing.gutterSm) {
                    textColumn
                    if let value = item.value { valueView(value) }
                }
            } else {
                HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.gutterMd) {
                    textColumn
                    Spacer(minLength: Theme.Spacing.gutterSm)
                    if let value = item.value { valueView(value).layoutPriority(1) }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Theme.Spacing.gutterLg)
        .padding(.vertical, Theme.Spacing.gutterMd)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(item.spoken)
    }

    private var textColumn: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.gutterXs) {
            Text(item.title)
                .textStyle(Theme.Typography.titleMd)
                .foregroundStyle(item.tone.color)
            Text(item.subtitle)
                .textStyle(Theme.Typography.labelSm)
                .foregroundStyle(Theme.onSurfaceVariant)
                .monospacedDigit()
            if let by = item.byLine {
                Text(by)
                    .textStyle(Theme.Typography.labelSm)
                    .foregroundStyle(Theme.onSurfaceVariant)
                    .monospacedDigit()
            }
            if let note = item.note {
                Text("\u{201C}\(note)\u{201D}")
                    .textStyle(Theme.Typography.labelSm)
                    .foregroundStyle(Theme.onSurfaceVariant)
            }
        }
    }

    @ViewBuilder private func valueView(_ value: ActivityValue) -> some View {
        let color = item.tone.color
        switch value {
        case .money(let cents, .credit?):
            MoneyText(cents, direction: .credit).textStyle(Theme.Typography.titleMd).foregroundStyle(color)
                .lineLimit(1).minimumScaleFactor(0.5)
        case .money(let cents, .debit?):
            MoneyText(cents, direction: .debit).textStyle(Theme.Typography.titleMd).foregroundStyle(color)
                .lineLimit(1).minimumScaleFactor(0.5)
        case .money(let cents, nil):
            MoneyText(cents).textStyle(Theme.Typography.titleMd).foregroundStyle(color)
                .lineLimit(1).minimumScaleFactor(0.5)
        case .text(let text):
            Text(text).textStyle(Theme.Typography.titleMd).foregroundStyle(color)
                .lineLimit(1).minimumScaleFactor(0.5)
        }
    }
}

#if DEBUG
private struct ActivityPreview: View {
    @State private var model: ActivityModel
    init(_ mode: PreviewBank.Mode) { _model = State(initialValue: ActivityModel(reads: PreviewBank(mode))) }
    var body: some View { ActivityView(model: model).onAppear { model.start() } }
}

#Preview("List") { ActivityPreview(.normal) }
#Preview("Empty") { ActivityPreview(.empty) }
#Preview("Loading") { ActivityPreview(.loading) }
#Preview("Error") { ActivityPreview(.failing) }
#endif
