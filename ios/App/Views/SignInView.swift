import SwiftUI
import BankCore

/// The brand mark and name shared by sign-in, the working state and the failure screen.
struct BrandHeader: View {
    var body: some View {
        VStack(spacing: Theme.Spacing.gutterMd) {
            BrandLogo(size: 96)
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
        DebugLaunch.arguments.contains("-showGoogleButton")   // screenshots of the real sign-in screen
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

/// Shown while the session works (signing in, signing out, checking the account), and for the whole of the opening animation.
struct WorkingView: View {
    /// True while the opening animation of a cold start plays: the words wait until it is over.
    var playsIntro = false
    /// The emblem's size in points. LaunchWheel has the same canvas (`launchPoints` of the art script).
    static let emblemSize: CGFloat = 128

    var body: some View {
        // The emblem sits at the centre of the whole screen, where the launch screen draws its wheel, so nothing jumps from launch
        // to here; the rest hangs below it without moving it.
        ZStack {
            Theme.surface
            BrandAnimation(size: Self.emblemSize, playsIntro: playsIntro)
                .overlay(alignment: .bottom) {
                    VStack(spacing: Theme.Spacing.gutterMd) {
                        Text("McDuck Bank")
                            .textStyle(Theme.Typography.headlineLgMobile)
                            .foregroundStyle(Theme.onSurface)
                            .fixedSize(horizontal: false, vertical: true)     // wraps at large text sizes rather than being cut off
                            .accessibilityAddTraits(.isHeader)
                        ProgressView().tint(Theme.gold)
                            .dynamicTypeSize(.large)          // it grows with the text, and would push the words off a small iPhone
                            .accessibilityHidden(true)        // the words under it say the same
                        Text("One moment...")
                            .textStyle(Theme.Typography.bodyMd)
                            .foregroundStyle(Theme.onSurfaceVariant)
                    }
                    .multilineTextAlignment(.center)
                    .frame(width: 320)
                    .opacity(playsIntro ? 0 : 1)
                    .animation(Theme.Motion.surfaceEnter, value: playsIntro)
                    .alignmentGuide(.bottom) { $0[.top] - Theme.Spacing.section }
                }
        }
        .ignoresSafeArea()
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
