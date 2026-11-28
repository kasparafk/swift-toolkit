//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import Foundation
import ReadiumInternal
import ReadiumShared
import UIKit
import WebKit

/// A view rendering a spread of resources with a reflowable layout.
final class EPUBReflowableSpreadView: EPUBSpreadView {
    private var topConstraint: NSLayoutConstraint!
    private var bottomConstraint: NSLayoutConstraint!

    private static let reflowableScript = loadScript(named: "readium-reflowable")

    required init(
        viewModel: EPUBNavigatorViewModel,
        spread: EPUBSpread,
        scripts: [WKUserScript],
        animatedLoad: Bool
    ) {
        super.init(
            viewModel: viewModel,
            spread: spread,
            scripts: [
                WKUserScript(source: Self.reflowableScript, injectionTime: .atDocumentStart, forMainFrameOnly: false),
            ],
            animatedLoad: animatedLoad
        )
    }

    override func clear() {
        super.clear()

        // Clean up go to continuations.
        for continuation in goToContinuations {
            continuation.resume()
        }
        goToContinuations.removeAll()

        scrollDidEnd()
    }

    override func setupWebView() {
        super.setupWebView()

        scrollView.bounces = false
        // Since iOS 16, the default value of alwaysBounceX seems to be true
        // for web views.
        scrollView.alwaysBounceVertical = false
        scrollView.alwaysBounceHorizontal = false

        scrollView.isPagingEnabled = !viewModel.scroll

        webView.translatesAutoresizingMaskIntoConstraints = false
        topConstraint = webView.topAnchor.constraint(equalTo: topAnchor)
        topConstraint.priority = .defaultHigh
        bottomConstraint = webView.bottomAnchor.constraint(equalTo: bottomAnchor)
        bottomConstraint.priority = .defaultHigh
        NSLayoutConstraint.activate([
            topConstraint, bottomConstraint,
            webView.leadingAnchor.constraint(equalTo: leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        updateContentInset()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        updateContentInset()
    }

    override func loadSpread() {
        guard spread.readingOrderIndices.count == 1 else {
            log(.error, "Only one document at a time can be displayed in a reflowable spread")
            return
        }
        let url = viewModel.url(to: spread.first.link)
        webView.load(URLRequest(url: url.url))
    }

    override func applySettings() {
        super.applySettings()

        // Disables paginated mode if scroll is on.
        scrollView.isPagingEnabled = !viewModel.scroll

        updateContentInset()
    }

    private func updateContentInset() {
        let contentInset = delegate?.spreadViewContentInset(self) ?? .zero

        if viewModel.scroll {
            topConstraint.constant = 0
            bottomConstraint.constant = 0
            scrollView.contentInset = contentInset

        } else {
            topConstraint.constant = contentInset.top
            bottomConstraint.constant = -contentInset.bottom
            scrollView.contentInset = .zero
        }
    }

    override func convertPointToNavigatorSpace(_ point: CGPoint) -> CGPoint {
        var point = point
        if viewModel.scroll {
            if scrollView.contentOffset.x < 0 {
                point.x += abs(scrollView.contentOffset.x)
            }
            if scrollView.contentOffset.y < 0 {
                point.y += abs(scrollView.contentOffset.y)
            }
        }
        point.x += webView.frame.minX
        point.y += webView.frame.minY
        return point
    }

    override func convertRectToNavigatorSpace(_ rect: CGRect) -> CGRect {
        var rect = rect
        rect.origin = convertPointToNavigatorSpace(rect.origin)
        return rect
    }

    // MARK: - Location and progression

    override func progression(in index: ReadingOrder.Index) -> ClosedRange<Double> {
        guard
            spread.first.index == index,
            let progression = progression
        else {
            return 0 ... 0
        }
        return progression
    }

    override func spreadDidLoad() async {
        let link = spread.first.link
        if let linkJSON = try? link.jsonString() {
            await evaluateScript("readium.link = \(linkJSON);")
        }

        // Instead of fixed delays (0.2 seconds before moving to the pending location, 0.3 more
        // after it when it isn't the resource's start), waits until the layout is ready, never
        // longer than those delays. Moving before the columns are laid out lands at the wrong
        // spot, so the first wait covers web fonts and the pagination script's own setup.
        let before = await waitForLayout(.beforeMove, timeout: 0.2)
        guard !Task.isCancelled else { return }

        let location = pendingLocation
        await go(to: location.location, animated: location.animated)
        guard !Task.isCancelled else { return }

        // Once the page has moved, waits for the move to be drawn and for the layout and the page
        // to stay put, over a longer quiet spell when the layout was still changing before the
        // move (never longer than the old 0.3 seconds). If the move didn't take, or the layout
        // changed since (a web font that arrived late), moves to the location again before the
        // page is shown.
        let after = await waitForLayout(.afterMove, timeout: 0.3, quietFrames: before?.timedOut == false ? 2 : 6)
        guard !Task.isCancelled else { return }
        log(.debug, "After the move: \(after.map { "moved \($0.moved), timed out \($0.timedOut), \($0.size)" } ?? "no reply")")
        if let after, !after.moved, location.location.isPastResourceStart {
            // The move didn't take, which happens when the pagination wasn't ready yet: the page
            // is still at the resource's start. Waits for the layout once more and moves again.
            log(.debug, "Moving to the pending location again: the first move left the page at the start")
            _ = await waitForLayout(.beforeMove, timeout: 0.3)
            guard !Task.isCancelled else { return }
            await go(to: location.location, animated: false)
            _ = await waitForLayout(.afterMove, timeout: 0.1)
            guard !Task.isCancelled else { return }
        } else if let before, let after, after.moved, after.size != before.size {
            await go(to: location.location, animated: false)
            _ = await waitForLayout(.afterMove, timeout: 0.1)
            guard !Task.isCancelled else { return }
        }

        // Reports the restored location now, as the spread is shown, instead of 0.3 seconds
        // later through the scroll debounce.
        if previousProgression != nil {
            NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(notifyPagesDidChange), object: nil)
            notifyPagesDidChange()
        }
    }

    private enum LayoutWait: String {
        /// Before moving to the pending location.
        case beforeMove
        /// After moving to it. Ends at once when the page is still at the resource's start.
        case afterMove
    }

    private struct Layout {
        /// The scrolling element's content size and the viewport size.
        var size: String
        /// Whether the page is off the resource's start.
        var moved: Bool
        /// Whether the layout was still changing when the wait gave up.
        var timedOut: Bool
    }

    /// Waits until the web fonts have loaded, the pagination script has seen the viewport, and
    /// the document's size (and after the move, the scroll position) has stayed the same for
    /// `quietFrames` samples, and returns the layout then.
    /// Never waits longer than `timeout`, also when animation frames are throttled, the web
    /// content process doesn't answer or the task is cancelled (the spread was closed). Returns
    /// nil when the page didn't answer.
    private func waitForLayout(_ wait: LayoutWait, timeout: TimeInterval, quietFrames: Int = 2) async -> Layout? {
        guard !Task.isCancelled else { return nil }
        let once = OnceContinuation()
        let reply: Any? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                once.set(continuation)
                webView.callAsyncJavaScript(
                    Self.layoutWaitScript,
                    arguments: ["wait": wait.rawValue, "timeout": timeout * 1000, "quiet": quietFrames],
                    in: nil,
                    in: .page
                ) { result in
                    once.resume(try? result.get())
                }
                // In case the page never answers (its process is suspended or gone).
                Task { @MainActor in
                    try? await Task.sleep(seconds: timeout + 0.05)
                    once.resume(nil)
                }
            }
        } onCancel: {
            Task { @MainActor in once.resume(nil) }
        }
        guard
            let body = reply as? [String: Any],
            let size = body["size"] as? String
        else {
            log(.debug, "No layout reply from the page (\(wait.rawValue))")
            return nil
        }
        let timedOut = body["timedOut"] as? Bool ?? true
        if timedOut {
            log(.debug, "Layout still changing after \(timeout) s (\(wait.rawValue))")
        }
        return Layout(size: size, moved: body["moved"] as? Bool ?? true, timedOut: timedOut)
    }

