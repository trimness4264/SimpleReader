import UIKit
import PDFKit

enum PageTurnOutcome {
    case settled
    case unchanged
    case restoreOrigin(Error?)
}

@MainActor protocol ReaderPageTurnDelegate: AnyObject {
    func canBeginPageTurn(isGesture: Bool) -> Bool
    func pageTurnWillBegin()
    func movePage(towardLeft: Bool) async throws -> Bool
    func pageTurnDidFinish(_ outcome: PageTurnOutcome) async
    func pageTurnWasCancelled(needsRestoration: Bool)
}

private final class ReaderContainerView: UIView {
    var onSizeWillChange: (() -> Void)?

    override var frame: CGRect {
        willSet {
            if frame.size != newValue.size { onSizeWillChange?() }
        }
    }

    override var bounds: CGRect {
        willSet {
            if bounds.size != newValue.size { onSizeWillChange?() }
        }
    }
}

/// Owns the preview, animator, and native drag for one turn of the viewport.
@MainActor private final class PageTurnTransition {
    enum Phase { case active, cleaningUp, finished }

    let surface: ReadiumPageTurnSurface?
    var navigationStarted = false
    var pendingButtonDirection: Bool?
    private(set) var phase = Phase.active
    private var preview: UIView?
    private weak var animatedContent: UIView?
    private var curl: PageCurlView?
    private var animator: UIViewPropertyAnimator?

    init(surface: ReadiumPageTurnSurface?) {
        self.surface = surface
    }

    func capturePreview(of content: UIView?, in viewport: UIView, below curl: PageCurlView? = nil) -> Bool {
        guard phase == .active, let content,
              let snapshot = content.snapshotView(afterScreenUpdates: curl != nil) else { return false }
        snapshot.frame = content.convert(content.bounds, to: viewport)
        snapshot.isUserInteractionEnabled = true
        guard phase == .active else { return false }
        preview = snapshot
        if let curl {
            viewport.insertSubview(snapshot, belowSubview: curl)
        } else {
            viewport.addSubview(snapshot)
        }
        if phase != .active {
            snapshot.removeFromSuperview()
            return false
        }
        return true
    }

    func animate(in viewport: UIView, content: UIView?, towardLeft: Bool, velocity: CGFloat,
                 isCurrent: @escaping @MainActor () -> Bool,
                 navigate: @MainActor () async -> Bool) async -> Bool {
        defer { clearPreview() }
        guard !UIAccessibility.isReduceMotionEnabled, viewport.window != nil, viewport.bounds.width > 0 else { return await navigate() }
        if let surface {
            let dragCurl = surface.dragCurl
            guard let curl = dragCurl ?? content.flatMap({ PageCurlView.capture($0, in: viewport) }) else {
                return await navigate()
            }
            self.curl = curl
            // Keep some paper over a chapter that is still loading. Remove the cover as soon as its content is ready.
            let target = preview != nil ? 1 : curl.progress + (curl.holdsPaper ? (1 - curl.progress) * 0.65 : 0)
            async let previewSettled: Void = curl.settle(to: target, towardLeft: towardLeft, velocity: velocity, isCurrent: isCurrent)
            let moved = await navigate()
            if moved, isCurrent() {
                preview?.removeFromSuperview()
                preview = nil
                curl.holdsPaper = false
            }
            await previewSettled
            guard isCurrent() else { return false }
            if moved || dragCurl != nil {
                await curl.settle(to: moved ? 1 : 0, towardLeft: towardLeft, velocity: velocity, isCurrent: isCurrent)
            }
            return moved && isCurrent()
        }
        guard let content, capturePreview(of: content, in: viewport), let preview else { return await navigate() }
        let size = viewport.bounds.size

        // PDF button navigation animates after PDFKit has moved.
        let moved = await navigate()
        guard moved, isCurrent(), content.superview === viewport,
              viewport.window != nil, viewport.bounds.size == size else { return false }
        viewport.layoutIfNeeded()
        guard isCurrent() else { return false }

        let offset = CGAffineTransform(translationX: towardLeft ? size.width : -size.width, y: 0)
        animatedContent = content
        content.transform = offset
        let timing = UICubicTimingParameters(controlPoint1: CGPoint(x: 0.22, y: 1), controlPoint2: CGPoint(x: 0.36, y: 1))
        let animator = UIViewPropertyAnimator(duration: 0.28, timingParameters: timing)
        self.animator = animator
        animator.addAnimations {
            content.transform = .identity
            preview.transform = offset.inverted()
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            animator.addCompletion { _ in continuation.resume() }
            animator.startAnimation()
        }
        return isCurrent()
    }

