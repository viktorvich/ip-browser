import XCTest

@testable import IPBrowser

final class ChromeScrollTests: XCTestCase {
    func testFingerTravelNeedsContentMovementInTheSameDirection() {
        var scroll = ChromeScroll()
        scroll.beginPan(documentOffset: 0)
        XCTAssertFalse(scroll.updateFinger(translationY: 80, documentOffset: 0))
        XCTAssertFalse(scroll.updateFinger(translationY: -80, documentOffset: 0))
        XCTAssertFalse(scroll.updateNested(travel: -30, documentOffset: 0))
        XCTAssertFalse(scroll.update(documentOffset: 7))
        XCTAssertTrue(scroll.update(documentOffset: 8))
        XCTAssertTrue(scroll.collapsed)
    }

    func testDocumentOnlyCompactsWhenReadingDown() {
        var scroll = ChromeScroll()
        scroll.beginPan(documentOffset: 90)
        XCTAssertFalse(scroll.updateFinger(translationY: 36, documentOffset: 45))
        XCTAssertFalse(scroll.collapsed)
        scroll.beginPan(documentOffset: 45)
        XCTAssertTrue(scroll.updateFinger(translationY: -52, documentOffset: 96))
        XCTAssertTrue(scroll.collapsed)
        XCTAssertFalse(scroll.updateFinger(translationY: 80, documentOffset: 20))
        scroll.beginPan(documentOffset: 96)
        XCTAssertTrue(scroll.updateFinger(translationY: 42, documentOffset: 50))
        XCTAssertFalse(scroll.collapsed)
    }

    func testNestedScrollCanStartAtEitherEnd() {
        for direction: CGFloat in [-1, 1] {
            var scroll = ChromeScroll()
            scroll.beginPan(documentOffset: 0)
            XCTAssertFalse(scroll.updateFinger(translationY: -40 * direction, documentOffset: 0))
            XCTAssertTrue(scroll.updateNested(travel: 16 * direction, documentOffset: 0))
            XCTAssertTrue(scroll.collapsed)
            scroll.beginPan(documentOffset: 0)
            XCTAssertFalse(scroll.updateNested(travel: -16 * direction, documentOffset: 0))
            XCTAssertTrue(scroll.updateFinger(translationY: 25 * direction, documentOffset: 0))
            XCTAssertFalse(scroll.collapsed)
        }
    }

    func testDocumentKeepsItsReadingDirectionAfterANestedGesture() {
        var scroll = ChromeScroll()
        scroll.beginPan(documentOffset: 0)
        XCTAssertFalse(scroll.updateFinger(translationY: 46, documentOffset: 0))
        XCTAssertTrue(scroll.updateNested(travel: -35, documentOffset: 0))
        scroll.beginPan(documentOffset: 0)
        XCTAssertFalse(scroll.updateFinger(translationY: -56, documentOffset: 41))
        scroll.beginPan(documentOffset: 41)
        XCTAssertTrue(scroll.updateFinger(translationY: 30, documentOffset: 12))
        XCTAssertFalse(scroll.collapsed)
    }

    func testManualCollapseStaysCompactWhileReadingDownAndRevealsOnReverse() {
        var scroll = ChromeScroll()
        scroll.reset(collapsed: true)
        scroll.beginPan(documentOffset: 110)
        XCTAssertFalse(scroll.updateFinger(translationY: -40, documentOffset: 160))
        XCTAssertTrue(scroll.collapsed)
        scroll.beginPan(documentOffset: 160)
        XCTAssertTrue(scroll.updateFinger(translationY: 29, documentOffset: 130))
        XCTAssertFalse(scroll.collapsed)
    }

    func testInterruptedPanIgnoresLaterScroll() {
        var scroll = ChromeScroll()
        scroll.beginPan(documentOffset: 0)
        XCTAssertFalse(scroll.updateFinger(translationY: -60, documentOffset: 0))
        scroll.endPan()
        XCTAssertFalse(scroll.update(documentOffset: 60))
        XCTAssertFalse(scroll.updateNested(travel: 60, documentOffset: 0))
    }

    func testWebKeyboardCoversTheDockAndPreservesItsMode() {
        var state = ChromeLayoutState(
            pageCanCollapse: true, editingAddress: false, keyboardVisible: false, compact: true)
        XCTAssertEqual(state.mode, .compact)
        XCTAssertTrue(state.canCollapse)

        state.keyboardVisible = true
        XCTAssertEqual(state.mode, .compact)
        XCTAssertTrue(state.coveredByKeyboard)
        XCTAssertFalse(state.canCollapse)

        state.keyboardVisible = false
        XCTAssertEqual(state.mode, .compact)
        XCTAssertFalse(state.coveredByKeyboard)
        XCTAssertTrue(state.canCollapse)
    }

    func testStartPageAndAddressEditingKeepControlsAvailable() {
        var state = ChromeLayoutState(
            pageCanCollapse: false, editingAddress: false, keyboardVisible: false, compact: true)
        XCTAssertEqual(state.mode, .expanded)
        XCTAssertFalse(state.canCollapse)

        state.pageCanCollapse = true
        state.editingAddress = true
        state.keyboardVisible = true
        XCTAssertEqual(state.mode, .editingAddress)
        XCTAssertFalse(state.coveredByKeyboard)
        XCTAssertFalse(state.canCollapse)
    }
}