    /// A continuation resumed by whichever comes first; later calls are ignored.
    @MainActor
    private final class OnceContinuation {
        private var continuation: CheckedContinuation<Any?, Never>?
        private var resumed = false

        func set(_ continuation: CheckedContinuation<Any?, Never>) {
            if resumed {
                continuation.resume(returning: nil)
            } else {
                self.continuation = continuation
            }
        }

        func resume(_ value: Any?) {
            guard !resumed else { return }
            resumed = true
            continuation?.resume(returning: value)
            continuation = nil
        }
    }

    /// See `waitForLayout`. `quiet` is how many samples in a row must match. Samples on animation frames, with a timer as a fallback when frames
    /// are throttled. Readium's `ResizeObserver` sets the page width used to snap to a column on
    /// the frame after its first callback, so the wait observes the body too and needs one
    /// frame after its own first callback (delivered after Readium's).
    private static let layoutWaitScript = """
    var root = document.scrollingElement || document.documentElement;
    function size() {
      return root.scrollWidth + "x" + root.scrollHeight + "/" + window.innerWidth + "x" + window.innerHeight;
    }
    function moved() { return window.scrollX !== 0 || window.scrollY !== 0; }
    if (wait === "afterMove" && !moved()) {
      return { timedOut: false, size: size(), moved: false };
    }
    return await new Promise(function (resolve) {
      var done = false, observed = false, last = null, stable = 0, pending = 0;
      var observer = new ResizeObserver(function () {
        requestAnimationFrame(function () { observed = true; });
      });
      observer.observe(document.body || root);
      function finish(timedOut) {
        if (done) { return; }
        done = true;
        observer.disconnect();
        resolve({ timedOut: timedOut, size: size(), moved: moved() });
      }
      setTimeout(function () { finish(true); }, timeout);
      function sample() {
        if (done) { return; }
        // After the move, the page must also stay where it was moved to.
        var now = size() + (wait === "afterMove" ? "@" + window.scrollX + "," + window.scrollY : "");
        var fontsLoaded = !document.fonts || document.fonts.status === "loaded";
        if (now === last && fontsLoaded && (observed || wait === "afterMove")) {
          stable += 1;
        } else {
          stable = 0;
          last = now;
        }
        if (stable >= quiet) { finish(false); } else { next(); }
      }
      function next() {
        var token = ++pending;
        function step() { if (token === pending) { sample(); } }
        requestAnimationFrame(step);
        setTimeout(step, 50);
      }
      next();
    });
    """

