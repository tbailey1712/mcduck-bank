import SwiftUI
import BankCore

/// A person's picture in a circle, or their initials while it loads, if it fails, or when there is none. Decorative:
/// hidden from accessibility, the surrounding row or card carries the spoken label.
struct AvatarView: View {
    let name: String
    let photoURL: URL?
    let size: CGFloat
    let initialsStyle: Theme.TextStyle
    let initialsColor: Color
    let background: Color

    init(name: String, photoURL: URL?, size: CGFloat, initialsStyle: Theme.TextStyle, initialsColor: Color, background: Color) {
        self.name = name; self.photoURL = photoURL; self.size = size
        self.initialsStyle = initialsStyle; self.initialsColor = initialsColor; self.background = background
    }

    var body: some View {
        Group {
            if let photoURL {
                AsyncImage(url: photoURL) { phase in
                    if let image = phase.image { image.resizable().scaledToFill() } else { initials }
                }
            } else {
                initials
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .accessibilityHidden(true)
    }

    private var initials: some View {
        Text(DisplayText.initials(name))
            .textStyle(initialsStyle)
            .foregroundStyle(initialsColor)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(background)
    }
}
