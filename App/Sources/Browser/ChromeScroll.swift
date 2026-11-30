import CoreGraphics

/// Website editing suspends chrome interaction while WebKit handles its keyboard.
struct ChromeLayoutState {
    enum Mode: Equatable { case expanded, compact, editingAddress }

    var pageCanCollapse: Bool
    var editingAddress: Bool
    var keyboardVisible: Bool
    var compact: Bool
    var finding = false

    var coveredByKeyboard: Bool { keyboardVisible && !editingAddress }
    var hidesChrome: Bool { coveredByKeyboard || finding }
    var canCollapse: Bool { pageCanCollapse && !editingAddress && !keyboardVisible && !finding }

    var mode: Mode {
        if editingAddress { return .editingAddress }
        if pageCanCollapse && compact { return .compact }
        return .expanded
    }
}

/// Match a physical pan to content travel before moving the dock.
struct ChromeScroll {
    private struct Pan {
        let documentStart: CGFloat
        var fingerTravel: CGFloat = 0
        var nestedTravel: CGFloat = 0
    }

    private(set) var collapsed = false
    private var collapseDirection: CGFloat = 1
    private var pan: Pan?

    mutating func reset(collapsed: Bool = false) {
        self.collapsed = collapsed
        collapseDirection = 1
        endPan()
    }

    mutating func beginPan(documentOffset: CGFloat) {
        pan = Pan(documentStart: documentOffset)
    }

    mutating func endPan() {
        pan = nil
    }

    mutating func updateFinger(translationY: CGFloat, documentOffset: CGFloat) -> Bool {
        pan?.fingerTravel = -translationY
        return update(documentOffset: documentOffset)
    }

    mutating func updateNested(travel: CGFloat, documentOffset: CGFloat) -> Bool {
        pan?.nestedTravel = travel
        return update(documentOffset: documentOffset)
    }

    mutating func update(documentOffset: CGFloat) -> Bool {
        guard let pan, abs(pan.fingerTravel) >= (collapsed ? 18 : 30) else { return false }
        let direction: CGFloat = pan.fingerTravel > 0 ? 1 : -1
        let documentTravel = documentOffset - pan.documentStart
        let followsDocument = documentTravel * direction >= 8
        let followsNested = pan.nestedTravel * direction >= 8
        guard followsDocument || followsNested else { return false }

        if collapsed {
            let reveals = followsDocument ? direction < 0 : direction != collapseDirection
            guard reveals else { return false }
            reset()
        } else {
            // Reading down a document compacts the dock. A chat can start at either end.
            guard direction > 0 || !followsDocument else { return false }
            reset(collapsed: true)
            collapseDirection = direction
        }
        return true
    }
}
