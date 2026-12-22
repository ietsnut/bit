#if os(iOS)
import SwiftUI

/// Full-screen images, like Photos: pinch or double-tap to zoom, swipe sideways through the chat's images, tap to hide
/// the bar, and pull down to close.
struct Viewer: View {
    let files: [File]
    let close: () -> Void
    @State private var current: String?
    @State private var bare = false
    /// How far the image is pulled down (or up).
    @State private var pull: CGFloat = 0

    init(files: [File], file: File, close: @escaping () -> Void) {
        self.files = files.contains(file) ? files : [file]
        self.close = close
        _current = State(initialValue: file.id)
    }

    private var index: Int { files.firstIndex { $0.id == current } ?? 0 }

    private func step(_ by: Int) {
        guard files.indices.contains(index + by) else { return }
        withAnimation(.snappy) { current = files[index + by].id }
    }

    var body: some View {
        NavigationStack {
            ScrollView(.horizontal) {
                LazyHStack(spacing: 0) {
                    ForEach(files) { f in
                        page(f).containerRelativeFrame([.horizontal, .vertical])
                    }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.paging)
            .scrollPosition(id: $current)
            .scrollIndicators(.hidden)
            .scrollEdgeEffectHidden(true, for: .all)
            .offset(y: pull)
            .ignoresSafeArea()
            .background(Color.black.opacity(1 - min(0.6, abs(pull) / 400)).ignoresSafeArea())
            .background {
                // Arrow keys, on a keyboard attached to the iPhone.
                Button("Previous") { step(-1) }.keyboardShortcut(.leftArrow, modifiers: []).hidden()
                Button("Next") { step(1) }.keyboardShortcut(.rightArrow, modifiers: []).hidden()
            }
            .navigationTitle(files.count > 1 ? "\(index + 1) of \(files.count)" : "")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button(role: .close, action: close).keyboardShortcut(.cancelAction) }
            }
            .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbarVisibility(bare || pull != 0 ? .hidden : .visible, for: .navigationBar)
            .containerBackground(.clear, for: .navigation)
        }
        .statusBarHidden(bare)
        .presentationBackground(.clear)
    }

    @ViewBuilder private func page(_ f: File) -> some View {
        // Asks the Mac for the image when it isn't here yet, and redraws once it is.
        if Pictures.shared.image(f) != nil {
            Zoom(file: f, current: f.id == current, tap: { withAnimation(.easeInOut(duration: 0.2)) { bare.toggle() } }) { y, ended in
                if !ended { pull = y } else if abs(y) > 120 { close() } else { withAnimation(.snappy) { pull = 0 } }
            }
        } else {
            ProgressView().tint(.white)
        }
    }
}

/// One image in UIKit's own zooming scroll view, which pans, bounces and hands over to the next image at its edges.
private struct Zoom: UIViewRepresentable {
    let file: File
    let current: Bool
    let tap: () -> Void
    /// The vertical pull while it isn't zoomed in, and whether the finger let go.
    let pull: (CGFloat, Bool) -> Void

    func makeUIView(context: Context) -> Pane {
        let image = (file.data ?? file.ref.flatMap(Blobs.load)).flatMap(UIImage.init(data:))
        return Pane(image)
    }

    func updateUIView(_ v: Pane, context: Context) {
        v.tapped = tap
        v.pulled = pull
        // Swiped to another image: this one is whole again when you come back.
        if !current, v.zoomScale != 1 { v.setZoomScale(1, animated: false) }
    }

    final class Pane: UIScrollView, UIScrollViewDelegate {
        var tapped: () -> Void = {}
        var pulled: (CGFloat, Bool) -> Void = { _, _ in }
        private let picture: UIImageView
        private var laid: CGSize = .zero
        private lazy var puller = UIPanGestureRecognizer(target: self, action: #selector(drag))

        init(_ image: UIImage?) {
            picture = UIImageView(image: image)
            super.init(frame: .zero)
            picture.isAccessibilityElement = true
            picture.accessibilityLabel = "Image"
            picture.accessibilityTraits = .image
            addSubview(picture)
            delegate = self
            showsVerticalScrollIndicator = false
            showsHorizontalScrollIndicator = false
            contentInsetAdjustmentBehavior = .never
            topEdgeEffect.isHidden = true
            bottomEdgeEffect.isHidden = true
            decelerationRate = .fast
            let double = UITapGestureRecognizer(target: self, action: #selector(twice))
            double.numberOfTapsRequired = 2
            let single = UITapGestureRecognizer(target: self, action: #selector(once))
            single.require(toFail: double)
            puller.maximumNumberOfTouches = 1
            [double, single, puller].forEach(addGestureRecognizer)
        }
        required init?(coder: NSCoder) { fatalError() }

        override func layoutSubviews() {
            super.layoutSubviews()
            if laid != bounds.size, bounds.width > 0, bounds.height > 0, let size = picture.image?.size, size.width > 0, size.height > 0 {
                laid = bounds.size
                zoomScale = 1
                let fit = min(bounds.width / size.width, bounds.height / size.height)
                picture.frame = CGRect(x: 0, y: 0, width: size.width * fit, height: size.height * fit)
                contentSize = picture.frame.size
                // Far enough in to see the image's own pixels, however large it is.
                maximumZoomScale = max(4, 2 / fit)
            }
            center()
        }

        /// Keeps an image smaller than the screen in the middle of it.
        private func center() {
            let x = max(0, (bounds.width - contentSize.width) / 2), y = max(0, (bounds.height - contentSize.height) / 2)
            let inset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
            if contentInset != inset { contentInset = inset }
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { picture }
        func scrollViewDidZoom(_ scrollView: UIScrollView) { center() }

        @objc private func once() { tapped() }

        /// Zooms to where you tapped, at least until the image fills the screen; again goes back.
        @objc private func twice(_ g: UITapGestureRecognizer) {
            guard zoomScale <= 1.01 else { return setZoomScale(1, animated: true) }
            let size = picture.bounds.size
            guard size.width > 0, size.height > 0 else { return }
            let scale = min(maximumZoomScale, max(2.5, bounds.width / size.width, bounds.height / size.height))
            let p = g.location(in: picture), w = bounds.width / scale, h = bounds.height / scale
            zoom(to: CGRect(x: p.x - w / 2, y: p.y - h / 2, width: w, height: h), animated: true)
        }

        override func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
            guard zoomScale <= 1.01 else { return g !== puller && super.gestureRecognizerShouldBegin(g) }
            // Whole on screen, there's nothing to pan: up and down pulls it away, sideways goes to the next image.
            if g === panGestureRecognizer { return false }
            if g === puller { let v = puller.velocity(in: self); return abs(v.y) > abs(v.x) }
            return super.gestureRecognizerShouldBegin(g)
        }

        @objc private func drag() {
            // In the window: the image itself moves along with the finger.
            let y = puller.translation(in: window).y
            switch puller.state {
            case .changed: pulled(y, false)
            case .ended: pulled(y, true)
            case .cancelled, .failed: pulled(0, true)
            default: break
            }
        }
    }
}
#endif
