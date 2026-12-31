import SwiftUI
import BankCore

/// The decided requests under the waiting list: Undo and Cancel per row, each opening the detail sheet. Its own states
/// (loading, failure with Retry, empty, load more); a failure here never touches the waiting section. Folded by default: only
/// the header shows until it is tapped (`model.showsCompleted`).
struct CompletedRequestsSection: View {
    let model: RequestsModel
    let onAction: (RequestsModel.CompletedItem, RequestActionSheetModel.Action) -> Void

    @State private var retrying = false

    /// Only the completed list is read again; the waiting section is not restarted.
    private func retryCompleted() {
        guard !retrying else { return }
        retrying = true
        let m = model
        Task { await m.refreshCompleted(); retrying = false }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.gutterMd) {
            HStack(alignment: .center) {
                Button { model.showsCompleted.toggle() } label: {
                    HStack {
                        Text("Completed")
                            .textStyle(Theme.Typography.titleMd)
                            .foregroundStyle(Theme.onSurface)
                        Spacer(minLength: Theme.Spacing.gutterSm)
                        Image(systemName: model.showsCompleted ? "chevron.down" : "chevron.right")
                            .foregroundStyle(Theme.onSurfaceVariant)
                            .accessibilityHidden(true)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(.isHeader)
                .accessibilityValue(model.showsCompleted ? "Expanded" : "Collapsed")
            }
            if model.showsCompleted { content }
        }
    }

    @ViewBuilder private var content: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.gutterMd) {
            #if os(macOS)
            // The Mac has no pull-to-refresh: a small button reads the first page again. On its own line, so the header's
            // chevron never moves.
            HStack {
                Spacer()
                if model.isRefreshingCompleted { ProgressView().controlSize(.small) }
                Button("Refresh") { model.refreshCompletedIfStale() }
                    .buttonStyle(.plain)
                    .textStyle(Theme.Typography.labelMd).foregroundStyle(Theme.gold)
                    .disabled(model.isRefreshingCompleted)
            }
            #endif
            if let refresh = model.completedRefreshError, case .loaded = model.completed {
                HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.gutterMd) {
                    Text("The list may be out of date. \(ErrorStateView.message(for: refresh))")
                        .textStyle(Theme.Typography.labelMd).foregroundStyle(Theme.onSurfaceVariant)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button("Retry") { let m = model; Task { await m.refreshCompleted() } }
                        .buttonStyle(.plain)
                        .textStyle(Theme.Typography.labelMd).foregroundStyle(Theme.gold)
                        .frame(minWidth: 44, minHeight: 44)
                }
            }
            if retrying {
                HStack(spacing: Theme.Spacing.gutterSm) {
                    ProgressView().controlSize(.small)
                    Text("Loading").textStyle(Theme.Typography.labelMd).foregroundStyle(Theme.onSurfaceVariant)
                }
                .accessibilityElement(children: .combine)
            }
            LoadableContent(state: model.completed, isEmpty: { $0.isEmpty }, errorTitle: "Couldn't load completed requests",
                            retry: { retryCompleted() },
                            loading: { SkeletonRows(rows: 2) },
                            empty: {
                                Text("No completed requests yet.")
                                    .textStyle(Theme.Typography.bodyLg).foregroundStyle(Theme.onSurfaceVariant)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(Theme.Spacing.gutterLg)
                                    .card()
                            }) { items in
                VStack(spacing: Theme.Spacing.gutterMd) {
                    ForEach(items) { item in CompletedRow(item: item, model: model, onAction: onAction) }
                    if model.hasSkippedEntries {
                        Text(RequestsModel.skippedNotice)
                            .textStyle(Theme.Typography.labelMd).foregroundStyle(Theme.onSurfaceVariant)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if let error = model.completedLoadMoreError {
                        Text(error.message).textStyle(Theme.Typography.labelMd).foregroundStyle(Theme.softRed)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if model.canLoadMoreCompleted || model.isLoadingMoreCompleted {
                        Button {
                            let m = model
                            Task { await m.loadMoreCompleted() }
                        } label: {
                            if model.isLoadingMoreCompleted { ProgressView().controlSize(.small) } else { Text("Load more") }
                        }
                        .buttonStyle(SecondaryButtonStyle())
                        .disabled(!model.canLoadMoreCompleted)
                    }
                }
            }
        }
    }
}

/// One decided request: who, how much, what happened and when, with Undo and Cancel.
struct CompletedRow: View {
    let item: RequestsModel.CompletedItem
    let model: RequestsModel
    let onAction: (RequestsModel.CompletedItem, RequestActionSheetModel.Action) -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    private var id: String { item.id }
    private var kept: RequestsModel.CompletedAction? { model.isWorking(id) ? nil : model.keptCompletedAction(for: id) }
    private var working: Bool { model.isWorking(id) }
    private var who: String { "\(DisplayText.spoken(item.request.amount)) for \(item.ownerName)" }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.gutterMd) {
            let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: Theme.Spacing.gutterXs))
                                                      : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: Theme.Spacing.gutterSm))
            layout {
                Text(item.ownerName).textStyle(Theme.Typography.titleMd).foregroundStyle(Theme.onSurface).lineLimit(2)
                if !typeSize.isAccessibilitySize { Spacer(minLength: Theme.Spacing.gutterSm) }
                MoneyText(item.request.amount).textStyle(Theme.Typography.titleMd).foregroundStyle(Theme.gold)
                    .lineLimit(1).minimumScaleFactor(0.5)
            }
            VStack(alignment: .leading, spacing: Theme.Spacing.gutterXs) {
                if !item.request.description.isEmpty {
                    Text(item.request.description).textStyle(Theme.Typography.bodyMd).foregroundStyle(Theme.onSurface)
                }
                Text("\(item.statusText) · \(item.dateText)")
                    .textStyle(Theme.Typography.labelSm).foregroundStyle(Theme.onSurfaceVariant)
            }
            .accessibilityElement(children: .combine)
            if let why = item.unavailableReason, kept == nil {
                Text(why)
                    .textStyle(Theme.Typography.labelMd).foregroundStyle(Theme.onSurfaceVariant)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                HStack(spacing: Theme.Spacing.gutterMd) {
                    if item.canUndo || kept == .undo { button(.undo) }
                    if item.canCancel || kept == .cancel { button(.cancel) }
                }
            }
            if let error = model.completedErrors[id] {
                Text(error.message)
                    .textStyle(Theme.Typography.labelMd).foregroundStyle(Theme.softRed)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(Theme.Spacing.gutterLg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
        .accessibilityElement(children: .contain)
    }

    private func button(_ action: RequestActionSheetModel.Action) -> some View {
        let isUndo = action == .undo
        let keptThis = kept == (isUndo ? .undo : .cancel)
        let enabled = keptThis ? (isUndo ? model.canUndo(id) : model.canCancelDecided(id))
                               : (isUndo ? item.canUndo && model.canUndo(id) : item.canCancel && model.canCancelDecided(id))
        let verb = isUndo ? "Undo" : "Cancel"
        return Button { onAction(item, action) } label: {
            if working && model.keptCompletedAction(for: id) == (isUndo ? .undo : .cancel) {
                ProgressView().controlSize(.small).frame(minHeight: 20)
            } else {
                Text(keptThis ? "Try again" : verb)
            }
        }
        .buttonStyle(SecondaryButtonStyle(tint: isUndo ? Theme.onSurface : Theme.softRed))
        .disabled(!enabled)
        .accessibilityLabel(keptThis ? "Try again: \(verb) \(who)" : "\(verb) \(who)")
    }
}