    func end(cancelled: Bool) {
        phase = .cleaningUp
        if !cancelled { surface?.endDrag() }
        clearPreview()
        if cancelled { surface?.cancelDrag() }
        phase = .finished
    }

    private func clearPreview() {
        curl?.removeFromSuperview()
        curl = nil
        let animator = animator
        let preview = preview
        self.animator = nil
        self.preview = nil
        if animator?.state == .active {
            animator?.stopAnimation(false)
            animator?.finishAnimation(at: .current)
        }
        preview?.removeFromSuperview()
        animatedContent?.transform = .identity
        animatedContent = nil
    }
}

@MainActor final class ReaderContainerController: UIViewController, UIGestureRecognizerDelegate {
    private var appeared = false
    private var layoutSize: CGSize = .zero
    private var layoutChanged = false
    private(set) var isLayoutSuspended = false
    private var transitioning = false
    private var activeTurn: PageTurnTransition?
    private var pageTurnSurface: ReadiumPageTurnSurface?
    var onLayout: ((CGSize, UIUserInterfaceIdiom) -> Void)?
    var onLayoutWillChange: (() -> Void)?
    var onLayoutDidChange: (() -> Void)?
    var onAppearanceChange: (() -> Void)?
    var onVisibilityChanged: ((Bool) -> Void)?
    var onPageTurnEnded: (() -> Void)?
    weak var pageTurnDelegate: ReaderPageTurnDelegate?
    var isTurningPage: Bool {
        guard let activeTurn else { return false }
        return activeTurn.phase != .finished
    }
    var allowsContentInteraction = true {
        didSet { updateContentInteraction() }
    }
    private var finishingTurn: PageTurnTransition? {
        didSet { updateContentInteraction() }
    }
    private lazy var pageTurnPan = UIPanGestureRecognizer(target: self, action: #selector(handlePageTurn(_:)))
    private var readerContentView: UIView? {
        children.first?.view ?? view.subviews.first(where: { $0 is PDFView })
    }

    override func loadView() {
        let surface = ReaderContainerView()
        surface.onSizeWillChange = { [weak self] in
            guard let self, !self.isLayoutSuspended else { return }
            self.layoutChanged = true
            self.onLayoutWillChange?()
        }
        surface.autoresizesSubviews = !isLayoutSuspended
        view = surface
        updateContentInteraction()
    }

    private func updateContentInteraction() {
        if isViewLoaded { view.isUserInteractionEnabled = allowsContentInteraction && finishingTurn == nil }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.clipsToBounds = true
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (controller: ReaderContainerController, _: UITraitCollection) in
            controller.onAppearanceChange?()
        }
        pageTurnPan.maximumNumberOfTouches = 1
        pageTurnPan.delegate = self
        view.addGestureRecognizer(pageTurnPan)
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        gestureRecognizer === pageTurnPan && beginPageTurn(translation: pageTurnPan.translation(in: view))
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard gestureRecognizer === pageTurnPan else { return false }
        pageTurnSurface?.updateNativePans()
        guard pageTurnSurface?.allowsDrag() != false,
              pageTurnDelegate?.canBeginPageTurn(isGesture: true) == true else { return false }
        return true
    }

    func beginPageTurn(translation: CGPoint) -> Bool {
        guard abs(translation.x) >= abs(translation.y) * 0.75, abs(translation.x) > 0,
              pageTurnSurface?.allowsDrag() != false,
              let turn = beginTurn(isGesture: true) else { return false }
        turn.surface?.beginDrag()
        return true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        gestureRecognizer === pageTurnPan && pageTurnSurface?.isFixedLayout == true
            && otherGestureRecognizer is UIPanGestureRecognizer && otherGestureRecognizer.view is UIScrollView
    }

    @objc func handlePageTurn(_ gesture: UIPanGestureRecognizer) {
        switch gesture.state {
        case .began, .changed:
            updatePageTurn(translation: gesture.translation(in: view))
        case .ended:
            finishPageTurn(translation: gesture.translation(in: view), velocity: gesture.velocity(in: view))
        case .cancelled, .failed:
            finishGesture(commit: false, translation: .zero, velocity: .zero)
        default:
            break
        }
    }