    override func go(to direction: EPUBSpreadView.Direction, options: NavigatorGoOptions) async -> Bool {
        guard !viewModel.scroll else {
            return await super.go(to: direction, options: options)
        }

        let factor: CGFloat = {
            switch direction {
            case .left:
                return -1
            case .right:
                return 1
            }
        }()

        guard scrollView.bounds.width > 0 else { return false }
        let offsetX = scrollView.bounds.width * factor
        let targetX = round((scrollView.contentOffset.x + offsetX) / offsetX) * offsetX
        guard 0 ..< scrollView.contentSize.width ~= targetX else {
            return false
        }

        // We use JavaScript instead of `UIScrollView.setContentOffset()` to
        // prevent glitches when turning pages without animation.
        // See https://github.com/readium/swift-toolkit/issues/737#issuecomment-4090386881
        //
        // `scrollBy` is used instead of `scrollTo` because RTL content uses
        // negative `window.scrollX` values in WKWebView, whereas UIKit's
        // `contentOffset.x` is always non-negative. A relative displacement
        // (`offsetX`) is coordinate-system agnostic and works for both LTR and
        // RTL.
        let behavior = options.animated ? "smooth" : "instant"
        await evaluateScript("window.scrollBy({ left: \(offsetX), behavior: '\(behavior)' });")

        if options.animated {
            // Waits for the scroll animation to finish.
            await withCheckedContinuation { continuation in
                let request = ScrollAnimationRequest(continuation)
                pendingScrollAnimation?.resume()
                pendingScrollAnimation = request

                // Safety net in case `scrollDidEnd` never fires. The identity
                // check on `request` ensures a stale timeout from a previous
                // request does not resume a newer one.
                Task { @MainActor in
                    try? await Task.sleep(seconds: 0.8)
                    scrollDidEnd(for: request)
                }
            }
        }

        return true
    }

