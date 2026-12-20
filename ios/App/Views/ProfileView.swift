import SwiftUI
import BankCore

/// Member Profile (design: member_profile_mobile): who you are, the rate, notifications, version, Sign out.
struct ProfileView: View {
    let model: ProfileModel
    var photoURL: URL?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.section) {
                Text("Profile")
                    .textStyle(Theme.Typography.headlineLgMobile)
                    .foregroundStyle(Theme.onSurface)
                    .accessibilityAddTraits(.isHeader)
                AccountHeaderCard(name: model.name, email: model.email, photoURL: photoURL)
                RowGroup {
                    RateRow(state: model.bank, rateText: model.rateText, retry: model.retry)
                    NotificationsRow(text: model.notificationText)
                    VersionRow(text: model.versionText)
                    if let environment = model.environmentText { EnvironmentRow(name: environment) }
                }
                SignOutButton(isRunning: model.isSigningOut) { Task { await model.signOut() } }
            }
            .padding(.horizontal, Theme.Spacing.pageMargin)
            .padding(.vertical, Theme.Spacing.gutterLg)
            .frame(maxWidth: 640)
            .frame(maxWidth: .infinity)
        }
        .background(Theme.surface)
        .onAppear { model.start() }
        .onDisappear { model.stop() }
        .task { await model.refreshNotifications() }
    }
}

/// The app's version, build and (when not production) environment, read from the bundle.
extension AppInfo {
    static var current: AppInfo {
        let env = AppEnvironment.current
        return AppInfo(infoDictionary: Bundle.main.infoDictionary, environmentName: env == .production ? nil : env.displayName)
    }
}

/// Stands in until Task 15 reads the real permission.
struct PlaceholderNotificationStatus: NotificationStatus {
    func current() async -> NotificationPermission { .notAsked }
}

#if DEBUG
#Preview("Profile") {
    let bank = PreviewBank(.normal)
    ProfileView(model: ProfileModel(identity: PreviewBank.robin, reads: bank, session: PreviewSigningOut(),
                                    notifications: PlaceholderNotificationStatus(),
                                    info: AppInfo(version: "1.0", build: "14", environmentName: nil)))
}
#Preview("Profile, bank fails") {
    ProfileView(model: ProfileModel(identity: PreviewBank.robin, reads: PreviewBank(.failing), session: PreviewSigningOut(),
                                    notifications: PlaceholderNotificationStatus(),
                                    info: AppInfo(version: "1.0", build: "14", environmentName: "Stage")))
}
#Preview("Profile, loading") {
    ProfileView(model: ProfileModel(identity: PreviewBank.robin, reads: PreviewBank(.loading), session: PreviewSigningOut(),
                                    notifications: PlaceholderNotificationStatus(),
                                    info: AppInfo(version: "1.0", build: "14", environmentName: nil)))
}

@MainActor final class PreviewSigningOut: SigningOut {
    func signOut(before: @escaping () async -> Void) async { try? await Task.sleep(nanoseconds: 1_000_000_000) }
}
#endif
