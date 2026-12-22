import SwiftUI

/// Bit's own small component set; screens use these instead of stock controls.

#if os(iOS)
let compact = true
#else
let compact = false
#endif

enum Fonts {
    static let body = Font.system(size: compact ? 16 : 14)
    static let strong = Font.system(size: compact ? 16 : 14, weight: .semibold)
    static let title = Font.system(size: compact ? 17 : 15, weight: .semibold)
    static let small = Font.system(size: compact ? 13 : 12)
    static let mono = Font.system(size: compact ? 12.5 : 12, design: .monospaced)
}

extension Color {
    #if os(macOS)
    static let side = Color(0xE6E7EA, 0x131416)
    #else
    static let side = Color(0xEAEBEE, 0x18191C)
    #endif
    static let line = Color(0xDCDEE2, 0x2E3035)
}

/// Every tappable thing: no chrome, a quick dip on press.
struct Press: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.55 : 1)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.snappy(duration: 0.15), value: configuration.isPressed)
            .hand()
    }
}

/// The plain style, with the pointing hand on the Mac.
struct Tap: PrimitiveButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button(configuration).buttonStyle(.plain).hand()
    }
}

extension PrimitiveButtonStyle where Self == Tap {
    static var tap: Tap { Tap() }
}

extension View {
    /// On the Mac, the pointer turns into a pointing hand over things you can click.
    func hand() -> some View {
        #if os(macOS)
        pointerStyle(.link)
        #else
        self
        #endif
    }
}

struct Dot: View {
    @State private var on = false

    var body: some View {
        Circle()
            .fill(Color.brand)
            .frame(width: 7, height: 7)
            .opacity(on ? 0.35 : 1)
            .onAppear { withAnimation(.easeInOut(duration: 0.8).repeatForever()) { on = true } }
    }
}

/// Working: three gray dots that rise and brighten one after another, like a typing indicator.
/// Core Animation runs them, outside SwiftUI, so they cost the app nothing per frame.
struct Lava: View {
    var size: CGFloat = 18
    /// Four dots in a square that brighten in turn, going round.
    var grid = false
    @Environment(\.self) private var env

    var body: some View {
        Dots(color: Color.muted.resolve(in: env).cgColor, grid: grid).frame(width: size, height: size)
    }
}

final class DotsLayer: CALayer {
    var color: CGColor = .init(gray: 0.5, alpha: 1) { didSet { dots.forEach { $0.backgroundColor = color } } }
    private var dots: [CALayer] = []

    private let grid: Bool

    init(grid: Bool) {
        self.grid = grid
        super.init()
        dots = (0..<(grid ? 4 : 3)).map { _ in CALayer() }
        dots.forEach(addSublayer)
    }
    override init(layer: Any) { grid = (layer as? DotsLayer)?.grid ?? false; super.init(layer: layer) }
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSublayers() {
        super.layoutSublayers()
        let w = bounds.width, r = w * (grid ? 0.15 : 0.1), gap = w * (grid ? 0.46 : 0.32)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, d) in dots.enumerated() {
            d.bounds = CGRect(x: 0, y: 0, width: r * 2, height: r * 2)
            d.cornerRadius = r
            d.position = grid
                // Round the square, so the glow travels in a circle.
                ? CGPoint(x: w / 2 + (i == 1 || i == 2 ? gap : -gap) / 2, y: bounds.midY + (i < 2 ? -gap : gap) / 2)
                : CGPoint(x: w / 2 + CGFloat(i - 1) * gap, y: bounds.midY)
            d.backgroundColor = color
        }
        CATransaction.commit()
        animate()
    }

    /// (Re)starts the bounce; iOS drops layer animations when the app goes to the background.
    func animate() {
        let w = bounds.width, beat = grid ? 1.2 : 0.625
        #if os(macOS)
        let up = w * 0.1
        #else
        let up = -w * 0.1
        #endif
        guard w > 0 else { return }
        for (i, d) in dots.enumerated() where d.animation(forKey: "bounce") == nil {
            let rise = CAKeyframeAnimation(keyPath: "transform.translation.y")
            rise.values = [0, up, 0, 0]
            let glow = CAKeyframeAnimation(keyPath: "opacity")
            glow.values = [0.45, 1, 0.45, 0.45]
            let g = CAAnimationGroup()
            g.animations = grid ? [glow] : [rise, glow]
            for k in [rise, glow] {
                k.keyTimes = [0, 0.25, 0.5, 1]
                k.timingFunctions = [CAMediaTimingFunction(name: .easeInEaseOut), CAMediaTimingFunction(name: .easeInEaseOut), CAMediaTimingFunction(name: .linear)]
            }
            g.duration = beat
            // A soft bounce needs few frames; at the display's 120 the window server recomposites the window nonstop.
            g.preferredFrameRateRange = CAFrameRateRange(minimum: 8, maximum: 15, preferred: 12)
            g.repeatCount = .infinity
            g.isRemovedOnCompletion = false
            g.beginTime = d.convertTime(CACurrentMediaTime(), from: nil) + Double(i) * (grid ? 0.25 : 0.18) * beat
            g.fillMode = .backwards
            d.opacity = 0.45
            d.add(g, forKey: "bounce")
        }
    }
}

