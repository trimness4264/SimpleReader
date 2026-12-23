import UIKit

@MainActor final class PageCurlView: UIView {
    private let flat = CALayer()
    private let shadow = CAGradientLayer()
    private let front = (0..<8).map { _ in CALayer() }
    private let back = (0..<8).map { _ in CALayer() }
    private let tail = CALayer()
    private let frontShade = CAGradientLayer()
    private let backShade = CAGradientLayer()
    private let paper: CGColor
    private let pixel: CGFloat
    private(set) var progress: CGFloat = 0
    var holdsPaper = false {
        didSet {
            guard holdsPaper != oldValue else { return }
            layer.backgroundColor = holdsPaper ? paper : nil
            isHidden = progress >= 1 && !holdsPaper
        }
    }

    static func capture(_ content: UIView, in viewport: UIView) -> PageCurlView? {
        let frame = content.convert(content.bounds, to: viewport)
        guard viewport.window != nil, frame.width > 0, frame.height > 0 else { return nil }
        let paper = (content.backgroundColor ?? UIColor.systemBackground).resolvedColor(with: content.traitCollection)
        let format = UIGraphicsImageRendererFormat()
        format.scale = min(viewport.traitCollection.displayScale, 2)
        format.opaque = true
        let rect = CGRect(origin: .zero, size: frame.size)
        func render(afterScreenUpdates: Bool) -> CGImage? {
            var captured = false
            let image = UIGraphicsImageRenderer(size: frame.size, format: format).image { context in
                context.cgContext.setFillColor(paper.cgColor)
                context.cgContext.fill(rect)
                captured = content.drawHierarchy(in: rect, afterScreenUpdates: afterScreenUpdates)
            }
            return captured ? image.cgImage : nil
        }
        guard let bitmap = render(afterScreenUpdates: false) ?? render(afterScreenUpdates: true) else { return nil }
        let curl = PageCurlView(frame: frame, bitmap: bitmap, paper: paper,
            displayScale: viewport.traitCollection.displayScale)
        viewport.addSubview(curl)
        return curl
    }

    private init(frame: CGRect, bitmap: CGImage, paper: UIColor, displayScale: CGFloat) {
        self.paper = paper.cgColor
        pixel = 1 / max(1, displayScale)
        super.init(frame: frame)
        clipsToBounds = true
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        var brightness: CGFloat = 1
        paper.getWhite(&brightness, alpha: nil)
        let shadowColor = brightness < 0.5 ? UIColor.white.withAlphaComponent(0.12) : UIColor.black.withAlphaComponent(0.15)
        shadow.colors = [shadowColor.cgColor, shadowColor.withAlphaComponent(0).cgColor]
        layer.addSublayer(shadow)
        flat.contents = bitmap
        layer.addSublayer(flat)
        for strip in front {
            strip.contents = bitmap
            layer.addSublayer(strip)
        }
        frontShade.colors = [paper.withAlphaComponent(0).cgColor, paper.withAlphaComponent(0.08).cgColor,
            paper.withAlphaComponent(0.76).cgColor]
        layer.addSublayer(frontShade)
        for strip in back + [tail] {
            strip.contents = bitmap
            layer.addSublayer(strip)
        }
        backShade.colors = [paper.withAlphaComponent(0.76).cgColor, paper.withAlphaComponent(0.88).cgColor]
        layer.addSublayer(backShade)
        show(0, towardLeft: true)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ progress: CGFloat, towardLeft: Bool) {
        self.progress = min(max(progress, 0), 1)
        let width = bounds.width
        let height = bounds.height
        let pulled = width * self.progress
        let crease = width - pulled
        let radius = min(pulled * 0.52, width * 0.15, crease * 0.32)
        let bending = radius > 0.5

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        isHidden = self.progress >= 1 && !holdsPaper
        flat.frame = CGRect(x: towardLeft ? 0 : pulled, y: 0, width: crease, height: height)
        flat.contentsRect = CGRect(x: flat.frame.minX / width, y: 0, width: crease / width, height: 1)
        shadow.isHidden = !bending
        frontShade.isHidden = !bending
        backShade.isHidden = !bending
        tail.isHidden = true
        guard bending else {
            for strip in front { strip.isHidden = true }
            for strip in back { strip.isHidden = true }
            return
        }

        let shadowWidth = min(radius * 1.5, pulled)
        shadow.frame = CGRect(x: towardLeft ? crease : pulled - shadowWidth, y: 0, width: shadowWidth, height: height)
        shadow.startPoint = CGPoint(x: towardLeft ? 0 : 1, y: 0.5)
        shadow.endPoint = CGPoint(x: towardLeft ? 1 : 0, y: 0.5)

        // Both sides meet at the same projected edge. Use shared endpoints so no gap shows through.
        let fold = CGFloat.pi / 2
        let end = min(pulled / radius, .pi)
        func render(_ strips: [CALayer], from start: CGFloat, to end: CGFloat, reversed: Bool) {
            let step = (end - start) / CGFloat(strips.count)
            var angle = start
            for strip in strips {
                let next = angle + step
                place(strip, source: (crease + radius * angle)...(crease + radius * next),
                    projectedStart: crease + radius * sin(angle), projectedEnd: crease + radius * sin(next),
                    towardLeft: towardLeft, reversed: reversed)
                angle = next
            }
        }
        render(front, from: 0, to: fold, reversed: false)
        render(back, from: fold, to: end, reversed: true)

        let arcEnd = crease + radius * end
        let tailWidth = max(0, width - arcEnd)
        if tailWidth > pixel {
            place(tail, source: arcEnd...width, projectedStart: crease, projectedEnd: crease - tailWidth,
                towardLeft: towardLeft, reversed: true)
        }
        // Shade each face continuously across the layer boundaries.
        let backStart = tailWidth > pixel ? crease - tailWidth : crease + radius * sin(end)
        shade(frontShade, from: crease, to: crease + radius, towardLeft: towardLeft)
        shade(backShade, from: crease + radius, to: backStart, towardLeft: towardLeft)
    }

