import UIKit
import WebKit

/// Keeps Readium's native scroll hierarchy and drag preview out of the reader container.
@MainActor final class ReadiumPageTurnSurface {
    private static let previewSlop: CGFloat = 16

    enum Completion {
        case navigate
        case complete(committed: Bool)
    }

    private struct Drag {
        let webView: WKWebView
        let pageOrigin: CGPoint
        let chapterScroll: UIScrollView?
        let chapterOrigin: CGPoint
        var curl: PageCurlView?
        var attemptedCapture = false
        var scroll: UIScrollView?
        var destination: CGPoint
        var crossesChapter = false
        var towardLeft: Bool?
        var distance: CGFloat = 0
    }

    private weak var content: UIView?
    private weak var viewport: UIView?
    let isFixedLayout: Bool
    private var drag: Drag?
    private var chapterPreviewTask: Task<Void, Never>?
    var dragCurl: PageCurlView? { drag?.curl }

    init(content: UIView, viewport: UIView, isFixedLayout: Bool) {
        self.content = content
        self.viewport = viewport
        self.isFixedLayout = isFixedLayout
    }

    func allowsDrag() -> Bool {
        guard isFixedLayout else { return true }
        guard let content, let viewport,
              let scroll = Self.visibleWebView(in: content, viewport: viewport)?.scrollView else { return false }
        return scroll.zoomScale <= scroll.minimumZoomScale * 1.01
    }

    func updateNativePans() {
        guard let content else { return }
        syncNativePans(in: content)
    }

    private func syncNativePans(in view: UIView) {
        if let web = view as? WKWebView {
            if !isFixedLayout, web.scrollView.panGestureRecognizer.isEnabled {
                web.scrollView.panGestureRecognizer.isEnabled = false
            }
            return
        }
        if let scroll = view as? UIScrollView, scroll.panGestureRecognizer.isEnabled {
            scroll.panGestureRecognizer.isEnabled = false
        }
        for child in view.subviews { syncNativePans(in: child) }
    }

    func beginDrag() {
        updateNativePans()
        guard let content, let viewport,
              let web = Self.visibleWebView(in: content, viewport: viewport) else { return }
        var ancestor = web.superview
        var chapter: UIScrollView?
        while let parent = ancestor, parent !== viewport {
            if let scroll = parent as? UIScrollView { chapter = scroll; break }
            ancestor = parent.superview
        }
        let origin = web.scrollView.contentOffset
        drag = Drag(webView: web, pageOrigin: origin, chapterScroll: chapter,
            chapterOrigin: chapter?.contentOffset ?? .zero, destination: origin)
    }

    func updateDrag(towardLeft requestedDirection: Bool?, distance: CGFloat, committing: Bool = false) {
        guard var drag else { return }
        let towardLeft = committing || distance > Self.previewSlop ? requestedDirection : nil
        let changedDirection = drag.towardLeft != towardLeft
        if changedDirection {
            // Reset the previous destination before revealing the other side.
            restoreOffsets(drag)
            drag.scroll = nil
        }
        drag.towardLeft = towardLeft
        drag.distance = distance
        let direction: CGFloat = towardLeft == true ? 1 : -1
        let page = drag.webView.scrollView
        // Match Readium's reflowable page rounding for both swipes and button turns.
        let pageWidth = max(1, page.bounds.width)
        let nextPageX = (drag.pageOrigin.x / pageWidth + direction).rounded() * pageWidth
        drag.crossesChapter = false
        if towardLeft == nil {
            drag.scroll = nil
        } else if !isFixedLayout && (0..<page.contentSize.width).contains(nextPageX) {
            drag.scroll = page
            drag.destination = CGPoint(x: nextPageX, y: drag.pageOrigin.y)
        } else if let chapter = drag.chapterScroll {
            let nextChapter = CGPoint(x: drag.chapterOrigin.x + direction * chapter.bounds.width, y: drag.chapterOrigin.y)
            drag.crossesChapter = canDisplay(offset: nextChapter, in: chapter)
            if drag.crossesChapter {
                let alreadyShowing = drag.scroll === chapter && chapter.contentOffset == nextChapter
                drag.scroll = alreadyShowing || hasLoadedChapter(at: nextChapter, in: chapter) ? chapter : nil
                drag.destination = nextChapter
            } else {
                drag.scroll = nil
            }
        } else {
            drag.scroll = nil
        }
        let reducesMotion = UIAccessibility.isReduceMotionEnabled
        let hasDestination = drag.scroll != nil || drag.crossesChapter
        if hasDestination, !reducesMotion, drag.curl == nil, (!drag.attemptedCapture || committing), let content, let viewport {
            // Keep the live page on screen until the finger actually starts turning it.
            drag.attemptedCapture = true
            drag.curl = PageCurlView.capture(content, in: viewport)
        }
        if let curl = drag.curl {
            if !reducesMotion {
                // Reveal a ready page once. A cold chapter can load behind paper while the curl follows the finger.
                curl.holdsPaper = drag.crossesChapter && drag.scroll == nil
                if let scroll = drag.scroll, scroll.contentOffset != drag.destination {
                    scroll.contentOffset = drag.destination
                }
                let width = max(1, curl.bounds.width - Self.previewSlop)
                let progress = hasDestination ? min(max(0, distance - Self.previewSlop) / width, 1) : 0
                if curl.progress != progress || changedDirection { curl.show(progress, towardLeft: towardLeft == true) }
            } else {
                restoreOffsets(drag)
                curl.holdsPaper = false
                curl.show(0, towardLeft: towardLeft == true)
            }
        }
        self.drag = drag
        watchChapterPreview(!committing && !reducesMotion && drag.curl != nil && drag.crossesChapter)
    }

