import SwiftUI
import BankCore

/// The manager's Customers tab (design: manager_customers_mobile and its loading and error states): every account,
/// sorted by name, with balance, Available when it differs, and a gold "N waiting" marker. Tapping a row opens that
/// customer's account.
struct CustomersView: View {
    let model: CustomersModel
    let identity: Identity
    let reads: BankReading
    let calls: BankCalling
    /// A customer a tapped notification names. Opens when that account is in the list; a customer that no longer exists leaves the list showing.
    @Binding var openUid: String?
    @State private var path: [String] = []
    @Environment(\.dynamicTypeSize) private var typeSize

    /// Screenshots only: `-debugFailingAccount` makes the customer's account fail to load (labelled preview data source).
    private var accountReads: BankReading {
        #if DEBUG
        if AppEnvironment.current == .emulator, DebugLaunch.arguments.contains("-debugFailingAccount") { return PreviewBank(.failing) }
        #endif
        return reads
    }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Spacing.section) {
                    Text("Customers")
                        .textStyle(Theme.Typography.headlineLgMobile)
                        .foregroundStyle(Theme.onSurface)
                        .accessibilityAddTraits(.isHeader)
                    LoadableContent(state: model.rows, isEmpty: { $0.isEmpty },
                                    errorTitle: "Couldn't load customers", retry: model.retry,
                                    loading: { SkeletonRows(rows: 2) },
                                    empty: {
                                        // Accounts that could not be read are not "no customers": the line below says so instead.
                                        if model.unreadableAccountsText == nil {
                                            EmptyStateView(symbol: "person.2", title: "No customers yet",
                                                           message: "Accounts appear here once people sign in.")
                                        }
                                    }) { rows in
                        VStack(spacing: 0) {
                            ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                                if index > 0 { Divider().overlay(Theme.outlineVariant) }
                                NavigationLink(value: row.id) { CustomerRow(row: row) }
                                    .buttonStyle(.plain)
                                    .accessibilityElement(children: .ignore)
                                    .accessibilityLabel(row.spokenSummary)
                                    .accessibilityHint("Opens the account")
                            }
                        }
                        .card()
                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.lg))
                    }
                    if let unreadable = model.unreadableAccountsText {
                        Text(unreadable)
                            .textStyle(Theme.Typography.labelSm)
                            .foregroundStyle(Theme.onSurfaceVariant)
                            .padding(.horizontal, Theme.Spacing.gutterXs)
                            .accessibilityIdentifier("unreadable-accounts")
                    }
                    if let notice = model.markersNotice {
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
            #if os(iOS)
            // The iPhone draws its own title. On the iPad the bar stays: it holds the sidebar button, and in a collapsed
            // split view (a narrow window) its Back button is the way to the list of sections.
            .toolbar(UIDevice.current.userInterfaceIdiom == .pad ? .automatic : .hidden, for: .navigationBar)
            #endif
            .navigationDestination(for: String.self) { uid in
                CustomerAccountView(uid: uid, identity: identity, reads: accountReads, calls: calls, customers: model)
                    .id(uid)
            }
            .onChange(of: model.rows, initial: true) { _, _ in openRequestedCustomer() }
            .onChange(of: openUid) { _, _ in openRequestedCustomer() }
            #if DEBUG
            // `-openCustomer <uid>` (screenshots only): open that customer's account once the list has loaded.
            .onChange(of: model.accounts.count, initial: true) { _, count in
                let args = DebugLaunch.arguments
                if count > 0, path.isEmpty, let i = args.firstIndex(of: "-openCustomer"), i + 1 < args.count { path = [args[i + 1]] }
            }
            #endif
        }
    }
}

extension CustomersView {
    private func openRequestedCustomer() {
        guard let uid = openUid else { return }
        switch model.rows {
        case .loaded(let rows):
            if rows.contains(where: { $0.id == uid }) { path = [uid] }
            openUid = nil
        case .failed: openUid = nil     // the list shows its own error and retry
        case .loading: break
        }
    }
}

private struct CustomerRow: View {
    let row: CustomersModel.Row
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(spacing: Theme.Spacing.gutterMd) {
            AvatarView(name: row.name, photoURL: row.photoURL, size: 40, initialsStyle: Theme.Typography.titleMd,
                       initialsColor: row.isMine ? Theme.onGold : Theme.onSurface,
                       background: row.isMine ? Theme.gold : Theme.surfaceContainerHigh)
            let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: Theme.Spacing.gutterXs))
                                                      : AnyLayout(HStackLayout(alignment: .center, spacing: Theme.Spacing.gutterMd))
            layout {
                VStack(alignment: .leading, spacing: Theme.Spacing.gutterXs) {
                    Text(row.name).textStyle(Theme.Typography.titleMd).foregroundStyle(Theme.onSurface).lineLimit(1)
                    if row.markerText != nil || row.ownerLabel != nil {
                        HStack(spacing: Theme.Spacing.gutterSm) {
                            if let marker = row.markerText { chip(marker, fill: Theme.goldContainer, text: Theme.onGoldContainer) }
                            if let label = row.ownerLabel { chip(label, fill: Theme.surfaceContainerHigh, text: Theme.onSurfaceVariant) }
                        }
                    }
                    Text(row.lastLoginText).textStyle(Theme.Typography.labelSm).foregroundStyle(Theme.onSurfaceVariant)
                    if row.showsBalance, let available = row.availableText {
                        Text(available).textStyle(Theme.Typography.labelSm).foregroundStyle(Theme.onSurfaceVariant).monospacedDigit()
                    }
                }
                if !typeSize.isAccessibilitySize { Spacer(minLength: Theme.Spacing.gutterSm) }
                if row.showsBalance {
                    Text(row.balanceText)
                        .textStyle(Theme.Typography.titleMd)
                        .foregroundStyle(Theme.gold)
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                }
            }
            Image(systemName: "chevron.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Theme.onSurfaceVariant)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, Theme.Spacing.gutterLg)
        .padding(.vertical, Theme.Spacing.gutterMd)
        .frame(minHeight: 64)
        .contentShape(Rectangle())
    }

    private func chip(_ text: String, fill: Color, text color: Color) -> some View {
        Text(text)
            .textStyle(Theme.Typography.labelSm)
            .foregroundStyle(color)
            .padding(.horizontal, Theme.Spacing.gutterSm)
            .padding(.vertical, Theme.Spacing.gutterXs)
            .background(fill, in: Capsule())
            .lineLimit(1)
            .fixedSize()
    }
}

#if DEBUG
private struct CustomersPreview: View {
    @State private var model: CustomersModel
    let bank: PreviewBank
    init(_ mode: PreviewBank.Mode) {
        let bank = PreviewBank(mode)
        self.bank = bank
        _model = State(initialValue: CustomersModel(identity: PreviewBank.pat, reads: bank))
    }
    var body: some View {
        CustomersView(model: model, identity: PreviewBank.pat, reads: bank, calls: bank, openUid: .constant(nil)).onAppear { model.start() }
    }
}
#Preview("List") { CustomersPreview(.normal) }
#Preview("Loading") { CustomersPreview(.loading) }
#Preview("Error") { CustomersPreview(.failing) }
#endif
