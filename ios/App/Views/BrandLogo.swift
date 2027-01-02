import SwiftUI

/// The duck emblem: the BrandLogo image set (a cut-out with a clear background, made by ios/scripts/make-brand-art.swift),
/// scaled to fit. Decorative, so VoiceOver skips it. New artwork is a change to the image sets only.
struct BrandLogo: View {
    let size: CGFloat

    var body: some View {
        Image("BrandLogo")
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// The logo at 32 points beside "McDuck Bank": the top left of Home and of the sidebar. One header element for VoiceOver.
/// The name wraps rather than being cut off at large text sizes.
struct BrandTitle: View {
    /// The sidebar is narrow and asks for a smaller one, so the name fits one line there at the default text size.
    var style = Theme.Typography.headlineMd

    var body: some View {
        HStack(spacing: Theme.Spacing.gutterMd) {
            BrandLogo(size: 32)
            Text("McDuck Bank")
                .textStyle(style)
                .foregroundStyle(Theme.onSurface)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

#if DEBUG
#Preview("Brand") { VStack(alignment: .leading, spacing: 16) { BrandTitle(); BrandLogo(size: 96) }.padding().background(Theme.surface) }
#endif