    func finishPageTurn(translation: CGPoint, velocity: CGPoint = .zero) {
        let projected = translation.x + velocity.x * 0.12
        let crossedThreshold = abs(projected) >= max(32, view.bounds.width * 0.2)
        let quickSwipe = abs(translation.x) >= 8 && abs(velocity.x) >= 450
            && translation.x * velocity.x > 0
        let commit = translation.x * projected > 0 && (crossedThreshold || quickSwipe)
        finishGesture(commit: commit, translation: translation, velocity: velocity)
    }

    private func finishGesture(commit: Bool, translation: CGPoint, velocity: CGPoint) {
        guard let turn = activeTurn, isCurrent(turn), finishingTurn !== turn else { return }
        let towardLeft = translation.x < 0
        let distance = abs(translation.x)
        if commit {
            turn.surface?.updateDrag(towardLeft: towardLeft, distance: distance, committing: true)
        }
        guard isCurrent(turn) else { return }
        finishingTurn = turn
        Task { [weak self] in
            await self?.settlePageTurn(turn, commit: commit, towardLeft: towardLeft, distance: distance,
                                      velocity: velocity.x, isGesture: true)
        }
    }

    /// Buttons and gestures share the same begin, completion, and cancellation ownership.
    func turnPage(towardLeft: Bool) async {
        if let turn = activeTurn, turn.surface != nil, finishingTurn === turn, isCurrent(turn) {
            turn.pendingButtonDirection = towardLeft
            return
        }
        guard let turn = beginButtonTurn() else { return }
        await performButtonTurn(towardLeft: towardLeft, turn: turn)
    }

    private func beginButtonTurn() -> PageTurnTransition? {
        guard let turn = beginTurn(isGesture: false) else { return nil }
        finishingTurn = turn
        return turn
    }

    private func performButtonTurn(towardLeft: Bool, turn: PageTurnTransition) async {
        guard isCurrent(turn) else { return }
        if let surface = turn.surface {
            surface.beginDrag()
            surface.updateDrag(towardLeft: towardLeft, distance: 0, committing: true)
        }
        await settlePageTurn(turn, commit: true, towardLeft: towardLeft, distance: 0, velocity: 0, isGesture: false)
    }

    private func settlePageTurn(_ turn: PageTurnTransition, commit: Bool, towardLeft: Bool, distance: CGFloat, velocity: CGFloat,
                                isGesture: Bool) async {
        guard isCurrent(turn) else { return }
        let completion: ReadiumPageTurnSurface.Completion
        if let surface = turn.surface {
            completion = await surface.finishDrag(commit: commit, towardLeft: towardLeft, distance: distance, velocity: velocity, isCurrent: {
                self.isCurrent(turn)
            }, capturePreview: { curl in
                turn.capturePreview(of: self.readerContentView, in: self.view, below: curl)
            })
        } else {
            completion = commit ? .navigate : .complete(committed: false)
        }
        guard isCurrent(turn) else { return }
        switch completion {
        case .navigate:
            await performPageTurn(towardLeft: towardLeft, turn: turn, velocity: velocity)
        case .complete(false) where !isGesture:
            await performPageTurn(towardLeft: towardLeft, turn: turn, velocity: velocity)
        case .complete(let committed):
            await completePageTurn(committed ? .settled : .unchanged, turn: turn)
        }
    }

    private func beginTurn(isGesture: Bool) -> PageTurnTransition? {
        guard activeTurn == nil, pageTurnDelegate?.canBeginPageTurn(isGesture: isGesture) == true else { return nil }
        let turn = PageTurnTransition(surface: pageTurnSurface)
        activeTurn = turn
        pageTurnDelegate?.pageTurnWillBegin()
        return isCurrent(turn) ? turn : nil
    }

    private func isCurrent(_ turn: PageTurnTransition) -> Bool {
        activeTurn === turn && turn.phase == .active
    }

    private func performPageTurn(towardLeft: Bool, turn: PageTurnTransition, velocity: CGFloat = 0) async {
        guard isCurrent(turn) else { return }
        finishingTurn = turn
        var failure: Error?
        let moved = await turn.animate(in: view, content: readerContentView, towardLeft: towardLeft, velocity: velocity,
            isCurrent: { self.isCurrent(turn) }) {
            do {
                guard self.isCurrent(turn) else { return false }
                turn.navigationStarted = true
                let moved = try await self.pageTurnDelegate?.movePage(towardLeft: towardLeft) == true
                guard self.isCurrent(turn) else { return false }
                if !moved {
                    turn.navigationStarted = false
                    return false
                }
                if let surface = turn.surface {
                    try await surface.waitForContent { self.isCurrent(turn) }
                }
                return self.isCurrent(turn)
            } catch is CancellationError {
                return false
            } catch {
                failure = error
                return false
            }
        }
        guard isCurrent(turn) else { return }
        let outcome: PageTurnOutcome
        if moved {
            outcome = .settled
        } else if turn.navigationStarted {
            outcome = .restoreOrigin(failure)
        } else {
            outcome = .unchanged
        }
        await completePageTurn(outcome, turn: turn)
    }

