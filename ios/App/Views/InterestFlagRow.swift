import SwiftUI
import BankCore

/// The "Interest bearing account" switch on a customer's page. Same structure as the registration switch in Settings: the
/// switch only asks (it keeps showing what the account says), and only "Confirm" changes anything.
struct InterestFlagRow: View {
    let model: InterestFlagModel
    @State private var target: Bool?

    /// What the switch and VoiceOver show: the account's value, and never on for the house account.
    private var shownOn: Bool { model.isHouse ? false : (model.isOn ?? false) }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.gutterSm) {
            HStack(spacing: Theme.Spacing.gutterMd) {
                Text(InterestFlagModel.label).textStyle(Theme.Typography.bodyLg).foregroundStyle(Theme.onSurface)
                Spacer(minLength: Theme.Spacing.gutterSm)
                if model.isChanging { ProgressView().controlSize(.small) }
                Toggle(InterestFlagModel.label, isOn: Binding(
                    get: { shownOn },
                    set: { target = $0 }))   // asks first; the switch keeps showing what the account says
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .tint(Theme.green)
                    .disabled(!model.canChange)
                    .accessibilityLabel(InterestFlagModel.label)
                    .accessibilityValue(shownOn ? "On" : "Off")
            }
            if model.isHouse {
                Text(InterestFlagModel.houseNote)
                    .textStyle(Theme.Typography.bodyMd).foregroundStyle(Theme.onSurfaceVariant)
            }
            if let failure = model.failureText {
                HStack(alignment: .top, spacing: Theme.Spacing.gutterSm) {
                    Image(systemName: "exclamationmark.circle.fill").accessibilityHidden(true)
                    Text(failure).fixedSize(horizontal: false, vertical: true)
                }
                .textStyle(Theme.Typography.labelMd)
                .foregroundStyle(Theme.onSoftRedContainer)
                .padding(Theme.Spacing.gutterMd)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.softRedContainer, in: RoundedRectangle(cornerRadius: Theme.Radius.md))
            }
        }
        .padding(Theme.Spacing.gutterLg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
        .alert(target.map { model.question(turningOn: $0) } ?? "", isPresented: Binding(
            get: { target != nil }, set: { if !$0 { target = nil } })) {
            Button("Confirm") {
                if let t = target { Task { await model.set(t) } }
                target = nil
            }
            Button("Cancel", role: .cancel) { target = nil }
        }
    }
}
