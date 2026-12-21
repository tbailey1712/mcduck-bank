import SwiftUI
import BankCore

/// Full history, grouped by month, paged (design: member_transactions_*). Tapping a row opens the entry in a sheet.
struct TransactionsView: View {
    let model: TransactionsModel
    /// Set for a manager: entries that can be reversed get a "Reverse" action in their detail.
    var reverse: ReverseSupport?
    @State private var selected: LedgerRow?
    @State private var sentinelVisible = false
    @State private var isRefreshing = false
    #if DEBUG
    @State private var debugDone = false
    #endif
    @Environment(\.dynamicTypeSize) private var typeSize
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
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Spacing.section) {
                    HStack {
                        Text("Transactions")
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
                    LoadableContent(state: model.sections, isEmpty: { _ in model.isEmpty },
                                    errorTitle: "Couldn't load transactions", retry: model.retry,
                                    loading: { SkeletonRows(rows: 3) },
                                    empty: {
                                        // A manager looking at someone else's account must not be told "your".
                                        EmptyStateView(symbol: "list.bullet.rectangle.portrait", title: "No transactions yet",
                                                       message: model.identity.uid == model.accountUid
                                                           ? "Your deposits, withdrawals, and monthly interest will appear here."
                                                           : "Deposits, withdrawals, and monthly interest will appear here.")
                                    }) { sections in
                        // Lazy: a row's onAppear means it scrolled into view, so only the first page loads until then.
                        LazyVStack(alignment: .leading, spacing: Theme.Spacing.section) {
                            ForEach(sections) { section in sectionView(section) }
                            footer.id("footer")
                            // The next page is read when this reaches the screen (and again if a page leaves it still there).
                            Color.clear.frame(height: 1).id("end")
                                .onAppear { sentinelVisible = true; loadNext() }
                                .onDisappear { sentinelVisible = false }
                                .onChange(of: model.rowCount) { _, _ in if sentinelVisible { loadNext() } }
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
            .refreshable { await model.refresh() }
            .sheet(item: $selected) { row in
                EntryDetailView(detail: model.detail(for: row), onClose: { selected = nil },
                                reverse: model.canReverse(row) ? reverse : nil,
                                onReversed: { selected = nil })
                    .macSheetSize(height: 560)
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
                    .presentationBackground(Theme.surfaceContainer)
                    .presentationCornerRadius(Theme.Radius.xl)
            }
            #if DEBUG
            .onChange(of: model.sections) { _, value in debugActions(value, proxy) }
            // `-showRowCount` (screenshots only): how many rows are loaded, to show that paging is lazy.
            .overlay(alignment: .topTrailing) {
                if DebugLaunch.arguments.contains("-showRowCount") {
                    Text("\(model.rowCount) rows loaded").font(.caption2).padding(4).background(.black.opacity(0.7)).padding(.top, 48)
                }
            }
            #endif
        }
    }

    private func sectionView(_ section: MonthSection) -> some View {
        return VStack(alignment: .leading, spacing: Theme.Spacing.gutterSm) {
            Text(section.title)
                .textStyle(Theme.Typography.labelMd)
                .foregroundStyle(Theme.onSurfaceVariant)
                .padding(.horizontal, Theme.Spacing.gutterXs)
                .accessibilityAddTraits(.isHeader)
            VStack(spacing: 0) {
                ForEach(section.rows) { row in
                    Button { selected = row } label: { LedgerRowView(row: row, style: .history) }
                        .buttonStyle(.plain)
                        .accessibilityHint("Shows the details")
                    if row.id != section.rows.last?.id { Divider().overlay(Theme.outlineVariant) }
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

    /// Under the list: a retry row after a failed page, a spinner while loading, "Load more", and, when some entries
    /// could not be read, one plain line saying so.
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
            if model.hasSkippedRows {
                Text(TransactionsModel.skippedNotice)
                    .textStyle(Theme.Typography.labelSm)
                    .foregroundStyle(Theme.onSurfaceVariant)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, Theme.Spacing.gutterSm)
    }

    #if DEBUG
    /// Screenshot launch arguments: `-openFirstEntry`, `-openEntry <n>` (n-th row, from 0) open the entry sheet once the first
    /// page has arrived; `-scrollToEnd` scrolls to the bottom of the list.
    private func debugActions(_ value: Loadable<[MonthSection]>, _ proxy: ScrollViewProxy) {
        guard case .loaded(let sections) = value else { return }
        let args = DebugLaunch.arguments
        let rows = sections.flatMap(\.rows)
        var index: Int?
        if args.contains("-openFirstEntry") { index = 0 }
        if let i = args.firstIndex(of: "-openEntry"), i + 1 < args.count { index = Int(args[i + 1]) }
        if let index, !debugDone, selected == nil, rows.indices.contains(index) {
            debugDone = true
            Task { try? await Task.sleep(nanoseconds: 400_000_000); selected = rows[index] }
        }
        if args.contains("-scrollToEnd") {
            Task { try? await Task.sleep(nanoseconds: 400_000_000); proxy.scrollTo("end", anchor: .bottom) }
        }
    }
    #endif
}

#if DEBUG
private struct TransactionsPreview: View {
    @State private var model: TransactionsModel
    init(_ mode: PreviewBank.Mode) {
        _model = State(initialValue: TransactionsModel(identity: PreviewBank.robin, accountUid: "member-1", reads: PreviewBank(mode)))
    }
    var body: some View { TransactionsView(model: model).onAppear { model.start() } }
}

#Preview("History") { TransactionsPreview(.history) }
#Preview("Empty") { TransactionsPreview(.empty) }
#Preview("Loading") { TransactionsPreview(.loading) }
#Preview("Error") { TransactionsPreview(.failing) }

#Preview("Entry, reversal") {
    let row = LedgerRow(id: "r", userId: "member-1", amount: Cents(value: 1_200), direction: .credit, type: .reversal, rawType: "reversal",
                        description: "Paid in cash by Pat", timestamp: Date(), businessDate: "2026-11-19", transferId: "t",
                        balanceAfter: Cents(value: 98_854), requestId: nil, reverses: "w", reversedBy: nil)
    let model = TransactionsModel(identity: PreviewBank.robin, accountUid: "member-1", reads: PreviewBank(.history))
    return EntryDetailView(detail: model.detail(for: row), onClose: {})
}
#endif
