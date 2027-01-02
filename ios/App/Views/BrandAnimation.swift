import SwiftUI
import BankCore

/// The emblem of the loading screen. With `playsIntro` it first puts itself together in `LaunchIntro.duration` seconds: the vault
/// wheel turns, rolls to its place while the ring draws itself, and the duck rises into the ring. After that, and at once without
/// it, the emblem stands still and only the wheel turns. With Reduce Motion nothing moves. Decorative, so VoiceOver skips it.
///
/// The time line exists only while this view is on screen, so nothing keeps drawing after the loading screen has gone.
struct BrandAnimation: View {
    let size: CGFloat
    /// What it was first shown with: the loading screen stays when the intro ends, and the wheel must not jump then.
    @State private var playsIntro: Bool
    /// Set after the first frame is out (and, for the intro, after `LaunchIntro.handover`): until then the picture is the launch
    /// screen's wheel, however slow the launch.
    @State private var start: Date?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(size: CGFloat, playsIntro: Bool) {
        self.size = size
        _playsIntro = State(initialValue: playsIntro)
    }

    var body: some View {
        // Read here, not in the time line's closure: only a value the body itself reads draws the view again when it is set.
        let began = start
        Group {
            if reduceMotion {
                BrandEmblem(pose: .finished)
            } else {
                TimelineView(.animation) { timeline in
                    let elapsed = began.map { max(0, timeline.date.timeIntervalSince($0)) } ?? 0
                    BrandEmblem(pose: BrandPose(elapsed: elapsed, playsIntro: playsIntro))
                }
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
        .task {
            guard start == nil else { return }
            if playsIntro { try? await Task.sleep(for: .seconds(LaunchIntro.handover)) }
            start = .now
        }
    }
}

/// Where the three parts of the emblem are at one moment.
struct BrandPose: Equatable {
    /// Degrees clockwise; 0 is upright.
    var wheelAngle = 0.0
    /// 0: alone in the middle, `wheelStartScale` times its size (the launch screen). 1: in its place.
    var wheelTravel = 1.0
    /// How much of the ring is drawn, clockwise from the top.
    var ring = 1.0
    /// 0: below the ring, out of sight. 1: in its place.
    var duckRise = 1.0

    static let finished = BrandPose()

    init() {}

    init(elapsed t: TimeInterval, playsIntro: Bool) {
        let turning = playsIntro ? t - LaunchIntro.duration : t
        if turning >= 0 {
            wheelAngle = (turning * 60).truncatingRemainder(dividingBy: 360)     // one turn in 6 seconds
            return
        }
        func part(_ from: Double, _ to: Double) -> Double { min(1, max(0, (t - from) / (to - from))) }
        func easeOut(_ x: Double) -> Double { 1 - pow(1 - x, 3) }
        func easeInOut(_ x: Double) -> Double { x * x * (3 - 2 * x) }
        // A quarter turn on the spot, and the other three while it rolls down to its place: it arrives upright.
        wheelAngle = 90 * easeInOut(part(0, 0.4)) + 270 * easeInOut(part(0.3, 1.0))
        wheelTravel = easeInOut(part(0.3, 1.0))
        ring = pow(part(0.3, 1.0), 2)     // behind the wheel at first: the notch the wheel sits in must not be seen without it
        duckRise = easeOut(part(0.9, LaunchIntro.duration))
    }
}

/// Draws the three layers (ios/scripts/make-brand-art.swift) in a pose. They share one canvas, so in the finished pose each is
/// simply drawn over the whole of it.
struct BrandEmblem: View {
    let pose: BrandPose

    /// How much larger the wheel is when it stands alone: `launchWheelScale` of the art script, which draws LaunchWheel.
    static let wheelStartScale = 2.0
    // Measured on the canvas, as fractions of its width.
    private static let wheelCentre = CGPoint(x: 0.8021, y: 0.7178)
    private static let ringCentre = CGPoint(x: 0.4497, y: 0.5007)
    /// The circle through the middle of the ring's band, and a width that covers the band.
    private static let ringRadius = 0.3972, ringBand = 0.075
    /// From here down the duck is out of the ring's circle.
    private static let duckDrop = 0.67

    var body: some View {
        Canvas { context, size in
            let side = size.width, canvas = CGRect(origin: .zero, size: size)
            func at(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x * side, y: p.y * side) }

            // The duck is behind the ring and never outside its circle.
            context.drawLayer { layer in
                let c = at(Self.ringCentre), r = Self.ringRadius * side
                layer.clip(to: Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)))
                layer.draw(Image("BrandDuck").interpolation(.high), in: canvas.offsetBy(dx: 0, dy: (1 - pose.duckRise) * Self.duckDrop * side))
            }
            if pose.ring > 0 {
                context.drawLayer { layer in
                    if pose.ring < 1 {
                        var arc = Path()
                        arc.addArc(center: at(Self.ringCentre), radius: Self.ringRadius * side,
                                   startAngle: .degrees(-90), endAngle: .degrees(-90 + 360 * pose.ring), clockwise: false)
                        layer.clip(to: arc.strokedPath(StrokeStyle(lineWidth: Self.ringBand * side, lineCap: .round)))
                    }
                    layer.draw(Image("BrandRing").interpolation(.high), in: canvas)
                }
            }
            context.drawLayer { layer in
                let home = at(Self.wheelCentre), middle = CGPoint(x: side / 2, y: side / 2), travel = pose.wheelTravel
                let scale = Self.wheelStartScale + (1 - Self.wheelStartScale) * travel
                layer.translateBy(x: middle.x + (home.x - middle.x) * travel, y: middle.y + (home.y - middle.y) * travel)
                layer.rotate(by: .degrees(pose.wheelAngle))
                layer.scaleBy(x: scale, y: scale)
                layer.draw(Image("BrandWheel").interpolation(.high), in: canvas.offsetBy(dx: -home.x, dy: -home.y))
            }
        }
    }
}

#if DEBUG
#Preview("Intro") { BrandAnimation(size: 256, playsIntro: true).padding().background(Theme.surface) }
#Preview("Waiting") { BrandAnimation(size: 256, playsIntro: false).padding().background(Theme.surface) }
#endif