    private func completePageTurn(_ outcome: PageTurnOutcome, turn: PageTurnTransition) async {
        guard isCurrent(turn) else { return }
        // Do not unlock native pans until the settled position has been captured.
        await pageTurnDelegate?.pageTurnDidFinish(outcome)
        guard isCurrent(turn) else { return }
        let pendingDirection = turn.pendingButtonDirection
        endTurn(turn, cancelled: false)
        if case .restoreOrigin = outcome { return }
        guard let pendingDirection, let surface = turn.surface, pageTurnSurface === surface,
              let next = beginButtonTurn() else { return }
        Task { [weak self] in
            await self?.performButtonTurn(towardLeft: pendingDirection, turn: next)
        }
    }

    func updatePageTurn(translation: CGPoint) {
        guard let turn = activeTurn, isCurrent(turn), finishingTurn !== turn else { return }
        turn.surface?.updateDrag(towardLeft: translation.x == 0 ? nil : translation.x < 0, distance: abs(translation.x))
    }

    func cancelPageTransition() {
        guard let turn = activeTurn else { return }
        endTurn(turn, cancelled: true)
    }

    private func endTurn(_ turn: PageTurnTransition, cancelled: Bool) {
        guard isCurrent(turn) else { return }
        turn.end(cancelled: cancelled)
        // Keep the slot occupied until synchronous delegate notifications have finished.
        onPageTurnEnded?()
        if cancelled { pageTurnDelegate?.pageTurnWasCancelled(needsRestoration: turn.navigationStarted) }
        activeTurn = nil
        if finishingTurn === turn { finishingTurn = nil }
    }

    func suspendLayout() {
        isLayoutSuspended = true
        if isViewLoaded { view.autoresizesSubviews = false }
    }

    func resumeLayout() {
        guard isLayoutSuspended else { return }
        isLayoutSuspended = false
        guard isViewLoaded else { return }
        // Apply only the final viewport after any intermediate changes in the app switcher.
        let bounds = view.bounds
        if let content = readerContentView, content.bounds.size != bounds.size {
            onLayoutWillChange?()
            content.frame = bounds
            layoutChanged = true
        }
        view.autoresizesSubviews = true
        view.setNeedsLayout()
        view.layoutIfNeeded()
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        guard !isLayoutSuspended else {
            super.viewWillTransition(to: size, with: coordinator)
            return
        }
        transitioning = true
        onLayoutWillChange?()
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in
            self?.transitioning = false
            self?.onLayoutDidChange?()
        }
    }

    override func viewWillLayoutSubviews() {
        if !isLayoutSuspended, layoutSize != view.bounds.size {
            layoutSize = view.bounds.size
            layoutChanged = true
        }
        super.viewWillLayoutSubviews()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard !isLayoutSuspended else { return }
        onLayout?(view.bounds.size, traitCollection.userInterfaceIdiom)
        if layoutChanged && !transitioning { onLayoutDidChange?() }
        layoutChanged = false
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        appeared = true
        onVisibilityChanged?(true)
    }
    override func viewWillDisappear(_ animated: Bool) {
        appeared = false
        onVisibilityChanged?(false)
        cancelPageTransition()
        super.viewWillDisappear(animated)
    }
    func replaceChild(with child: UIViewController, pageTurnSurface: ReadiumPageTurnSurface? = nil) {
        cancelPageTransition()
        self.pageTurnSurface = pageTurnSurface
        for previous in children {
            previous.willMove(toParent: nil)
            if appeared { previous.beginAppearanceTransition(false, animated: false) }
            previous.view.removeFromSuperview()
            if appeared { previous.endAppearanceTransition() }
            previous.removeFromParent()
        }
        addChild(child)
        child.view.frame = view.bounds
        child.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        // UIKit forwards an in-flight parent appearance transition automatically.
        // Only start a separate transition when the parent has already appeared.
        if appeared { child.beginAppearanceTransition(true, animated: false) }
        view.addSubview(child.view)
        child.didMove(toParent: self)
        view.setNeedsLayout(); view.layoutIfNeeded()
        pageTurnSurface?.updateNativePans()
        if appeared { child.endAppearanceTransition() }
    }
}