    private func watchChapterPreview(_ enabled: Bool) {
        guard enabled else {
            chapterPreviewTask?.cancel()
            chapterPreviewTask = nil
            return
        }
        guard chapterPreviewTask == nil else { return }
        // Readium lays out the chapter strip as each preload finishes, resetting its offset to the current chapter.
        chapterPreviewTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(32)) }
                catch { return }
                guard !Task.isCancelled, let self, let drag = self.drag else { return }
                self.updateDrag(towardLeft: drag.towardLeft, distance: drag.distance)
            }
        }
    }

    func finishDrag(commit: Bool, towardLeft: Bool, distance: CGFloat, velocity: CGFloat, isCurrent: @escaping @MainActor () -> Bool,
                    capturePreview: (PageCurlView) -> Bool) async -> Completion {
        watchChapterPreview(false)
        guard let drag else { return commit ? .navigate : .complete(committed: false) }
        let curl = UIAccessibility.isReduceMotionEnabled ? nil : drag.curl
        if commit, drag.crossesChapter {
            // Keep the revealed chapter under the curl while Readium updates its index from the origin.
            if let curl { curl.holdsPaper = drag.scroll == nil || !capturePreview(curl) }
            guard isCurrent() else { return .complete(committed: false) }
            restoreOffsets(drag)
            return .navigate
        }
        if commit, let scroll = drag.scroll {
            if scroll.contentOffset != drag.destination { scroll.contentOffset = drag.destination }
            await curl?.settle(to: 1, towardLeft: towardLeft, velocity: velocity, isCurrent: isCurrent)
            return .complete(committed: isCurrent())
        }
        let previewDirection = drag.towardLeft ?? towardLeft
        if let curl, distance > Self.previewSlop, curl.progress * curl.bounds.width > Self.previewSlop {
            // Only retract an established fold. A brief nudge should end when the finger lifts.
            await curl.settle(to: 0, towardLeft: previewDirection, velocity: velocity, isCurrent: isCurrent)
        }
        guard isCurrent() else { return .complete(committed: false) }
        if let curl {
            curl.show(0, towardLeft: previewDirection)
            curl.holdsPaper = false
        }
        restoreOffsets(drag)
        // Leave the restored page covered until its scroll offsets have reached a displayed frame.
        await curl?.waitForRestoredFrame(isCurrent: isCurrent)
        return .complete(committed: false)
    }

    func endDrag() {
        watchChapterPreview(false)
        drag?.curl?.removeFromSuperview()
        drag = nil
    }

    func cancelDrag() {
        guard let drag else { return }
        restoreOffsets(drag)
        endDrag()
    }

    private func restoreOffsets(_ drag: Drag) {
        if drag.webView.scrollView.contentOffset != drag.pageOrigin {
            drag.webView.scrollView.contentOffset = drag.pageOrigin
        }
        if let chapter = drag.chapterScroll, chapter.contentOffset != drag.chapterOrigin {
            chapter.contentOffset = drag.chapterOrigin
        }
    }

    func waitForContent(isCurrent: @MainActor () -> Bool) async throws {
        guard let content, let viewport else { throw CancellationError() }
        // Readium resumes navigation before unhiding a cold chapter's scroll view.
        // Observe UIKit visibility instead of guessing a rendering delay.
        for _ in 0..<120 {
            guard isCurrent(), viewport.window != nil else { throw CancellationError() }
            if let visible = Self.presentedWebView(in: content, viewport: viewport),
               drag?.crossesChapter != true || visible !== drag?.webView { return }
            try await Task.sleep(nanoseconds: 16_000_000)
        }
        throw NSError(domain: "Reader", code: 1, userInfo: [NSLocalizedDescriptionKey: String(localized: "Chapter content isn’t visible yet. Try again.")])
    }

    private func canDisplay(offset: CGPoint, in scroll: UIScrollView) -> Bool {
        offset.x >= -scroll.adjustedContentInset.left - 1
            && offset.x <= scroll.contentSize.width - scroll.bounds.width + scroll.adjustedContentInset.right + 1
    }

    static func presentedWebView(in content: UIView, viewport: UIView) -> WKWebView? {
        visibleWebView(in: content, viewport: viewport, requireLoaded: true)
    }

    private static func visibleWebView(in content: UIView, viewport: UIView, requireLoaded: Bool = false) -> WKWebView? {
        findWebView(in: content) { web in
            let visible = web.convert(web.bounds, to: viewport).intersection(viewport.bounds)
            return visible.width > viewport.bounds.width / 2 && visible.height > viewport.bounds.height / 2
                && web.scrollView.alpha > 0.99 && (!requireLoaded || !web.isLoading)
        }
    }

    private func hasLoadedChapter(at offset: CGPoint, in scroll: UIScrollView) -> Bool {
        let target = CGRect(origin: offset, size: scroll.bounds.size)
        return scroll.subviews.contains { content in
            Self.findWebView(in: content, matching: { web in
                let overlap = web.convert(web.bounds, to: scroll).intersection(target)
                return overlap.width > target.width / 2 && web.scrollView.alpha > 0.99 && !web.isLoading
            }) != nil
        }
    }

    private static func findWebView(in content: UIView, matching predicate: (WKWebView) -> Bool) -> WKWebView? {
        guard !content.isHidden, content.alpha > 0.99 else { return nil }
        if let web = content as? WKWebView { return predicate(web) ? web : nil }
        for child in content.subviews {
            if let web = findWebView(in: child, matching: predicate) { return web }
        }
        return nil
    }
}
