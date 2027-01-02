import SwiftUI
import BankCore

/// The decided requests under the waiting list: Undo and Cancel are swipe actions of each row (and its menu), each opening
/// the detail sheet. Its own states (loading, failure with Retry, empty, load more); a failure here never touches the
/// waiting section. Folded by default: only the header shows until it is tapped (`model.showsCompleted`).
/// Its body is rows of the Requests list, not one view: a stack around them would lose the swipe.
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

    private static let gap = Theme.Spacing.gutterMd
    #if os(macOS)
    private static let hint = "Right-click a request to undo or cancel it."
    #else
    private static let hint = "Swipe left on a request to undo or cancel it."
    #endif

    /// At least one loaded request can be undone or cancelled now.
    private var offersActions: Bool {
        guard case .loaded(let items) = model.completed else { return false }
        return items.contains { !model.completedActions(for: $0).isEmpty }
    }

    var body: some View {
        header.requestsRow(gapBelow: Self.gap)
        if model.showsCompleted {
            content.requestsRow(gapAbove: Self.gap, gapBelow: Self.gap)     // reaches each row
        }
    }

    private var header: some View {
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

    /// One list row per view.
    @ViewBuilder private var content: some View {
        if offersActions {
            Text(Self.hint)
                .textStyle(Theme.Typography.labelSm).foregroundStyle(Theme.onSurfaceVariant)
                .fixedSize(horizontal: false, vertical: true)
        }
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

/// One decided request: who, how much, what happened and when. Undo and Cancel are its swipe actions and its menu (a right
/// click on the Mac, a long press elsewhere); only a kept action shows a button, "Try again".
struct CompletedRow: View {
    let item: RequestsModel.CompletedItem
    let model: RequestsModel
    let onAction: (RequestsModel.CompletedItem, RequestActionSheetModel.Action) -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    private var id: String { item.id }
    /// The undo or cancel that is being sent, or whose outcome is unknown.
    private var kept: RequestsModel.CompletedAction? { model.keptCompletedAction(for: id) }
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
            if let kept {
                tryAgain(kept)
            } else if let why = item.unavailableReason {
                Text(why)
                    .textStyle(Theme.Typography.labelMd).foregroundStyle(Theme.onSurfaceVariant)
                    .fixedSize(horizontal: false, vertical: true)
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
        #if os(iOS)
        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: Theme.Radius.lg))     // lift the card, not the whole row
        #endif
        // Both are gone when there is nothing to offer.
        .contextMenu { actionButtons(tinted: false) }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) { actionButtons(tinted: true) }
    }

    private func actionButtons(tinted: Bool) -> some View {
        ForEach(model.completedActions(for: item), id: \.self) { action in
            let isUndo = action == .undo
            Button { perform(action) } label: {
                Label(isUndo ? "Undo" : "Cancel", systemImage: isUndo ? "arrow.uturn.backward" : "xmark")
            }
            .tint(tinted ? (isUndo ? Theme.outline : Theme.softRed) : nil)
        }
    }

    private func perform(_ action: RequestsModel.CompletedAction) { onAction(item, action == .undo ? .undo : .cancel) }

    /// The kept action's own button: a spinner while it is being sent, "Try again" after an unknown outcome.
    private func tryAgain(_ action: RequestsModel.CompletedAction) -> some View {
        let isUndo = action == .undo
        let verb = isUndo ? "Undo" : "Cancel"
        return Button { perform(action) } label: {
            if working { ProgressView().controlSize(.small).frame(minHeight: 20) } else { Text("Try again") }
        }
        .buttonStyle(SecondaryButtonStyle(tint: isUndo ? Theme.onSurface : Theme.softRed))
        .disabled(!(isUndo ? model.canUndo(id) : model.canCancelDecided(id)))
        .accessibilityLabel(working ? "\(verb) \(who)" : "Try again: \(verb) \(who)")
    }
}