    private struct PendingLocation {
        var location: PageLocation
        var animated: Bool
    }

    /// Location to scroll to in the resource once the page is loaded.
    private var pendingLocation: PendingLocation = .init(location: .start, animated: false)

    override func go(to location: PageLocation, animated: Bool) async {
        guard isSpreadLoaded else {
            // Delays moving to the location until the document is loaded.
            pendingLocation = PendingLocation(location: location, animated: animated)

            await waitGoToCompletion()
            return
        }

        switch location {
        case let .locator(locator):
            await go(to: locator, animated: animated)
        case .start:
            await scroll(toProgression: 0, animated: animated)
        case .end:
            await scroll(toProgression: 1, animated: animated)
        }

        didCompleteGoTo()
    }

    private func waitGoToCompletion() async {
        await withCheckedContinuation { continuation in
            goToContinuations.append(continuation)
        }
    }

    private func didCompleteGoTo() {
        for cont in goToContinuations {
            cont.resume()
        }
        goToContinuations.removeAll()
    }

    private var goToContinuations: [CheckedContinuation<Void, Never>] = []

    private var pendingScrollAnimation: ScrollAnimationRequest?

    /// Represents an in-flight animated page turn, waiting for the scroll
    /// animation to settle before completing.
    private class ScrollAnimationRequest {
        private var continuation: CheckedContinuation<Void, Never>?

        init(_ continuation: CheckedContinuation<Void, Never>) {
            self.continuation = continuation
        }

        /// Resumes the continuation. Safe to call multiple times; only the
        /// first call has any effect.
        func resume() {
            continuation?.resume()
            continuation = nil
        }
    }

    private func scrollDidEnd(for request: ScrollAnimationRequest? = nil) {
        guard request == nil || pendingScrollAnimation === request else {
            return
        }
        pendingScrollAnimation?.resume()
        pendingScrollAnimation = nil
    }

    @discardableResult
    private func go(to locator: Locator, animated: Bool) async -> Bool {
        if !["", "#"].contains(locator.href.string) {
            guard
                let index = viewModel.readingOrder.firstIndexWithHREF(locator.href),
                spread.contains(index: index)
            else {
                log(.warning, "The locator's href is not in the spread")
                return false
            }
        }

        if locator.text.highlight != nil {
            return await scroll(toLocator: locator, animated: animated)
            // TODO: find the first fragment matching a tag ID (need a regex)
        } else if let id = locator.locations.fragments.first, !id.isEmpty {
            return await scroll(toTagID: id, animated: animated)
        } else {
            let progression = locator.locations.progression ?? 0
            return await scroll(toProgression: progression, animated: animated)
        }
    }

    /// Scrolls at given progression (from 0.0 to 1.0)
    @discardableResult
    private func scroll(toProgression progression: Double, animated: Bool) async -> Bool {
        guard progression >= 0, progression <= 1 else {
            log(.warning, "Scrolling to invalid progression \(progression)")
            return false
        }

        // Note: The JS layer does not take into account the scroll view's content inset. So it can't be used to reliably scroll to the top or the bottom of the page in scroll mode.
        if viewModel.scroll, !viewModel.verticalText, [0, 1].contains(progression) {
            var contentOffset = scrollView.contentOffset
            contentOffset.y = (progression == 0)
                ? -scrollView.contentInset.top
                : (scrollView.contentSize.height - scrollView.bounds.height + scrollView.contentInset.bottom)
            scrollView.contentOffset = contentOffset
            return true
        } else {
            let dir = viewModel.readingProgression.rawValue
            await evaluateScript("readium.scrollToPosition(\'\(progression)\', \'\(dir)\', \(animated))")
            return true
        }
    }

