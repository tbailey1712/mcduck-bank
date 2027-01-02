import SwiftUI

/// The duck logo: the BrandLogo image set (a rounded tile, made by ios/scripts/make-brand-logo.swift from one source picture),
/// scaled to fit. Decorative, so VoiceOver skips it. New artwork is a change to the image set only.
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
    var body: some View {
        HStack(spacing: Theme.Spacing.gutterMd) {
            BrandLogo(size: 32)
            Text("McDuck Bank")
                .textStyle(Theme.Typography.headlineMd)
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