#if os(macOS)
struct Dots: NSViewRepresentable {
    let color: CGColor
    let grid: Bool
    final class View: NSView {
        let dots: DotsLayer
        init(grid: Bool) {
            dots = DotsLayer(grid: grid)
            super.init(frame: .zero)
            wantsLayer = true
            layer?.addSublayer(dots)
        }
        required init?(coder: NSCoder) { fatalError() }
        override func layout() {
            super.layout()
            dots.frame = bounds
        }
        override func viewDidMoveToWindow() { dots.animate() }
    }
    func makeNSView(context: Context) -> View { View(grid: grid) }
    func updateNSView(_ v: View, context: Context) { v.dots.color = color }
}
#else
struct Dots: UIViewRepresentable {
    let color: CGColor
    let grid: Bool
    final class View: UIView {
        let dots: DotsLayer
        init(grid: Bool) {
            dots = DotsLayer(grid: grid)
            super.init(frame: .zero)
            isUserInteractionEnabled = false
            layer.addSublayer(dots)
            NotificationCenter.default.addObserver(self, selector: #selector(back), name: UIApplication.willEnterForegroundNotification, object: nil)
        }
        required init?(coder: NSCoder) { fatalError() }
        override func layoutSubviews() {
            super.layoutSubviews()
            dots.frame = bounds
        }
        override func didMoveToWindow() { dots.animate() }
        @objc private func back() { dots.animate() }
    }
    func makeUIView(context: Context) -> View { View(grid: grid) }
    func updateUIView(_ v: View, context: Context) { v.dots.color = color }
}
#endif

/// The turn's status under the last message: a turning spark and the time while it works, then how long it took.
struct Thinking: View {
    let started: Date?
    let activity: String?

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            TimelineView(.periodic(from: .now, by: 1)) { t in
                HStack(spacing: 7) {
                    Lava(size: compact ? 20 : 18)
                    Text(activity ?? "Working")
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .contentTransition(.opacity)
                        .animation(.easeOut(duration: 0.2), value: activity)
                    if let started {
                        Text(Self.span(t.date.timeIntervalSince(started))).monospacedDigit().foregroundStyle(Color.faint.opacity(0.7))
                    }
                }
                .font(.system(size: compact ? 14 : 12))
                .foregroundStyle(Color.faint)
            }
        }
    }

    static func span(_ s: TimeInterval) -> String {
        let s = Int(s)
        return s < 60 ? "\(s)s" : s < 3600 ? "\(s / 60)m \(s % 60)s" : "\(s / 3600)h \(s / 60 % 60)m"
    }
}

extension View {
    func card(_ radius: CGFloat = Radius.large) -> some View {
        background(Color.raised, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(Color.line, lineWidth: 0.5))
            .shadow(color: .black.opacity(0.06), radius: 12, y: 4)
    }
}
