import UIKit
import WebKit

extension BrowserController {
    func currentChromeState() -> ChromeLayoutState {
        ChromeLayoutState(
            pageCanCollapse: !startVisible && chrome.banner.isHidden,
            editingAddress: editingAddress,
            keyboardVisible: keyboardVisible,
            compact: chromeScroll.collapsed, finding: findNavigatorVisible)
    }

    func setupChromeObservers() {
        let nc = NotificationCenter.default
        nc.addObserver(
            self, selector: #selector(handleKeyboardWillChange(_:)),
            name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        nc.addObserver(
            self, selector: #selector(handleKeyboardWillHide(_:)),
            name: UIResponder.keyboardWillHideNotification, object: nil)
    }

    func observeActivePage(_ page: WKWebView) {
        page.addGestureRecognizer(pagePan)
        page.scrollView.delegate = self
        pageColorObservation = page.observe(\.underPageBackgroundColor, options: [.initial, .new]) { [weak self] page, _ in
            guard let self, page === self.webView else { return }
            self.updatePageCanvas()
        }
    }

    func stopObservingPage() {
        cancelPageDialog()
        webView?.findInteraction?.dismissFindNavigator()
        finishPageFind()
        webView?.scrollView.delegate = nil
        pageColorObservation = nil
        pagePan.view?.removeGestureRecognizer(pagePan)
        chromeScroll.endPan()
    }

    func makePagePan() -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePagePan(_:)))
        pan.maximumNumberOfTouches = 1
        pan.cancelsTouchesInView = false
        pan.delaysTouchesBegan = false
        pan.delaysTouchesEnded = false
        pan.delegate = self
        return pan
    }

    private func documentOffset(_ page: WKWebView) -> CGFloat {
        let scroll = page.scrollView
        var inset = scroll.adjustedContentInset
        if #available(iOS 26.0, *) {
            inset.bottom = max(inset.bottom, page.obscuredContentInsets.bottom)
        }
        let minY = -inset.top
        let maxY = max(minY, scroll.contentSize.height - scroll.bounds.height + inset.bottom)
        return min(max(scroll.contentOffset.y, minY), maxY)
    }

    @objc private func handlePagePan(_ pan: UIPanGestureRecognizer) {
        guard let page = webView, pan.view === page, currentChromeState().canCollapse else {
            chromeScroll.endPan()
            return
        }
        switch pan.state {
        case .began, .changed, .ended:
            let offset = documentOffset(page)
            if pan.state == .began {
                pagePanStartedAt = Date().timeIntervalSince1970
                chromeScroll.beginPan(documentOffset: offset)
            }
            if chromeScroll.updateFinger(translationY: pan.translation(in: view).y, documentOffset: offset) {
                syncChromeLayout(animated: true)
            }
            if pan.state == .ended {
                chromeScroll.endPan()
                requestStatusBarContrast()
            }
        case .cancelled, .failed:
            chromeScroll.endPan()
        default:
            break
        }
    }

    func observeNestedScroll(travel: CGFloat, touchStartedAt: TimeInterval, in page: WKWebView) {
        guard page === webView, currentChromeState().canCollapse,
            abs(pagePanStartedAt - touchStartedAt) < 1,
            chromeScroll.updateNested(travel: travel, documentOffset: documentOffset(page))
        else { return }
        syncChromeLayout(animated: true)
    }

    func findOnPage() {
        guard let page = webView, let find = page.findInteraction, !startVisible else { return }
        find.presentFindNavigator(showingReplace: false)
        findNavigatorVisible = true
        chromeScroll.endPan()
        syncChromeLayout(animated: false)
        view.layoutIfNeeded()
        updatePageViewport()
        findVisibilityTimer?.invalidate()
        // The built-in interaction has a read-only delegate. Observe its state
        // only while its navigator owns the bottom of this page.
        findVisibilityTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self, weak page] timer in
            MainActor.assumeIsolated {
                guard let self else {
                    timer.invalidate()
                    return
                }
                if page !== self.webView || page?.findInteraction?.isFindNavigatorVisible != true {
                    self.finishPageFind()
                }
            }
        }
    }

    private func finishPageFind() {
        findVisibilityTimer?.invalidate()
        findVisibilityTimer = nil
        guard findNavigatorVisible else { return }
        findNavigatorVisible = false
        syncChromeLayout(animated: false)
        view.layoutIfNeeded()
        updatePageViewport()
    }

    @objc func expandChrome() {
        resetChrome(animated: true)
    }

    @objc func hideChrome() {
        guard currentChromeState().canCollapse else { return }
        chromeScroll.reset(collapsed: true)
        syncChromeLayout(animated: true)
    }

    @objc func handleDockSwipe(_ gesture: UISwipeGestureRecognizer) {
        let mode = currentChromeState().mode
        if gesture.direction == .down && mode == .expanded {
            hideChrome()
        } else if gesture.direction == .up && mode == .compact {
            expandChrome()
        }
    }

    func resetChrome(animated: Bool) {
        chromeScroll.reset()
        syncChromeLayout(animated: animated)
    }

    func syncChromeLayout(animated: Bool) {
        let state = currentChromeState()
        if animated { view.layoutIfNeeded() }
        chrome.apply(mode: state.mode)
        chrome.isHidden = state.hidesChrome
        let boundary: NSLayoutConstraint
        if state.coveredByKeyboard {
            boundary = contentAtKeyboard
        } else if state.finding {
            boundary = contentAtScreenEdge
        } else {
            boundary = contentAtRest
        }
        if !boundary.isActive {
            NSLayoutConstraint.deactivate([contentAtRest, contentAtKeyboard, contentAtScreenEdge])
            boundary.isActive = true
        }
        let position: NSLayoutConstraint
        switch state.mode {
        case .expanded: position = chromeAtRest
        case .compact: position = chromeAtCompact
        case .editingAddress: position = chromeAtKeyboard
        }
        if !position.isActive {
            NSLayoutConstraint.deactivate([chromeAtRest, chromeAtCompact, chromeAtKeyboard])
            position.isActive = true
        }

        if animated && !UIAccessibility.isReduceMotionEnabled {
            UIView.animate(
                withDuration: 0.23, delay: 0, options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction]
            ) {
                self.view.layoutIfNeeded()
            }
        }
    }

    /// The page paints under the dock. Its measured resting boundary reserves
    /// space for fixed web controls when the dock is visible.
    func updatePageViewport() {
        guard #available(iOS 26.0, *), let w = webView, view.bounds.height > 0 else { return }
        let safe = view.safeAreaInsets
        if !editingAddress && !keyboardVisible && !findNavigatorVisible {
            restingDockInset = max(safe.bottom, view.bounds.maxY - chrome.frame.minY)
        }
        let bottom = currentChromeState().hidesChrome ? 0 : min(max(restingDockInset, safe.bottom), w.bounds.height)
        let insets = UIEdgeInsets(top: 0, left: 0, bottom: bottom, right: 0)
        if w.obscuredContentInsets != insets { w.obscuredContentInsets = insets }
    }

    func updatePageCanvas() {
        let color = startVisible ? nil : webView?.underPageBackgroundColor
        view.backgroundColor = color ?? .systemBackground
        applyStatusBarColor(color)
        requestStatusBarContrast()
    }

    /// Extend the site's visible top color through the system status area, even
    /// when the fixed header has a different color from the document background.
    func requestStatusBarContrast() {
        guard !statusSamplePending, !startVisible,
            !keyboardVisible, !editingAddress, view.safeAreaInsets.top > 0
        else { return }
        statusSamplePending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self else { return }
            guard let w = self.webView, !self.startVisible, !self.keyboardVisible, !self.editingAddress,
                self.view.window != nil, w.bounds.width > 0,
                !w.scrollView.isDragging, !w.scrollView.isDecelerating
            else {
                self.statusSamplePending = false
                return
            }
            let url = w.url
            let configuration = WKSnapshotConfiguration()
            configuration.rect = CGRect(x: 0, y: 0, width: w.bounds.width, height: 12)
            configuration.snapshotWidth = 48
            configuration.afterScreenUpdates = false
            w.takeSnapshot(with: configuration) { [weak self, weak w] image, _ in
                guard let self else { return }
                self.statusSamplePending = false
                guard let w, w === self.webView, w.url == url, !self.startVisible,
                    !self.keyboardVisible, !self.editingAddress
                else {
                    self.requestStatusBarContrast()
                    return
                }
                let edge = image?.cgImage.flatMap { self.averageColor(of: $0) }
                self.applyStatusBarColor(edge ?? w.themeColor ?? w.underPageBackgroundColor)
            }
        }
    }

    private func averageColor(of image: CGImage) -> UIColor? {
        var pixel = [UInt8](repeating: 0, count: 4)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        return pixel.withUnsafeMutableBytes { data in
            guard let context = CGContext(
                data: data.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return nil }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            guard data[3] == 255 else { return nil }
            return UIColor(red: CGFloat(data[0]) / 255, green: CGFloat(data[1]) / 255, blue: CGFloat(data[2]) / 255, alpha: 1)
        }
    }

    private func applyStatusBarColor(_ color: UIColor?) {
        statusArea.backgroundColor = color ?? .systemBackground
        var style: UIStatusBarStyle = .default
        if let color = color?.resolvedColor(with: traitCollection) {
            var red: CGFloat = 0
            var green: CGFloat = 0
            var blue: CGFloat = 0
            if color.getRed(&red, green: &green, blue: &blue, alpha: nil) {
                func linear(_ c: CGFloat) -> CGFloat {
                    c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
                }
                let luminance = 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
                let whiteContrast = 1.05 / (luminance + 0.05)
                style = whiteContrast >= 4.5 ? .lightContent : .darkContent
            }
        }
        if style != pageStatusBarStyle {
            pageStatusBarStyle = style
            setNeedsStatusBarAppearanceUpdate()
        }
    }

    func updateChromeMetadata() {
        let hostText = shownAddress(webView?.url) ?? L("address.placeholder")
        chrome.setPage(hostText, symbol: currentStatusSymbol, color: currentStatusColor)
        chrome.setProfile(ProfileStore.shared.active)
    }

    @objc private func handleKeyboardWillChange(_ note: Notification) {
        guard let window = view.window,
            (note.object as? UIScreen).map({ $0 === window.screen }) ?? true,
            let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
        else { return }
        let local = view.convert(frame, from: window.screen.coordinateSpace)
        let overlap = view.bounds.intersection(local)
        let visible = !overlap.isNull && overlap.maxY >= view.bounds.maxY - 1
            && overlap.height > view.safeAreaInsets.bottom
        setKeyboardVisible(visible)
    }

    @objc private func handleKeyboardWillHide(_ note: Notification) {
        setKeyboardVisible(false)
    }

    private func setKeyboardVisible(_ visible: Bool) {
        guard keyboardVisible != visible else { return }
        keyboardVisible = visible
        chromeScroll.endPan()
        syncChromeLayout(animated: false)
        view.layoutIfNeeded()
        updatePageViewport()
        if !visible { requestStatusBarContrast() }
    }
}

extension BrowserController: UIGestureRecognizerDelegate {
    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === pagePan else { return true }
        let velocity = pagePan.velocity(in: view)
        return currentChromeState().canCollapse && abs(velocity.y) > abs(velocity.x)
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        // WebKit keeps its own scroll, selection, and navigation recognizers.
        gestureRecognizer === pagePan
    }
}

extension BrowserController: UIScrollViewDelegate {
    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard let page = webView, scrollView === page.scrollView else { return }
        if currentChromeState().canCollapse, chromeScroll.update(documentOffset: documentOffset(page)) {
            syncChromeLayout(animated: true)
        }
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if scrollView === webView?.scrollView && !decelerate { requestStatusBarContrast() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        if scrollView === webView?.scrollView { requestStatusBarContrast() }
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        if scrollView === webView?.scrollView { requestStatusBarContrast() }
    }

    func scrollViewDidScrollToTop(_ scrollView: UIScrollView) {
        guard scrollView === webView?.scrollView else { return }
        if currentChromeState().canCollapse && chromeScroll.collapsed { expandChrome() }
        requestStatusBarContrast()
    }
}
