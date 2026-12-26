import XCTest

@MainActor
final class NavigationTests: XCTestCase {
    private func launch(_ extra: [String] = []) throws -> XCUIApplication {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone)
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = [
            "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
            "-appTabOrder.v1", "home,library", "-appTabHidden.v1", "favorites,playlists,albums,artists,songs,downloaded"
        ]
        app.launchArguments += extra
        app.launch()
        return app
    }

    func testLibraryOpensPlaybackSettingsAndAutoplayChoices() throws {
        let app = try launch()
        app.tabBars.buttons["资料库"].tapWhenReady()
        let account = app.buttons["account.open"].firstMatch
        account.tapWhenReady()
        app.buttons["account.quality"].tapWhenReady()
        app.buttons["playback.autoplayMode"].tapWhenReady()
        app.buttons["私人漫游"].assertReady()
        app.buttons["心动模式"].assertReady()
        app.navigationBars["推荐方式"].buttons["BackButton"].tapWhenReady()
        app.navigationBars["音质与音效"].buttons["BackButton"].tapWhenReady()
        app.buttons["account.close"].tapWhenReady()
        account.tapWhenReady()
        app.buttons["account.cache"].tapWhenReady()
        app.buttons["cache.limit"].tapWhenReady()
        app.navigationBars["缓存上限"].buttons["BackButton"].tapWhenReady()
        app.navigationBars["存储与缓存"].buttons["BackButton"].tapWhenReady()
        app.buttons["account.close"].tapWhenReady()
        account.assertReady()
    }

    func testLocalSongPlaysAndPlayerCanReopen() throws {
        let app = try launch(["-uiTestLocalPlayback"])
        app.tabBars.buttons["资料库"].tapWhenReady()
        app.buttons["歌曲"].tapWhenReady()
        app.buttons["library.track.PlaybackProbe.wav"].tapWhenReady()
        let playPause = app.buttons["mini.playPause"]
        XCTAssertTrue(playPause.wait(for: \.label, toEqual: "暂停", timeout: 10))
        let mini = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@ AND label ENDSWITH %@", "PlaybackProbe", "迷你播放器")).firstMatch
        for _ in 0..<2 {
            mini.tapWhenReady()
            app.buttons["player.dismiss"].tapWhenReady()
            mini.assertReady()
        }
        playPause.tapWhenReady()
        XCTAssertTrue(playPause.wait(for: \.label, toEqual: "播放", timeout: 5))
        app.navigationBars["歌曲"].buttons["BackButton"].tapWhenReady()
        app.buttons["歌曲"].assertReady()
    }

    func testSearchOpensAndReturnsToLibrary() throws {
        let app = try launch()
        let library = app.tabBars.buttons["资料库"]
        library.tapWhenReady()
        app.buttons["歌曲"].tapWhenReady()
        let back = app.navigationBars["歌曲"].buttons["BackButton"]
        back.assertReady()
        app.tabBars.buttons["搜索"].tapWhenReady()
        app.searchFields.firstMatch.assertReady()
        library.tapWhenReady()
        back.tapWhenReady()
        app.buttons["歌曲"].assertReady()
    }
}

@MainActor
final class IPadNavigationTests: XCTestCase {
    func testSidebarSettingsSurviveRotationAndReopen() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let original = device.orientation
        device.orientation = .landscapeLeft
        defer { device.orientation = original }
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        func openSidebarAccount() {
            let account = app.buttons["sidebar.account.open"]
            if !account.waitForExistence(timeout: 2) {
                app.buttons["ToggleSideBar"].tapWhenReady()
            }
            account.tapWhenReady()
        }

        openSidebarAccount()
        let quality = app.buttons["account.quality"]
        quality.tapWhenReady()
        let autoplay = app.buttons["playback.autoplayMode"]
        autoplay.assertReady()
        device.orientation = .portrait
        XCTAssertTrue(app.frame.height > app.frame.width)
        autoplay.tapWhenReady()
        app.buttons["私人漫游"].assertReady()
        app.navigationBars["推荐方式"].buttons["BackButton"].tapWhenReady()
        app.navigationBars["音质与音效"].buttons["BackButton"].tapWhenReady()
        app.buttons["account.close"].tapWhenReady()
        XCTAssertTrue(quality.waitForNonExistence(timeout: 5))
        device.orientation = .landscapeLeft
        XCTAssertTrue(app.frame.width > app.frame.height)
        openSidebarAccount()
        quality.assertReady()
        app.buttons["account.close"].tapWhenReady()
        XCTAssertTrue(quality.waitForNonExistence(timeout: 5))
    }
}

private extension XCUIElement {
    func assertReady(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(wait(for: \.isHittable, toEqual: true, timeout: 8), "\(self)", file: file, line: line)
    }

    func tapWhenReady(file: StaticString = #filePath, line: UInt = #line) {
        assertReady(file: file, line: line)
        tap()
    }
}
