import SwiftUI
import BankCore

/// The brand mark and name shared by sign-in, the working state and the failure screen.
struct BrandHeader: View {
    var body: some View {
        VStack(spacing: Theme.Spacing.gutterMd) {
            Text("M")
                .textStyle(Theme.Typography.displayLgMobile)
                .foregroundStyle(Theme.onGold)
                .frame(width: 64, height: 64)
                .background(Theme.gold, in: Circle())
                .accessibilityHidden(true)
            VStack(spacing: Theme.Spacing.gutterXs) {
                Text("McDuck Bank")
                    .textStyle(Theme.Typography.headlineLgMobile)
                    .foregroundStyle(Theme.onSurface)
                    .accessibilityAddTraits(.isHeader)
                Text("Your family's bank")
                    .textStyle(Theme.Typography.bodyLg)
                    .foregroundStyle(Theme.onSurfaceVariant)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// Full-screen chrome around a centred column: brand, content, and the footer line.
struct BrandScreen<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack {
            Spacer()
            VStack(spacing: Theme.Spacing.section) {
                BrandHeader()
                content().frame(maxWidth: 320)
            }
            Spacer()
            Text("Private family accounts")
                .textStyle(Theme.Typography.labelSm)
                .foregroundStyle(Theme.onSurfaceVariant)
        }
        .padding(.horizontal, Theme.Spacing.pageMargin)
        .padding(.vertical, Theme.Spacing.gutterXl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.surface)
    }
}

/// Two states of one screen: signed out, and registration closed.
struct SignInView: View {
    let state: Session.State
    let onSignIn: () -> Void
    /// Emulator builds only: signs in as a seeded person. Nil in every other build.
    var onTestSignIn: ((String) -> Void)?

    private var isClosed: Bool { state == .registrationClosed }

    var body: some View {
        BrandScreen {
            if isClosed { closedCard } else { signInButtons }
        }
        .animation(Theme.Motion.stateChange, value: isClosed)
    }

    @ViewBuilder private var signInButtons: some View {
        VStack(spacing: Theme.Spacing.gutterMd) {
            if onTestSignIn == nil || showsGoogleButtonAnyway {
                Button(action: onSignIn) {
                    HStack(spacing: Theme.Spacing.gutterMd) {
                        Text("G").font(.system(size: 18, weight: .bold)).accessibilityHidden(true)
                        Text("Sign in with Google")
                    }
                }
                .buttonStyle(PrimaryButtonStyle())
            }
            #if DEBUG
            if let onTestSignIn {
                Text("Emulator only")
                    .textStyle(Theme.Typography.labelSm)
                    .foregroundStyle(Theme.onSurfaceVariant)
                ForEach([("member-1", "Robin"), ("member-2", "Sam"), ("manager-1", "Pat")], id: \.0) { uid, name in
                    Button("Sign in as \(name)") { onTestSignIn(uid) }
                        .buttonStyle(SecondaryButtonStyle(tint: Theme.gold))
                        .accessibilityHint("Emulator only")
                }
            }
            #endif
        }
    }

    private var showsGoogleButtonAnyway: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("-showGoogleButton")   // screenshots of the real sign-in screen
        #else
        false
        #endif
    }

    private var closedCard: some View {
        VStack(spacing: Theme.Spacing.gutterLg) {
            Image(systemName: "lock.fill")
                .font(.system(size: 20))
                .foregroundStyle(Theme.softRed)
                .frame(width: 48, height: 48)
                .background(Theme.softRedContainer, in: Circle())
                .accessibilityHidden(true)
            Text("Registration is closed. Ask your banker to open it.")
                .textStyle(Theme.Typography.bodyLg)
                .foregroundStyle(Theme.onSurface)
                .multilineTextAlignment(.center)
            Button("Try a different account", action: onSignIn)
                .buttonStyle(SecondaryButtonStyle())
        }
        .padding(Theme.Spacing.gutterXl)
        .frame(maxWidth: .infinity)
        .card()
    }
}

/// Shown while the session works (signing in, signing out, checking the account).
struct WorkingView: View {
    var body: some View {
        BrandScreen {
            VStack(spacing: Theme.Spacing.gutterMd) {
                ProgressView().tint(Theme.gold)
                Text("Signing in...")
                    .textStyle(Theme.Typography.bodyMd)
                    .foregroundStyle(Theme.onSurfaceVariant)
            }
            .accessibilityElement(children: .combine)
        }
    }
}

/// A terminal failure (a role the app does not know, sign-out that did not finish, ...) always offers a way out.
struct FailureView: View {
    let error: BankError
    let onRetry: () -> Void
    let onSignOut: () -> Void

    var body: some View {
        BrandScreen {
            VStack(spacing: Theme.Spacing.gutterLg) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 20))
                    .foregroundStyle(Theme.softRed)
                    .frame(width: 48, height: 48)
                    .background(Theme.softRedContainer, in: Circle())
                    .accessibilityHidden(true)
                Text(error.message)
                    .textStyle(Theme.Typography.bodyLg)
                    .foregroundStyle(Theme.onSurface)
                    .multilineTextAlignment(.center)
                Button("Try again", action: onRetry).buttonStyle(PrimaryButtonStyle())
                Button("Sign out", action: onSignOut).buttonStyle(SecondaryButtonStyle())
            }
            .padding(Theme.Spacing.gutterXl)
            .frame(maxWidth: .infinity)
            .card()
        }
    }
}

#if DEBUG
#Preview("Sign in") { SignInView(state: .signedOut, onSignIn: {}) }
#Preview("Registration closed") { SignInView(state: .registrationClosed, onSignIn: {}) }
#Preview("Emulator") { SignInView(state: .signedOut, onSignIn: {}, onTestSignIn: { _ in }) }
#Preview("Failed") { FailureView(error: .notInABank, onRetry: {}, onSignOut: {}) }
#endif
