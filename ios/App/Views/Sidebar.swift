import SwiftUI
import BankCore

/// The sidebar of the regular-width layout (iPad, Mac; design: manager_requests_ipad_768x1024): the app mark and name
/// with who is signed in under it, the same sections in the same order as the tabs, and the rate at the bottom.
struct Sidebar: View {
    let sections: [AppSection]
    /// What the list reports: nil after Back in a collapsed split view, so the same row can be chosen again.
    @Binding var pick: AppSection?
    /// The section shown now (highlighted); never nil.
    let selection: AppSection
    let name: String
    let role: Role
    /// Requests waiting for a decision (managers); shown on the Requests row.
    let requestsBadge: Int
    /// "2.00% a year", or nil when the bank could not be read: then nothing is shown.
    let rateText: String?

    var body: some View {
        List(selection: $pick) {
            Section {
                ForEach(sections, id: \.self) { section in
                    row(section)
                        .tag(section)
                        .listRowBackground(
                            RoundedRectangle(cornerRadius: Theme.Radius.md)
                                .fill(selection == section ? Theme.surfaceContainerHigh : Color.clear)
                                .padding(.horizontal, Theme.Spacing.gutterXs)
                        )
                }
            } header: {
                header
                    .textCase(nil)
                    .padding(.bottom, Theme.Spacing.gutterLg)
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .background(Theme.surfaceContainerLow)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let rateText {
                Text(rateText)
                    .textStyle(Theme.Typography.labelSm)
                    .foregroundStyle(Theme.onSurfaceVariant)
                    .monospacedDigit()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Theme.Spacing.gutterXl)
                    .accessibilityLabel("Rate: \(rateText)")
            }
        }
    }

    private var header: some View {
        HStack(spacing: Theme.Spacing.gutterMd) {
            Text("M")
                .textStyle(Theme.Typography.labelLg)
                .foregroundStyle(Theme.onGold)
                .frame(width: 40, height: 40)
                .background(Theme.gold, in: Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                Text("McDuck Bank").textStyle(Theme.Typography.titleMd).foregroundStyle(Theme.onSurface)
                Text(AppSection.sidebarSubtitle(name: name, role: role))
                    .textStyle(Theme.Typography.labelSm)
                    .foregroundStyle(Theme.onSurfaceVariant)
                    .lineLimit(1)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    private func row(_ section: AppSection) -> some View {
        let badge = section == .requests ? requestsBadge : 0
        return HStack(spacing: Theme.Spacing.gutterMd) {
            Image(systemName: section.symbol)
                .frame(width: 24)
                .accessibilityHidden(true)
            Text(section.title).textStyle(Theme.Typography.bodyLg)
            Spacer(minLength: 0)
            if badge > 0 {
                Text("\(badge)")
                    .textStyle(Theme.Typography.labelSm)
                    .monospacedDigit()
                    .foregroundStyle(Theme.onGold)
                    .padding(.horizontal, Theme.Spacing.gutterSm)
                    .frame(minWidth: 24, minHeight: 24)
                    .background(Theme.gold, in: Capsule())
            }
        }
        .foregroundStyle(selection == section ? Theme.onSurface : Theme.onSurfaceVariant)
        .accessibilityElement(children: .combine)
        .accessibilityValue(badge > 0 ? "\(badge) waiting" : "")
        .accessibilityAddTraits(selection == section ? .isSelected : [])
    }
}

/// What the Mac app menu's Sign Out item runs. The signed-in screen offers it as a focused scene value, so the item
/// is disabled whenever nobody is signed in (or a sign-out is already running).
struct SignOutActionKey: FocusedValueKey { typealias Value = () -> Void }

extension FocusedValues {
    var signOutAction: (() -> Void)? {
        get { self[SignOutActionKey.self] }
        set { self[SignOutActionKey.self] = newValue }
    }
}

#if os(macOS)
struct SessionCommands: Commands {
    @FocusedValue(\.signOutAction) private var signOut

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("Sign Out") { signOut?() }
                .disabled(signOut == nil)
        }
    }
}
#endif