    private func place(_ strip: CALayer, source: ClosedRange<CGFloat>, projectedStart: CGFloat, projectedEnd: CGFloat,
                       towardLeft: Bool, reversed: Bool) {
        let width = bounds.width
        let center = (projectedStart + projectedEnd) / 2
        strip.isHidden = false
        strip.bounds = CGRect(x: 0, y: 0, width: abs(projectedEnd - projectedStart) + pixel, height: bounds.height)
        strip.position = CGPoint(x: towardLeft ? center : width - center, y: bounds.midY)
        strip.contentsRect = CGRect(x: (towardLeft ? source.lowerBound : width - source.upperBound) / width,
            y: 0, width: (source.upperBound - source.lowerBound) / width, height: 1)
        strip.setAffineTransform(CGAffineTransform(scaleX: reversed ? -1 : 1, y: 1))
    }

    private func shade(_ gradient: CAGradientLayer, from start: CGFloat, to end: CGFloat, towardLeft: Bool) {
        let x = towardLeft ? min(start, end) : bounds.width - max(start, end)
        let startsOnLeft = (start < end) == towardLeft
        gradient.frame = CGRect(x: x - pixel / 2, y: 0, width: abs(end - start) + pixel, height: bounds.height)
        gradient.startPoint = CGPoint(x: startsOnLeft ? 0 : 1, y: 0.5)
        gradient.endPoint = CGPoint(x: startsOnLeft ? 1 : 0, y: 0.5)
    }

    func settle(to target: CGFloat, towardLeft: Bool, velocity: CGFloat, isCurrent: @escaping @MainActor () -> Bool) async {
        let origin = progress
        guard origin != target, isCurrent() else { return }
        let distance = abs(target - origin) * bounds.width
        let duration = min(0.28, max(0.10, distance / max(abs(velocity), 1500)))
        let start = CACurrentMediaTime()
        await PageCurlAnimation(isCurrent: isCurrent) { link in
            let fraction = UIAccessibility.isReduceMotionEnabled ? 1 : min(1, (link.targetTimestamp - start) / duration)
            self.show(origin + (target - origin) * (1 - pow(1 - fraction, 3)), towardLeft: towardLeft)
            return fraction >= 1
        }.run()
    }

    func waitForRestoredFrame(isCurrent: @escaping @MainActor () -> Bool) async {
        let restoredAt = CACurrentMediaTime()
        await PageCurlAnimation(isCurrent: isCurrent) { link in
            link.timestamp >= restoredAt
        }.run()
    }
}

@MainActor private final class PageCurlAnimation {
    private let isCurrent: @MainActor () -> Bool
    private let isFinished: @MainActor (CADisplayLink) -> Bool
    private var continuation: CheckedContinuation<Void, Never>?

    init(isCurrent: @escaping @MainActor () -> Bool, isFinished: @escaping @MainActor (CADisplayLink) -> Bool) {
        self.isCurrent = isCurrent
        self.isFinished = isFinished
    }

    func run() async {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
            link.add(to: .main, forMode: .common)
        }
    }

    @objc private func tick(_ link: CADisplayLink) {
        if isCurrent(), !isFinished(link) { return }
        link.invalidate()
        continuation?.resume()
        continuation = nil
    }
}
