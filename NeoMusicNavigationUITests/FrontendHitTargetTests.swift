import XCTest

final class FrontendHitTargetTests: XCTestCase {
    @MainActor func testLongBrowseHistoryFitsAndOpensNativeResultsWithoutKeyboard() {
        continueAfterFailure = false
        let app = XCUIApplication()
        let query = String(repeating: "适合在下雨的夜晚通勤时慢慢听的安静歌曲", count: 3)

        for size in ["UICTContentSizeCategoryL", "UICTContentSizeCategoryAccessibilityXXXL"] {
            app.launchArguments = ["-searchPreview", "-searchPreviewPage", "browse", "-searchPreviewHistory", query,
                                   "-UIPreferredContentSizeCategoryName", size]
            app.launch()
            let recent = app.buttons[query]
            XCTAssertTrue(recent.waitForExistence(timeout: 5))
            XCTAssertGreaterThanOrEqual(recent.frame.minX, app.frame.minX + 19)
            XCTAssertLessThanOrEqual(recent.frame.maxX, app.frame.maxX - 19)
            recent.tap()
            XCTAssertTrue(app.buttons["综合"].waitForExistence(timeout: 5))
            let close = app.buttons["关闭"].firstMatch
            XCTAssertTrue(close.waitForExistence(timeout: 5))
            XCTAssertEqual(app.searchFields.firstMatch.value as? String, query)
            XCTAssertFalse(app.keyboards.firstMatch.exists)
            close.tap()
            XCTAssertTrue(recent.waitForExistence(timeout: 5))
            app.terminate()
        }
    }

    @MainActor func testBrowseHistoryClearAcceptsAnOffsetTap() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-searchPreview", "-searchPreviewPage", "browse", "-searchPreviewHistory", "本地历史"]
        app.launch()
        let clear = app.buttons["清除最近搜索"]
        XCTAssertTrue(clear.waitForExistence(timeout: 5))
        clear.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.5)).tap()
        XCTAssertTrue(app.staticTexts["无最近搜索"].waitForExistence(timeout: 5))
    }

    @MainActor func testRecentSearchRemovalAcceptsTheMinimumTouchRegion() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-searchPreview", "-searchPreviewPage", "recent",
                               "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL"]
        for offset in [CGVector(dx: -13, dy: 0), CGVector(dx: 13, dy: 0),
                       CGVector(dx: 0, dy: -13), CGVector(dx: 0, dy: 13)] {
            app.launch()
            let field = app.searchFields.firstMatch
            XCTAssertTrue(field.waitForExistence(timeout: 5))
            field.tap()
            let remove = app.buttons["移除洛天依"]
            XCTAssertTrue(remove.waitForExistence(timeout: 5))
            remove.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).withOffset(offset).tap()
            XCTAssertTrue(remove.waitForNonExistence(timeout: 3))
            XCTAssertTrue(app.buttons["移除初音未来"].exists, "Removal must keep adjacent search history")
            XCTAssertFalse(app.buttons["综合"].exists, "The touch must remove history without submitting the row")
            app.terminate()
        }
    }
}
