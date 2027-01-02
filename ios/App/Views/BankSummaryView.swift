import SwiftUI
import BankCore

/// The manager's Home: the bank as a whole, for customers only. Held for customers, this month and all time, what is
/// waiting on the manager, and the newest customer entries (five, then ten more each time "Show more" is used). No Request button.
struct BankSummaryView: View {
    let model: BankSummaryModel
    /// Both "Waiting on you" lines switch to the Requests section.
    var onOpenRequests: () -> Void = {}
    @State private var selected: LedgerRow?
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.section) {
                header
                heldCard
                totalsCard
                waitingSection
                recentSection
            }
            .padding(.horizontal, Theme.Spacing.pageMargin)
            .padding(.vertical, Theme.Spacing.gutterLg)
            .frame(maxWidth: 640)
            .frame(maxWidth: .infinity)
        }
        .background(Theme.surface)
        .sheet(item: $selected) { row in
            EntryDetailView(detail: model.detail(for: row), onClose: { selected = nil })
                .macSheetSize(height: 560)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .presentationBackground(Theme.surfaceContainer)
                .presentationCornerRadius(Theme.Radius.xl)
        }
    }

    // MARK: Header

    private var header: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: Theme.Spacing.gutterXs))
                                                  : AnyLayout(HStackLayout(alignment: .firstTextBaseline))
        return layout {
            Text("McDuck Bank").textStyle(Theme.Typography.headlineMd).foregroundStyle(Theme.onSurface)
                .accessibilityAddTraits(.isHeader)
            if !typeSize.isAccessibilitySize { Spacer() }
            if let rate = model.headerRateText {
                Text(rate).textStyle(Theme.Typography.labelMd).foregroundStyle(Theme.onSurfaceVariant).monospacedDigit()
            }
        }
    }

    // MARK: Held for customers

    @ViewBuilder private var heldCard: some View {
        switch model.held {
        case .loading:
            VStack(alignment: .leading, spacing: Theme.Spacing.gutterMd) {
                SkeletonBar(width: 120, height: 16)
                SkeletonBar(width: 176, height: 40)
                SkeletonBar(width: 80, height: 16)
            }
            .padding(Theme.Spacing.gutterXl)
            .frame(maxWidth: .infinity, alignment: .leading)
            .card()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Loading what the bank holds for customers")
        case .failed(let error):
            ErrorStateView(title: "Couldn't load the balances", message: ErrorStateView.message(for: error), retry: model.retry)
        case .loaded(let held):
            VStack(alignment: .leading, spacing: Theme.Spacing.gutterXs) {
                Text("Held for customers").textStyle(Theme.Typography.labelMd).foregroundStyle(Theme.onSurfaceVariant)
                MoneyText(held.total)
                    .textStyle(Theme.Typography.displayLgMobile)
                    .foregroundStyle(Theme.gold)
                    .lineLimit(1)
                    .minimumScaleFactor(0.3)
                Text(held.customers == 1 ? "1 customer" : "\(held.customers) customers")
                    .textStyle(Theme.Typography.bodyMd).foregroundStyle(Theme.onSurfaceVariant)
            }
            .padding(Theme.Spacing.gutterXl)
            .frame(maxWidth: .infinity, alignment: .leading)
            .card()
            .accessibilityElement(children: .combine)
        }
    }

    // MARK: This month / all time

    @ViewBuilder private var totalsCard: some View {
        switch model.totals {
        case .loading:
            SkeletonRows(rows: 3)
        case .failed(let error):
            ErrorStateView(title: "Couldn't load the totals", message: ErrorStateView.message(for: error), retry: model.retry)
        case .loaded(let totals):
            VStack(spacing: 0) {
                tableRow("", "This month", "All time", header: true)
                tableRow("Deposits", totals.month.deposits, totals.allTime.deposits, tone: .moneyIn)
                Divider().overlay(Theme.outlineVariant)
                tableRow("Withdrawals", totals.month.withdrawals, totals.allTime.withdrawals, tone: .moneyOut)
                Divider().overlay(Theme.outlineVariant)
                tableRow("Interest", totals.month.interest, totals.allTime.interest, tone: .interest)
                if model.showsFees {
                    Divider().overlay(Theme.outlineVariant)
                    tableRow("Fees", totals.month.fees, totals.allTime.fees, tone: .moneyOut)
                }
            }
            .padding(.vertical, Theme.Spacing.gutterXs)
            .card()
        }
    }

    /// A zero amount keeps the plain colour, judged per column.
    private func tableRow(_ label: String, _ month: Cents, _ allTime: Cents, tone: EntryTone) -> some View {
        tableRow(label, Money.format(month), Money.format(allTime),
                 monthTone: month.value == 0 ? nil : tone, allTimeTone: allTime.value == 0 ? nil : tone, spoken: "\(label), this month \(DisplayText.spoken(month)), all time \(DisplayText.spoken(allTime))")
    }

    private func tableRow(_ label: String, _ month: String, _ allTime: String, header: Bool = false,
                          monthTone: EntryTone? = nil, allTimeTone: EntryTone? = nil, spoken: String? = nil) -> some View {
        let defaultColor = header ? Theme.onSurfaceVariant : Theme.onSurface
        return Group {
            if typeSize.isAccessibilitySize {
                // At large text the values go under their label, leading-aligned, each with its column name; the column header row is not needed.
                if !header {
                    VStack(alignment: .leading, spacing: Theme.Spacing.gutterXs) {
                        Text(label).textStyle(Theme.Typography.titleMd).foregroundStyle(Theme.onSurface)
                        Text("This month: \(month)").foregroundStyle(monthTone?.color ?? Theme.onSurface)
                        Text("All time: \(allTime)").foregroundStyle(allTimeTone?.color ?? Theme.onSurface)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.gutterMd) {
                    Text(label).textStyle(Theme.Typography.titleMd).foregroundStyle(Theme.onSurface)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(month).foregroundStyle(monthTone?.color ?? defaultColor).frame(minWidth: 84, alignment: .trailing)
                    Text(allTime).foregroundStyle(allTimeTone?.color ?? defaultColor).frame(minWidth: 96, alignment: .trailing)
                }
            }
        }
        .textStyle(header ? Theme.Typography.labelSm : Theme.Typography.titleMd)
        .foregroundStyle(header ? Theme.onSurfaceVariant : Theme.onSurface)
        .monospacedDigit()
        .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
        .minimumScaleFactor(0.6)
        .padding(.horizontal, header && typeSize.isAccessibilitySize ? 0 : Theme.Spacing.gutterLg)
        .padding(.vertical, header && typeSize.isAccessibilitySize ? 0 : Theme.Spacing.gutterSm)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken ?? "")
        .accessibilityHidden(header)
    }

    // MARK: Waiting on you

    private var waitingSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.gutterSm) {
            sectionTitle("Waiting on you")
            switch model.waiting {
            case .loading:
                SkeletonRows(rows: 2)
            case .failed(let error):
                ErrorStateView(title: "Couldn't load what is waiting", message: ErrorStateView.message(for: error), retry: model.retry)
            case .loaded(let w):
                let unreadable = model.unreadableWaitingTexts
                if w.requests == 0 && w.rateProposals == 0 && unreadable.requests == nil && unreadable.rateProposals == nil {
                    Text("Nothing waiting.")
                        .textStyle(Theme.Typography.bodyMd).foregroundStyle(Theme.onSurfaceVariant)
                        .padding(.horizontal, Theme.Spacing.gutterXs)
                } else if w.requests > 0 || w.rateProposals > 0 {
                    VStack(spacing: 0) {
                        if w.requests > 0 {
                            waitingLine((w.requests == 1 ? "1 request" : "\(w.requests) requests") + " · " + Money.format(w.requestsTotal),
                                        spoken: (w.requests == 1 ? "1 request" : "\(w.requests) requests") + ", " + DisplayText.spoken(w.requestsTotal))
                        }
                        if w.requests > 0 && w.rateProposals > 0 { Divider().overlay(Theme.outlineVariant) }
                        if w.rateProposals > 0 {
                            let text = w.rateProposals == 1 ? "1 rate proposal" : "\(w.rateProposals) rate proposals"
                            waitingLine(text, spoken: text)
                        }
                    }
                    .card()
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.lg))
                }
                ForEach([unreadable.requests, unreadable.rateProposals].compactMap { $0 }, id: \.self) { line in
                    Text(line)
                        .textStyle(Theme.Typography.labelSm)
                        .foregroundStyle(Theme.onSurfaceVariant)
                        .padding(.horizontal, Theme.Spacing.gutterXs)
                }
            }
        }
    }

    private func waitingLine(_ text: String, spoken: String) -> some View {
        Button(action: onOpenRequests) {
            HStack {
                Text(text).textStyle(Theme.Typography.titleMd).foregroundStyle(Theme.onSurface).monospacedDigit()
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(Theme.onSurfaceVariant).accessibilityHidden(true)
            }
            .padding(.horizontal, Theme.Spacing.gutterLg)
            .padding(.vertical, Theme.Spacing.gutterMd)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(spoken)
        .accessibilityHint("Opens Requests")
    }

    // MARK: Recent activity

    private var recentSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.gutterSm) {
            sectionTitle("Recent activity")
            LoadableContent(state: model.recent, isEmpty: { $0.isEmpty },
                            errorTitle: "Couldn't load recent activity", retry: model.retry,
                            loading: { SkeletonRows(rows: 3) },
                            empty: {
                                EmptyStateView(symbol: "wallet.bifold", title: "No activity yet",
                                               message: "Deposits, withdrawals, and monthly interest will appear here.")
                            }) { items in
                VStack(spacing: 0) {
                    ForEach(Array(items.enumerated()), id: \.element.row.id) { index, item in
                        if index > 0 { Divider().overlay(Theme.outlineVariant) }
                        Button { selected = item.row } label: { recentRow(item) }
                            .buttonStyle(.plain)
                            .accessibilityLabel("\(item.name), \(item.row.spokenSummary)")
                            .accessibilityHint("Shows the entry")
                    }
                    if model.canShowMoreRecent || model.isLoadingMoreRecent {
                        Divider().overlay(Theme.outlineVariant)
                        if let error = model.moreRecentError {
                            Text(ErrorStateView.message(for: error)).textStyle(Theme.Typography.labelMd).foregroundStyle(Theme.softRed)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.horizontal, Theme.Spacing.gutterLg)
                                .padding(.top, Theme.Spacing.gutterMd)
                        }
                        showMoreButton
                    }
                }
                .card()
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.lg))
            }
        }
    }

    private var showMoreButton: some View {
        Button { model.showMoreRecent() } label: {
            Group {
                if model.isLoadingMoreRecent {
                    ProgressView().controlSize(.small)
                } else {
                    Text("Show more").textStyle(Theme.Typography.labelLg).foregroundStyle(Theme.gold)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(model.isLoadingMoreRecent)
        .accessibilityLabel(model.isLoadingMoreRecent ? "Loading more activity" : "Show more activity")
    }

    private func recentRow(_ item: BankSummaryModel.RecentItem) -> some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: Theme.Spacing.gutterXs))
                                                  : AnyLayout(HStackLayout(spacing: Theme.Spacing.gutterMd))
        return layout {
            VStack(alignment: .leading, spacing: Theme.Spacing.gutterXs) {
                Text(item.name).textStyle(Theme.Typography.titleMd).foregroundStyle(Theme.onSurface).lineLimit(1)
                Text(item.row.displayTitle + (item.row.isReversed ? " · Reversed" : ""))
                    .textStyle(Theme.Typography.labelSm).foregroundStyle(item.row.tone.color).lineLimit(1)
            }
            if !typeSize.isAccessibilitySize { Spacer(minLength: Theme.Spacing.gutterSm) }
            MoneyText(item.row.amount, direction: item.row.direction)
                .textStyle(Theme.Typography.titleMd)
                .foregroundStyle(item.row.tone.color)
                .strikethrough(item.row.isReversed)
                .lineLimit(1)
                .minimumScaleFactor(0.5)
        }
        .padding(.horizontal, Theme.Spacing.gutterLg)
        .padding(.vertical, Theme.Spacing.gutterMd)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text).textStyle(Theme.Typography.titleMd).foregroundStyle(Theme.onSurface)
            .padding(.horizontal, Theme.Spacing.gutterXs)
            .accessibilityAddTraits(.isHeader)
    }
}

#if DEBUG
private struct BankSummaryPreview: View {
    @State private var model: BankSummaryModel
    init(_ mode: PreviewBank.Mode) {
        _model = State(initialValue: BankSummaryModel(identity: PreviewBank.pat, reads: PreviewBank(mode)))
    }
    var body: some View { BankSummaryView(model: model).onAppear { model.start() } }
}

#Preview("Active") { BankSummaryPreview(.normal) }
#Preview("Empty") { BankSummaryPreview(.empty) }
#Preview("Loading") { BankSummaryPreview(.loading) }
#Preview("Error") { BankSummaryPreview(.failing) }
#endif
