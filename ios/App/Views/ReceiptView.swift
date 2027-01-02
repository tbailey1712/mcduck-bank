import SwiftUI
import BankCore

/// A confirmation page that fills its sheet, like a payment or trade confirmation: the mark, the title and the amount,
/// then what the receipt says as label-and-value lines. `content` (the sheet's own notices) follows the lines. The
/// buttons stay at the bottom, outside the scrolling part, so they are always in reach.
struct ReceiptView<Content: View, Buttons: View>: View {
    /// `.unconfirmed`: sent, but nobody knows whether it was done. Neither the red nor the words of a failure.
    enum Mark { case success, failure, unconfirmed }

    let receipt: Receipt
    /// Nil before anything was sent.
    let mark: Mark?
    /// Why it failed, or what to know before trying again; above the lines, so it is read first.
    var message: String?
    /// What needs attention now, as red banners; above the lines, so they are seen without scrolling.
    var warnings: [String] = []
    @ViewBuilder let content: Content
    @ViewBuilder let buttons: Buttons

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: Theme.Spacing.gutterXl) {
                    VStack(spacing: Theme.Spacing.gutterLg) {
                        if let mark { icon(mark) }
                        heading
                        if let message { reason(message) }
                    }
                    ForEach(warnings, id: \.self) { NoticeBanner(text: $0, error: true) }
                    lines
                    if !receipt.notes.isEmpty { notes }
                    content
                }
                .padding(.horizontal, Theme.Spacing.pageMargin)
                .padding(.vertical, Theme.Spacing.gutterLg)
                .frame(maxWidth: 640)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            VStack(spacing: Theme.Spacing.gutterSm) { buttons }
                .padding(.horizontal, Theme.Spacing.pageMargin)
                .padding(.vertical, Theme.Spacing.gutterLg)
                .frame(maxWidth: 640)
                .frame(maxWidth: .infinity)
        }
    }

    private func icon(_ mark: Mark) -> some View {
        let symbol: String, color: Color, container: Color
        switch mark {
        case .success: (symbol, color, container) = ("checkmark", Theme.green, Theme.greenContainer)
        case .failure: (symbol, color, container) = ("exclamationmark", Theme.softRed, Theme.softRedContainer)
        case .unconfirmed: (symbol, color, container) = ("questionmark", Theme.gold, Theme.goldContainer)
        }
        return Image(systemName: symbol)
            .font(.system(size: 32, weight: .semibold))
            .foregroundStyle(color)
            .frame(width: 72, height: 72)
            .background(container, in: Circle())
            .accessibilityHidden(true)
    }

    private var heading: some View {
        VStack(spacing: Theme.Spacing.gutterXs) {
            Text(receipt.title)
                .textStyle(Theme.Typography.headlineMd)
                .foregroundStyle(Theme.onSurface)
                .multilineTextAlignment(.center)
            Text(receipt.direction.map { Money.formatSigned(receipt.amount, direction: $0) } ?? Money.format(receipt.amount))
                .textStyle(Theme.Typography.displayLg)
                .foregroundStyle(receipt.tone.color)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.3)
                .accessibilityLabel(spokenAmount)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    private var spokenAmount: String {
        let sign = receipt.direction.map { $0 == .credit ? "plus " : "minus " } ?? ""
        return sign + DisplayText.spoken(receipt.amount)
    }

    private func reason(_ message: String) -> some View {
        Text(message)
            .textStyle(Theme.Typography.bodyMd)
            .foregroundStyle(mark == .failure ? Theme.softRed : Theme.onSurface)
            .multilineTextAlignment(.center)
    }

    private var lines: some View {
        VStack(spacing: 0) {
            ForEach(Array(receipt.lines.enumerated()), id: \.offset) { index, line in
                if index > 0 { Divider().overlay(Theme.outlineVariant) }
                LabelValueLine(label: line.label, value: line.value)
            }
        }
        .frame(maxWidth: .infinity)
        .background(Theme.surfaceContainerHigh, in: RoundedRectangle(cornerRadius: Theme.Radius.lg))
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.lg))
    }

    private var notes: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.gutterSm) {
            ForEach(receipt.notes, id: \.self) { note in
                Text(note)
                    .textStyle(Theme.Typography.bodyMd)
                    .foregroundStyle(Theme.onSurfaceVariant)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, Theme.Spacing.gutterXs)
    }
}

/// A filled notice: red for an error or a warning, gold for something to know.
struct NoticeBanner: View {
    let text: String
    let error: Bool

    var body: some View {
        HStack(alignment: .top, spacing: Theme.Spacing.gutterMd) {
            Image(systemName: error ? "exclamationmark.circle" : "info.circle").accessibilityHidden(true)
            Text(text).textStyle(Theme.Typography.bodyMd).frame(maxWidth: .infinity, alignment: .leading)
        }
        .foregroundStyle(error ? Theme.onSoftRedContainer : Theme.onGoldContainer)
        .padding(Theme.Spacing.gutterLg)
        .background(error ? Theme.softRedContainer : Theme.goldContainer, in: RoundedRectangle(cornerRadius: Theme.Radius.lg))
        .accessibilityElement(children: .combine)
    }
}