    /// Scrolls at the tag with ID `tagID`.
    @discardableResult
    private func scroll(toTagID tagID: String, animated: Bool) async -> Bool {
        let result = await evaluateScript("readium.scrollToId(\'\(tagID)\', \(animated));")
        switch result {
        case let .success(value):
            return (value as? Bool) ?? false
        case let .failure(error):
            log(.error, error)
            return false
        }
    }

    /// Scrolls at the snippet matching the given text context.
    @discardableResult
    private func scroll(toLocator locator: Locator, animated: Bool) async -> Bool {
        guard let json = try? locator.jsonString() else {
            return false
        }
        let result = await evaluateScript("readium.scrollToLocator(\(json), \(animated));")
        switch result {
        case let .success(value):
            return (value as? Bool) ?? false
        case let .failure(error):
            log(.error, error)
            return false
        }
    }

    // MARK: - Progression

    /// Current progression range in the page.
    private var progression: ClosedRange<Double>?
    /// To check if a progression change was cancelled or not.
    private var previousProgression: ClosedRange<Double>?

    /// Called by the javascript code to notify that scrolling ended.
    private func progressionDidChange(_ body: Any) {
        guard
            isSpreadLoaded,
            let body = body as? [String: Any],
            var firstProgression = body["first"] as? Double,
            var lastProgression = body["last"] as? Double
        else {
            return
        }
        precondition(firstProgression <= lastProgression)
        firstProgression = min(max(firstProgression, 0.0), 1.0)
        lastProgression = min(max(lastProgression, 0.0), 1.0)

        if previousProgression == nil {
            previousProgression = progression
        }
        progression = firstProgression ... lastProgression

        setNeedsNotifyPagesDidChange()
    }

    private func setNeedsNotifyPagesDidChange() {
        // Makes sure we always receive the "ending scroll" event.
        // ie. https://stackoverflow.com/a/1857162/1474476
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(notifyPagesDidChange), object: nil)
        perform(#selector(notifyPagesDidChange), with: nil, afterDelay: 0.3)
    }

    @objc private func notifyPagesDidChange() {
        guard previousProgression != progression else {
            return
        }
        previousProgression = nil

        scrollDidEnd()
        delegate?.spreadViewPagesDidChange(self)
    }

    // MARK: - Scripts

    override func registerJSMessages() {
        super.registerJSMessages()
        registerJSMessage(named: "progressionChanged") { [weak self] in self?.progressionDidChange($0) }
    }

    // MARK: - WKNavigationDelegate

    override func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        super.webView(webView, didFinish: navigation)

        // Fixes https://github.com/readium/r2-navigator-swift/issues/141 by disabling the native
        // double-tap gesture.
        // It's an acceptable fix because reflowable resources are not supposed to handle double-tap
        // since there's no zooming capabilities. This doesn't prevent JavaScript to handle
        // double-tap manually.
        webView.removeDoubleTapGestureRecognizer()
    }

    // MARK: - UIScrollViewDelegate

    override func scrollViewDidScroll(_ scrollView: UIScrollView) {
        super.scrollViewDidScroll(scrollView)
        setNeedsNotifyPagesDidChange()
    }
}

private extension PageLocation {
    /// Whether this location is past the start of its resource, so moving to it must leave the
    /// page off the start. Only a locator with a progression above 0 says so for sure.
    var isPastResourceStart: Bool {
        guard case let .locator(locator) = self else { return false }
        return (locator.locations.progression ?? 0) > 0
    }
}
