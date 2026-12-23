import SwiftUI
import BankCore

/// The manager's Requests tab (design: manager_requests_mobile and its empty, loading and error states).
struct RequestsView: View {
    let model: RequestsModel
    @State private var approving: Approval?
    @State private var rejecting: RejectTarget?
    @State private var releasing: String?
    #if DEBUG
    @State private var debugTriedApprove = false
    #endif
    @Environment(\.horizontalSizeClass) private var sizeClass

    private struct RejectTarget: Identifiable {
        let request: WithdrawalRequest
        let owner: Account?
        var id: String { request.id }
    }

    /// What the confirmation names: a withdrawal (person and amount) or a rate change.
    private enum Approval: Identifiable {
        case withdrawal(WithdrawalRequest, Account?)
        case rate(RateChange)
        var id: String {
            switch self {
            case .withdrawal(let r, _): return r.id
            case .rate(let c): return c.id
            }
        }
        var question: String {
            switch self {
            case .withdrawal(let r, let o): return RequestsModel.approveQuestion(r, owner: o)
            case .rate(let c): return RequestsModel.approveRateQuestion(c)
            }
        }
        var detail: String {
            switch self {
            case .withdrawal: return "The money moves now."
            case .rate: return RequestsModel.rateTakesEffectText
            }
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.gutterLg) {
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
                LoadableContent(state: model.items, isEmpty: { $0.isEmpty }, errorTitle: "Couldn't load requests",
                                retry: model.retry,
                                loading: { skeleton },
                                empty: {
                                    EmptyStateView(symbol: "checkmark.circle", title: "Nothing waiting.",
                                                   message: "Withdrawal requests and rate changes will appear here.", tint: Theme.green)
                                }) { items in
                    VStack(spacing: Theme.Spacing.gutterLg) {
                        ForEach(items, id: \.id) { item in card(item) }
                    }
                }
                if let notice = model.ratesNotice {
                    Text(notice)
                        .textStyle(Theme.Typography.labelSm)
                        .foregroundStyle(Theme.onSurfaceVariant)
                        .padding(.horizontal, Theme.Spacing.gutterXs)
                }
            }
            .padding(.horizontal, Theme.Spacing.pageMargin)
            .padding(.vertical, Theme.Spacing.gutterLg)
            .frame(maxWidth: 640)
            .frame(maxWidth: .infinity)
        }
        .background(Theme.surface)
        .alert(approving?.question ?? "", isPresented: approvingBinding, presenting: approving) { approval in
            Button("Approve") { confirm(approval) }
            Button("Cancel", role: .cancel) {}
        } message: { approval in
            Text(approval.detail)
        }
        .alert("Decide differently?", isPresented: releasingBinding) {
            Button("Decide differently") { if let id = releasing { model.releaseDecision(id) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(RequestsModel.releaseWarning)
        }
        .sheet(item: $rejecting) { target in
            let request = target.request
            RejectNoteSheet(request: request, owner: target.owner,
                            onReject: { note in
                                rejecting = nil
                                let model = self.model
                                Task { await model.reject(request, reason: note) }
                            },
                            onClose: { rejecting = nil })
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .presentationBackground(Theme.surfaceContainer)
                .presentationCornerRadius(Theme.Radius.xl)
        }
        #if DEBUG
        .onChange(of: model.items) { _, value in debugActions(value) }
        #endif
    }

    private var approvingBinding: Binding<Bool> {
        Binding(get: { approving != nil }, set: { if !$0 { approving = nil } })
    }

    private var releasingBinding: Binding<Bool> {
        Binding(get: { releasing != nil }, set: { if !$0 { releasing = nil } })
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
                        onApprove: { approving = .withdrawal(request, owner) },
                        onReject: { rejecting = RejectTarget(request: request, owner: owner) },
                        onRelease: { releasing = request.id })
        case .rateChange(let change):
            RateChangeCard(change: change, model: model,
                           onApprove: { approving = .rate(change) },
                           onReject: { let m = model; Task { await m.rejectRate(change) } },
                           onRelease: { releasing = change.id })
        }
    }

    private func confirm(_ approval: Approval) {
        let model = self.model
        switch approval {
        case .withdrawal(let r, _): Task { await model.approve(r) }
        case .rate(let c): Task { await model.approveRate(c) }
        }
    }

    #if DEBUG
    /// `-requestsApprove` / `-requestsReject` (screenshots only): open the confirmation or the note sheet for the first request.
    private func debugActions(_ value: Loadable<[RequestsModel.Item]>) {
        guard case .loaded(let all) = value, approving == nil, rejecting == nil, releasing == nil else { return }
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
            if args.contains("-requestsApprove") { approving = .withdrawal(r, o) }
            if args.contains("-requestsReject") { rejecting = RejectTarget(request: r, owner: o) }
            break
        }
    }
    #endif
}

