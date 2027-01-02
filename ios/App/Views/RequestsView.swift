import SwiftUI
import BankCore

/// The manager's Requests tab (design: manager_requests_mobile and its empty, loading and error states).
struct RequestsView: View {
    let model: RequestsModel
    let reads: BankReading
    @State private var sheet: RequestActionSheetModel?
    @State private var releasing: String?
    #if DEBUG
    @State private var debugTriedApprove = false
    #endif
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        // A List, not a ScrollView: swipe actions exist only on List rows. Every row goes through `requestsRow`, which takes
        // the list's own look away, and is a row of its own (a stack around the completed requests would lose their swipe).
        List {
            HStack(alignment: .firstTextBaseline) {
                Text("Requests")
                    .textStyle(Theme.Typography.headlineLgMobile)
                    .foregroundStyle(Theme.onSurface)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if case .loaded(let all) = model.items, !all.isEmpty {
                    Text("Oldest first").textStyle(Theme.Typography.labelMd).foregroundStyle(Theme.onSurfaceVariant)
                }
            }
            .requestsRow()
            LoadableContent(state: model.items, isEmpty: { $0.isEmpty }, errorTitle: "Couldn't load requests",
                            retry: model.retry,
                            loading: { skeleton },
                            empty: {
                                // Requests that could not be read are not "nothing waiting": the line below says so instead.
                                if model.unreadableRequestsText == nil, model.unreadableRateChangesText == nil {
                                    EmptyStateView(symbol: "checkmark.circle", title: "Nothing waiting.",
                                                   message: "Withdrawal requests and rate changes will appear here.", tint: Theme.green)
                                }
                            }) { items in
                ForEach(items, id: \.id) { item in card(item) }
            }
            .requestsRow()                                          // reaches each row of whichever state is shown
            if let unreadable = model.unreadableRequestsText {
                unreadableLine(unreadable).accessibilityIdentifier("unreadable-requests").requestsRow()
            }
            if let unreadable = model.unreadableRateChangesText {
                unreadableLine(unreadable).accessibilityIdentifier("unreadable-rate-proposals").requestsRow()
            }
            if model.identity.role == .manager {
                CompletedRequestsSection(model: model, onAction: { item, action in
                    open(action, request: item.request, owner: item.owner)
                })
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .environment(\.defaultMinListRowHeight, 0)
        .contentMargins(.vertical, Theme.Spacing.gutterSm, for: .scrollContent)     // with the rows' own half gap: gutterLg
        .background(Theme.surface)
        .onAppear {
            model.refreshCompletedIfStale()
            #if DEBUG
            if DebugLaunch.arguments.contains("-requestsShowCompleted") { model.showsCompleted = true }   // screenshots only
            #endif
        }
        #if os(iOS)
        .refreshable { await model.refreshCompleted() }
        #endif
        .alert("Decide differently?", isPresented: releasingBinding) {
            Button("Decide differently") { if let id = releasing { model.releaseDecision(id) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(RequestsModel.releaseWarning)
        }
        .sheet(item: $sheet) { model in
            RequestActionSheet(model: model)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .presentationBackground(Theme.surfaceContainer)
                .presentationCornerRadius(Theme.Radius.xl)
        }
        #if DEBUG
        .onChange(of: model.items) { _, value in debugActions(value) }
        #endif
    }

    private var releasingBinding: Binding<Bool> {
        Binding(get: { releasing != nil }, set: { if !$0 { releasing = nil } })
    }

    private func unreadableLine(_ text: String) -> some View {
        Text(text)
            .textStyle(Theme.Typography.labelSm)
            .foregroundStyle(Theme.onSurfaceVariant)
            .padding(.horizontal, Theme.Spacing.gutterXs)
    }

    private var skeleton: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.gutterMd) {
            HStack { SkeletonBar(width: 96, height: 20); Spacer(); SkeletonBar(width: 72, height: 20) }
            SkeletonBar(width: 148, height: 18)
            HStack(spacing: Theme.Spacing.gutterMd) {
                SkeletonBar(height: 44).frame(maxWidth: .infinity)
                SkeletonBar(height: 44).frame(maxWidth: .infinity)
            }
        }
        .padding(Theme.Spacing.gutterLg)
        .card()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading")
    }

    @ViewBuilder private func card(_ item: RequestsModel.Item) -> some View {
        switch item {
        case .withdrawal(let request, let owner):
            RequestCard(request: request, owner: owner, model: model,
                        onApprove: { open(.approve, request: request, owner: owner) },
                        onReject: { open(.reject, request: request, owner: owner) },
                        onRelease: { releasing = request.id })
        case .rateChange(let change):
            RateChangeCard(change: change, model: model,
                           onApprove: { openRate(.approveRate, change) },
                           onReject: { openRate(.rejectRate, change) },
                           onRelease: { releasing = change.id })
        }
    }

    private func open(_ action: RequestActionSheetModel.Action, request: WithdrawalRequest, owner: Account?) {
        sheet = RequestActionSheetModel(action: action, request: request, owner: owner, requests: model, reads: reads)
    }

    private func openRate(_ action: RequestActionSheetModel.Action, _ change: RateChange) {
        sheet = RequestActionSheetModel(action: action, change: change, requests: model, reads: reads)
    }

    #if DEBUG
    /// `-requestsApprove` / `-requestsReject` (screenshots only): open the approve or reject sheet for the first request.
    private func debugActions(_ value: Loadable<[RequestsModel.Item]>) {
        guard case .loaded(let all) = value, sheet == nil, releasing == nil else { return }
        let args = DebugLaunch.arguments
        if args.contains("-requestsFailApprove") {      // the wrapped calls fail Approve with `internal`: show the kept decision
            if !debugTriedApprove, let first = all.first(where: { if case .withdrawal = $0 { return true } else { return false } }),
               case .withdrawal(let r, _) = first {
                debugTriedApprove = true
                let m = model
                Task { await m.approve(r); if args.contains("-requestsRelease") { releasing = r.id } }
            }
            return
        }
        for item in all {
            guard case .withdrawal(let r, let o) = item else { continue }
            if args.contains("-requestsApprove") { open(.approve, request: r, owner: o) }
            if args.contains("-requestsReject") { open(.reject, request: r, owner: o) }
            break
        }
    }
    #endif
}

extension View {
    /// The look of every row of the Requests list: the page margin, the centred 640-point column, and none of the list's own
    /// insets, separators or background. Half the gap to the next row is above and half below, so that the swipe buttons,
    /// which are as tall as the row, sit level with its card.
    func requestsRow(gapAbove: CGFloat = Theme.Spacing.gutterLg, gapBelow: CGFloat = Theme.Spacing.gutterLg) -> some View {
        self
            .padding(.horizontal, Theme.Spacing.pageMargin)
            .padding(.top, gapAbove / 2)
            .padding(.bottom, gapBelow / 2)
            .frame(maxWidth: 640, alignment: .leading)
            .frame(maxWidth: .infinity)
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
    }
}

/// Soft red action (design: the reverse sheet's button).
struct DestructiveButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .textStyle(Theme.Typography.labelLg)
            .foregroundStyle(Theme.onSoftRed)
            .frame(maxWidth: .infinity)
            .padding(.vertical, Theme.Spacing.gutterMd)
            .frame(minHeight: 50)
            .background(Theme.softRed.opacity(isEnabled ? 1 : 0.4), in: RoundedRectangle(cornerRadius: Theme.Radius.lg))
            .opacity(configuration.isPressed ? 0.85 : 1)
    }
}

#if DEBUG
#Preview("Queue") {
    RequestsView(model: previewModel(.normal), reads: PreviewBank(.normal))
}
#Preview("Loading") {
    RequestsView(model: previewModel(.loading), reads: PreviewBank(.loading))
}
#Preview("Error") {
    RequestsView(model: previewModel(.failing), reads: PreviewBank(.failing))
}
@MainActor private func previewModel(_ mode: PreviewBank.Mode) -> RequestsModel {
    let bank = PreviewBank(mode)
    let m = RequestsModel(identity: PreviewBank.pat, reads: bank, calls: bank)
    m.start()
    return m
}
#endif
