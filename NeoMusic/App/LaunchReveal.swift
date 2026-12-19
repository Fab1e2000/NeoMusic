import SwiftUI

struct LaunchReveal: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var phase
    @State private var finished = false

    var body: some View {
        if !finished {
            LaunchArtwork(active: phase == .active && !reduceMotion) {
                finished = true
            }
            .ignoresSafeArea()
            .opacity(reduceMotion ? 0 : 1)
            .accessibilityHidden(true)
            .onChange(of: phase, initial: true) {
                if reduceMotion || phase == .background { finished = true }
            }
        }
    }
}

private struct LaunchArtwork: UIViewRepresentable {
    let active: Bool
    let completion: @MainActor () -> Void

    func makeUIView(context: Context) -> RevealView { RevealView() }

    func updateUIView(_ view: RevealView, context: Context) {
        guard active, view.onFinish == nil else { return }
        view.onFinish = completion
        view.setNeedsLayout()
    }
}

private final class RevealView: UIView {
    var onFinish: (@MainActor () -> Void)?
    private let surround = CAShapeLayer()
    private let logo = CAShapeLayer()
    private var started = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        surround.fillRule = .evenOdd
        layer.addSublayer(surround)
        layer.addSublayer(logo)
    }

    required init?(coder: NSCoder) { nil }

    // Original geometry from NeoMusicIcon.icon/Assets/Bars.svg.
    private static let bars: CGPath = {
        let path = CGMutablePath()
        func bar(_ x: CGFloat, _ width: CGFloat, _ height: CGFloat) {
            path.addRoundedRect(in: CGRect(x: x, y: -height / 2, width: width, height: height),
                                cornerWidth: width / 2, cornerHeight: width / 2)
        }
        bar(-337, 65, 272)
        bar(-240, 117, 554)
        bar(-91, 182, 716)
        bar(123, 117, 554)
        bar(272, 65, 272)
        return path
    }()

    override func layoutSubviews() {
        super.layoutSubviews()
        guard !bounds.isEmpty, !started else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        surround.frame = bounds
        logo.frame = bounds
        surround.fillColor = UIColor(named: "LaunchBackground")?.resolvedColor(with: traitCollection).cgColor
        logo.fillColor = UIColor.label.resolvedColor(with: traitCollection).cgColor
        let base = 62.0 / 1024
        let center = CGAffineTransform(translationX: bounds.midX, y: bounds.midY)
            .rotated(by: 38 * .pi / 180)
        func paths(_ scale: CGFloat) -> (bars: CGPath, outside: CGPath) {
            let bars = CGMutablePath()
            bars.addPath(Self.bars, transform: center.scaledBy(x: scale, y: scale))
            let outside = CGMutablePath()
            outside.addRect(bounds)
            outside.addPath(bars)
            return (bars, outside)
        }
        guard let onFinish else {
            (logo.path, surround.path) = paths(base)
            return
        }
        started = true
        // Submit both paths together so the reveal can continue during library restoration.
        // The centre bar is 182 units wide and must cover the entire diagonal.
        let extent = hypot(bounds.width, bounds.height) / 180
        func ease(_ value: Double) -> Double {
            let t = min(1, max(0, value))
            return t * t * (3 - 2 * t)
        }
        let duration = 1040.0
        // Core Animation interpolates between samples at the display refresh rate.
        let samples = [0.0] + Array(stride(from: 340.0, through: duration, by: 10))
        let frames = samples.map { ms in
            let zoom = pow(max(0, (ms - 780) / 260), 4.15)
            let shrink = (0.032 / 0.12) * ease((ms - 340) / 380)
            return paths(base * (1 - shrink) + extent * zoom)
        }
        let times = samples.map { NSNumber(value: $0 / duration) }
        func animate(_ layer: CALayer, _ key: String, _ values: [Any]) {
            let animation = CAKeyframeAnimation(keyPath: key)
            animation.duration = duration / 1000
            animation.keyTimes = times
            animation.values = values
            animation.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            layer.add(animation, forKey: key)
        }
        CATransaction.setCompletionBlock {
            Task { @MainActor in onFinish() }
        }
        // Leave no visible model layer if the main thread is busy at completion.
        logo.opacity = 0
        surround.path = nil
        animate(surround, "path", frames.map { $0.outside })
        animate(logo, "path", frames.map { $0.bars })
        animate(logo, "opacity", samples.map { 1 - ease(($0 - 872) / 160) })
    }
}