/// The reject sheet: the layout of the reverse sheet, with an optional note.
struct RejectNoteSheet: View {
    let request: WithdrawalRequest
    let owner: Account?
    let onReject: (String?) -> Void
    let onClose: () -> Void
    @State private var note = ""
    @FocusState private var focused: Bool

    private var problem: String? { RequestsModel.reasonProblem(note) }

    var body: some View {
        rejectBody
            // A typed note must survive a notification tap: the gate holds the route while this sheet is open.
            .registersAsSendingSheet()
    }

    private var rejectBody: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.gutterLg) {
            HStack {
                Text("Reject request").textStyle(Theme.Typography.titleMd).foregroundStyle(Theme.onSurface)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Theme.onSurfaceVariant)
                        .frame(width: 44, height: 44)
                        .background(Circle().fill(Theme.surfaceContainerHigh).frame(width: 32, height: 32))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
            }
            Text("Rejecting: \(Money.format(request.amount)) for \(RequestsModel.ownerName(owner))")
                .textStyle(Theme.Typography.bodyLg).foregroundStyle(Theme.onSurfaceVariant)
                .accessibilityLabel("Rejecting \(DisplayText.spoken(request.amount)) for \(RequestsModel.ownerName(owner))")
            VStack(alignment: .leading, spacing: Theme.Spacing.gutterSm) {
                Text("Add a note (optional)").textStyle(Theme.Typography.labelMd).foregroundStyle(Theme.onSurface)
                    .accessibilityHidden(true)
                TextField("", text: $note, prompt: Text("Enter a note").foregroundStyle(Theme.onSurfaceVariant.opacity(0.6)))
                    .textStyle(Theme.Typography.bodyLg)
                    .foregroundStyle(Theme.onSurface)
                    .focused($focused)
                    .submitLabel(.done)
                    .onSubmit { focused = false }
                    .padding(.horizontal, Theme.Spacing.gutterLg)
                    .frame(minHeight: 50)
                    .background(Theme.surfaceContainerHigh, in: RoundedRectangle(cornerRadius: Theme.Radius.lg))
                    .accessibilityLabel("Add a note (optional)")
                Text(problem ?? "The note is saved with the request and sent to the person who asked.")
                    .textStyle(Theme.Typography.labelSm)
                    .foregroundStyle(problem == nil ? Theme.onSurfaceVariant : Theme.softRed)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button { onReject(note) } label: { Text("Reject request") }
                .buttonStyle(DestructiveButtonStyle())
                .disabled(problem != nil)
                .accessibilityLabel("Reject \(DisplayText.spoken(request.amount)) for \(RequestsModel.ownerName(owner))")
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Theme.Spacing.pageMargin)
        .padding(.top, Theme.Spacing.gutterMd)
        .padding(.bottom, Theme.Spacing.gutterLg)
        #if os(macOS)
        .frame(width: 440, height: 360)
        #endif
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
    RequestsView(model: previewModel(.normal))
}
#Preview("Loading") {
    RequestsView(model: previewModel(.loading))
}
#Preview("Error") {
    RequestsView(model: previewModel(.failing))
}
@MainActor private func previewModel(_ mode: PreviewBank.Mode) -> RequestsModel {
    let bank = PreviewBank(mode)
    let m = RequestsModel(identity: PreviewBank.pat, reads: bank, calls: bank)
    m.start()
    return m
}
#endif
