import XCTest

@MainActor
final class NavigationTests: XCTestCase {
    private func launch(_ extra: [String] = []) throws -> XCUIApplication {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone)
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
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
        app.buttons["account.player"].tapWhenReady()
        let autoHideSwitch = app.switches["player.lyricsAutoHide.enabled"].firstMatch
        autoHideSwitch.assertReady()
        let autoHideSlider = app.sliders["player.lyricsAutoHide.duration"].firstMatch
        autoHideSlider.assertReady()
        let toggleTarget = autoHideSwitch.switches.firstMatch.exists ? autoHideSwitch.switches.firstMatch : autoHideSwitch
        toggleTarget.tap()
        XCTAssertTrue(autoHideSlider.waitForNonExistence(timeout: 5))
        toggleTarget.tap()
        autoHideSlider.assertReady()
        app.buttons["playback.autoplayMode"].tapWhenReady()
        app.buttons["私人漫游"].assertReady()
        app.buttons["心动模式"].assertReady()
        app.navigationBars["推荐方式"].buttons["BackButton"].tapWhenReady()
        app.navigationBars["播放器"].buttons["BackButton"].tapWhenReady()
        app.buttons["account.quality"].tapWhenReady()
        app.buttons["quality.wifi"].assertReady()
        app.navigationBars["音频质量"].buttons["BackButton"].tapWhenReady()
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
        for attempt in 0..<2 {
            mini.tapWhenReady()
            if attempt == 0 {
                let queue = app.buttons["继续播放"].firstMatch
                queue.assertReady()
                let originalFrame = queue.frame
                queue.tapWhenReady()
                XCTAssertTrue(queue.wait(for: \.isSelected, toEqual: true, timeout: 5))
                let empty = app.staticTexts["后面没有要播放的曲目了"].firstMatch
                XCTAssertTrue(empty.waitForExistence(timeout: 8))
                XCTAssertTrue(queue.wait(for: \.frame, toEqual: originalFrame, timeout: 5))
                queue.tapWhenReady()
                XCTAssertTrue(queue.wait(for: \.isSelected, toEqual: false, timeout: 5))
                XCTAssertTrue(queue.wait(for: \.frame, toEqual: originalFrame, timeout: 5))
            }
            app.buttons["player.dismiss"].tapWhenReady()
            mini.assertReady()
        }
        playPause.tapWhenReady()
        XCTAssertTrue(playPause.wait(for: \.label, toEqual: "播放", timeout: 5))
        app.navigationBars["歌曲"].buttons["BackButton"].tapWhenReady()
        app.buttons["歌曲"].assertReady()
    }

    func testLandscapeQueueAlignmentAndReturn() throws {
        let app = try launch(["-uiTestLocalPlayback"])
        app.tabBars.buttons["资料库"].tapWhenReady()
        app.buttons["歌曲"].tapWhenReady()
        app.buttons["library.track.PlaybackProbe.wav"].tapWhenReady()
        let mini = app.buttons.matching(NSPredicate(format: "label ENDSWITH %@", "迷你播放器")).firstMatch
        mini.tapWhenReady()
        app.buttons["player.dismiss"].assertReady()
        let device = XCUIDevice.shared
        defer { device.orientation = .portrait }
        device.orientation = .landscapeLeft
        let queue = app.buttons["继续播放"].firstMatch
        queue.assertReady()
        XCTAssertGreaterThan(app.frame.width, app.frame.height)
        let entry = queue.frame
        queue.tapWhenReady()
        let mix = app.buttons["AutoMix 智能衔接"].firstMatch
        mix.assertReady()
        let right = mix.frame
        let modes = app.buttons.matching(NSPredicate(format: "identifier IN %@ OR label == %@",
            ["shuffle", "repeat", "repeat.1", "infinity"], "AutoMix 智能衔接"))
            .allElementsBoundByIndex.map(\.frame)
            .filter { abs($0.midY - right.midY) < 1 }.sorted { $0.minX < $1.minX }
        XCTAssertEqual(modes.count, 4)
        for (left, next) in zip(modes, modes.dropFirst()) {
            XCTAssertEqual(left.width, next.width, accuracy: 0.5)
            XCTAssertEqual(next.minX - left.maxX, 13, accuracy: 0.5)
        }
        XCTAssertEqual(right.maxX, entry.maxX, accuracy: 0.5)
        XCTAssertEqual(queue.frame, entry)
        queue.tapWhenReady()
        XCTAssertTrue(queue.wait(for: \.isSelected, toEqual: false, timeout: 5))
        device.orientation = .portrait
        app.buttons["player.dismiss"].tapWhenReady()
        mini.assertReady()
    }

    private func attachScreenshot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testLyricsSingAlongTogglesAdjustsAndPersists() throws {
        let app = try launch(["-uiTestLocalPlayback", "-uiTestSingAlong"])
        app.tabBars.buttons["资料库"].tapWhenReady()
        app.buttons["歌曲"].tapWhenReady()
        app.buttons["library.track.PlaybackProbe.wav"].tapWhenReady()
        let mini = app.buttons.matching(NSPredicate(format: "label ENDSWITH %@", "迷你播放器")).firstMatch
        mini.tapWhenReady()
        app.buttons["player.dismiss"].assertReady()
        let playPause = app.buttons.matching(NSPredicate(format: "label IN %@ AND identifier != %@", ["暂停", "播放"], "mini.playPause")).firstMatch
        playPause.tapWhenReady()
        XCTAssertTrue(playPause.wait(for: \.label, toEqual: "播放", timeout: 5))

        let lyrics = app.buttons["歌词"].firstMatch
        lyrics.tapWhenReady()
        XCTAssertTrue(lyrics.wait(for: \.isSelected, toEqual: true, timeout: 5))
        let sing = app.descendants(matching: .any)["player.lyrics.singAlong"]
        let badge = app.descendants(matching: .any)["player.singAlongBadge"]
        let quality = app.descendants(matching: .any)["player.audioQuality"]
        sing.assertReady()
        XCTAssertTrue(sing.waitForValue("关"))
        XCTAssertFalse(badge.exists)
        let offFrame = sing.frame

        sing.tapWhenReady()
        XCTAssertTrue(sing.waitForValue("人声 40%"))
        XCTAssertTrue(badge.waitForExistence(timeout: 5))
        XCTAssertFalse(quality.exists)
        XCTAssertTrue(sing.waitForFrame { abs($0.height - offFrame.height * 2) < 2 && abs($0.maxY - offFrame.maxY) < 2 })
        attachScreenshot(app, "sing-on")

        let center = sing.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        center.press(forDuration: 0.6, thenDragTo: center.withOffset(CGVector(dx: 0, dy: -60)), withVelocity: .slow, thenHoldForDuration: 1.2)
        let raised = Int(String(describing: sing.value ?? "").filter(\.isNumber)) ?? 0
        XCTAssertGreaterThan(raised, 55)
        XCTAssertTrue(sing.waitForFrame { abs($0.height - offFrame.height * 2) < 2 })
        attachScreenshot(app, "sing-raised")

        lyrics.tapWhenReady()
        XCTAssertTrue(lyrics.wait(for: \.isSelected, toEqual: false, timeout: 5))
        XCTAssertTrue(sing.wait(for: \.isHittable, toEqual: false, timeout: 5))
        XCTAssertTrue(badge.waitForExistence(timeout: 5))
        lyrics.tapWhenReady()
        XCTAssertTrue(lyrics.wait(for: \.isSelected, toEqual: true, timeout: 5))
        sing.assertReady()
        XCTAssertTrue(sing.waitForValue("人声 \(raised)%"))

        sing.tapWhenReady()
        XCTAssertTrue(sing.waitForValue("关"))
        XCTAssertTrue(badge.waitForNonExistence(timeout: 5))
        XCTAssertTrue(quality.waitForExistence(timeout: 5))
        XCTAssertTrue(sing.waitForFrame { abs($0.height - offFrame.height) < 2 && abs($0.maxY - offFrame.maxY) < 2 })
        app.buttons["player.dismiss"].tapWhenReady()
        mini.assertReady()
    }

    func testLyricsSingAlongHiddenForRegularLocalTrack() throws {
        let app = try launch(["-uiTestLocalPlayback"])
        app.tabBars.buttons["资料库"].tapWhenReady()
        app.buttons["歌曲"].tapWhenReady()
        app.buttons["library.track.PlaybackProbe.wav"].tapWhenReady()
        let mini = app.buttons.matching(NSPredicate(format: "label ENDSWITH %@", "迷你播放器")).firstMatch
        mini.tapWhenReady()
        app.buttons["player.dismiss"].assertReady()
        let playPause = app.buttons.matching(NSPredicate(format: "label IN %@ AND identifier != %@", ["暂停", "播放"], "mini.playPause")).firstMatch
        playPause.tapWhenReady()
        XCTAssertTrue(playPause.wait(for: \.label, toEqual: "播放", timeout: 5))

        let lyrics = app.buttons["歌词"].firstMatch
        lyrics.tapWhenReady()
        XCTAssertTrue(lyrics.wait(for: \.isSelected, toEqual: true, timeout: 5))
        let sing = app.descendants(matching: .any)["player.lyrics.singAlong"]
        XCTAssertFalse(sing.exists)
        app.buttons["player.dismiss"].tapWhenReady()
        mini.assertReady()
    }

    func testAutoMixLyricsAfterQueueReturn() throws {
        let app = try launch(["-uiTestLocalPlayback", "-uiTestAutoMix", "-playback.songTransitionEnabled", "YES",
                              "-playback.songTransitionStyle", "autoMix"])
        app.tabBars.buttons["资料库"].tapWhenReady()
        app.buttons["歌曲"].tapWhenReady()
        app.buttons["library.track.PlaybackProbe.wav"].tapWhenReady()
        app.buttons.matching(NSPredicate(format: "label ENDSWITH %@", "迷你播放器")).firstMatch.tapWhenReady()
        let queue = app.buttons["继续播放"].firstMatch
        queue.tapWhenReady()
        XCTAssertTrue(queue.wait(for: \.isSelected, toEqual: true, timeout: 5))
        XCTAssertTrue(app.buttons["AutoMix 智能衔接"].firstMatch.isSelected)
        XCTAssertTrue(app.staticTexts["QueueDestination"].firstMatch.waitForExistence(timeout: 5))

        // Issue #32. A title change can precede promotion. Wait past the six-second
        // overlap from 0:30 at 1.15x, while the original 60-second file would still be playing.
        let progress = app.otherElements["播放进度"].firstMatch
        let promoted = NSPredicate(format: "value MATCHES %@", "0:(3[7-9]|4[0-9])，共 1:30")
        XCTAssertEqual(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: promoted, object: progress)],
                                        timeout: 32), .completed)
        XCTAssertTrue(queue.isSelected)
        app.buttons["歌词"].firstMatch.tapWhenReady()

        // Read the highlighted row before pausing can resynchronize the lyric clock.
        // Bracket the accessibility query because playback continues between snapshots.
        func elapsedSeconds() throws -> Int {
            let value = try XCTUnwrap(progress.value as? String)
            XCTAssertTrue(value.hasPrefix("0:") && value.hasSuffix("1:30"), value)
            return try XCTUnwrap(Int(value.dropFirst(2).prefix(2)))
        }
        let highlighted = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Destination ' AND selected == YES")).firstMatch
        let before = try elapsedSeconds()
        let liveLine = try XCTUnwrap(Int(highlighted.label.dropFirst("Destination ".count)))
        let after = try elapsedSeconds()
        XCTAssertGreaterThanOrEqual(before, 37)
        XCTAssertLessThan(liveLine, after + 2) // Allow the lyric animation to lead by a fraction of a second.
        XCTAssertGreaterThan(liveLine + 4, before)

        // With playback paused, the highlight must match the exact four-second LRC interval.
        let playPause = app.buttons.matching(NSPredicate(format: "label IN %@ AND identifier != %@",
                                                         ["暂停", "播放"], "mini.playPause")).firstMatch
        XCTAssertTrue(playPause.wait(for: \.label, toEqual: "暂停", timeout: 5))
        playPause.tapWhenReady()
        XCTAssertTrue(playPause.wait(for: \.label, toEqual: "播放", timeout: 5))
        let seconds = try elapsedSeconds()
        XCTAssertGreaterThanOrEqual(seconds, after)
        let line = seconds - seconds % 4
        let current = app.buttons["Destination \(line)"].firstMatch
        XCTAssertTrue(current.wait(for: \.isSelected, toEqual: true, timeout: 5), "Paused at \(seconds)s")
        playPause.tapWhenReady()
        let next = app.buttons["Destination \(line + 4)"].firstMatch
        XCTAssertTrue(next.wait(for: \.isSelected, toEqual: true, timeout: 7))
        XCTAssertFalse(current.isSelected)
    }

    func testPhoneRotationPreservesLyricsAndQueueState() throws {
        let device = XCUIDevice.shared
        defer { device.orientation = .portrait }
        let app = try launch(["-uiTestLocalPlayback"])
        app.tabBars.buttons["资料库"].tapWhenReady()
        app.buttons["歌曲"].tapWhenReady()
        app.buttons["library.track.PlaybackProbe.wav"].tapWhenReady()
        let mini = app.buttons.matching(NSPredicate(format: "label ENDSWITH %@", "迷你播放器")).firstMatch
        mini.tapWhenReady()
        app.buttons["player.dismiss"].assertReady()

        let lyrics = app.buttons["歌词"].firstMatch
        let queue = app.buttons["继续播放"].firstMatch
        let playPause = app.buttons.matching(NSPredicate(format: "label IN %@ AND identifier != %@", ["暂停", "播放"], "mini.playPause")).firstMatch
        // Pause first so lyrics controls do not auto-hide while verifying rotation state.
        playPause.tapWhenReady()
        XCTAssertTrue(playPause.wait(for: \.label, toEqual: "播放", timeout: 5))

        lyrics.tapWhenReady()
        XCTAssertTrue(lyrics.wait(for: \.isSelected, toEqual: true, timeout: 5))
        XCTAssertTrue(playPause.wait(for: \.isHittable, toEqual: true, timeout: 5))

        device.orientation = .landscapeLeft
        XCTAssertGreaterThan(app.frame.width, app.frame.height)
        XCTAssertTrue(lyrics.wait(for: \.isSelected, toEqual: true, timeout: 5))
        XCTAssertTrue(playPause.wait(for: \.isHittable, toEqual: false, timeout: 5))

        device.orientation = .portrait
        XCTAssertGreaterThan(app.frame.height, app.frame.width)
        XCTAssertTrue(lyrics.wait(for: \.isSelected, toEqual: true, timeout: 5))
        XCTAssertTrue(playPause.wait(for: \.isHittable, toEqual: true, timeout: 5))

        queue.tapWhenReady()
        XCTAssertTrue(queue.wait(for: \.isSelected, toEqual: true, timeout: 5))
        device.orientation = .landscapeLeft
        XCTAssertGreaterThan(app.frame.width, app.frame.height)
        XCTAssertTrue(queue.wait(for: \.isSelected, toEqual: true, timeout: 5))
        XCTAssertTrue(playPause.wait(for: \.isHittable, toEqual: false, timeout: 5))

        device.orientation = .portrait
        XCTAssertGreaterThan(app.frame.height, app.frame.width)
        XCTAssertTrue(queue.wait(for: \.isSelected, toEqual: true, timeout: 5))
        XCTAssertTrue(playPause.wait(for: \.isHittable, toEqual: true, timeout: 5))

        // Return to artwork page and verify bidirectional rotation there too.
        queue.tapWhenReady()
        XCTAssertTrue(queue.wait(for: \.isSelected, toEqual: false, timeout: 5))
        device.orientation = .landscapeLeft
        XCTAssertGreaterThan(app.frame.width, app.frame.height)
        XCTAssertTrue(playPause.wait(for: \.isHittable, toEqual: true, timeout: 5))
        device.orientation = .portrait
        XCTAssertGreaterThan(app.frame.height, app.frame.width)
        XCTAssertTrue(playPause.wait(for: \.isHittable, toEqual: true, timeout: 5))

        app.buttons["player.dismiss"].tapWhenReady()
        mini.assertReady()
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
    private func launchForSidebar(_ app: XCUIApplication) {
        app.launch()
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 8))
        // iPadOS can restore a compact floating window without sidebar controls.
        if window.frame.width < 600 {
            window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.02)).doubleTap()
            XCTAssertTrue(window.waitForFrame { $0.width >= 600 })
        }
    }

    func testPlayerSurvivesBackground() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let original = device.orientation
        device.orientation = .landscapeLeft
        defer { device.orientation = original }
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN", "-uiTestLocalPlayback"]
        launchForSidebar(app)
        let songs = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "歌曲")).firstMatch
        if !songs.waitForExistence(timeout: 2) { app.buttons["ToggleSideBar"].tapWhenReady() }
        songs.tapWhenReady()
        app.buttons["library.track.PlaybackProbe.wav"].tapWhenReady()
        app.buttons["mini.queue"].tapWhenReady()
        let dismiss = app.buttons["player.dismiss"].firstMatch
        dismiss.assertReady()
        let empty = app.staticTexts["后面没有要播放的曲目了"].firstMatch
        XCTAssertTrue(empty.waitForExistence(timeout: 8))
        let frame = empty.frame
        device.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 5))
        app.activate()
        dismiss.assertReady()
        XCTAssertTrue(empty.waitForExistence(timeout: 5))
        XCTAssertEqual(empty.frame, frame)
        dismiss.tapWhenReady()
        app.buttons["mini.queue"].assertReady()
    }

    func testSidebarSettingsSurviveRotationAndReopen() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let original = device.orientation
        device.orientation = .landscapeLeft
        defer { device.orientation = original }
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        launchForSidebar(app)
        func openSidebarAccount() {
            let account = app.buttons["sidebar.account.open"]
            if !account.waitForExistence(timeout: 2) {
                app.buttons["ToggleSideBar"].tapWhenReady()
            }
            account.tapWhenReady()
        }

        openSidebarAccount()
        let playerSettings = app.buttons["account.player"]
        let quality = app.buttons["account.quality"]
        playerSettings.tapWhenReady()
        let autoHideSwitch = app.switches["player.lyricsAutoHide.enabled"].firstMatch
        autoHideSwitch.assertReady()
        let autoplay = app.buttons["playback.autoplayMode"]
        autoplay.assertReady()
        device.orientation = .portrait
        XCTAssertTrue(app.waitForFrame { $0.height > $0.width })
        autoplay.tapWhenReady()
        app.buttons["私人漫游"].assertReady()
        app.navigationBars["推荐方式"].buttons["BackButton"].tapWhenReady()
        app.navigationBars["播放器"].buttons["BackButton"].tapWhenReady()
        quality.tapWhenReady()
        app.buttons["quality.wifi"].assertReady()
        app.navigationBars["音频质量"].buttons["BackButton"].tapWhenReady()
        app.buttons["account.close"].tapWhenReady()
        XCTAssertTrue(playerSettings.waitForNonExistence(timeout: 5))
        device.orientation = .landscapeLeft
        XCTAssertTrue(app.waitForFrame { $0.width > $0.height })
        openSidebarAccount()
        playerSettings.assertReady()
        quality.assertReady()
        app.buttons["account.close"].tapWhenReady()
        XCTAssertTrue(playerSettings.waitForNonExistence(timeout: 5))
    }

    func testNewPlaylistFromSidebarAndToolbarAcceptsInput() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let original = device.orientation
        device.orientation = .landscapeLeft
        defer { device.orientation = original }
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        launchForSidebar(app)

        // Ensure sidebar is visible
        let account = app.buttons["sidebar.account.open"]
        if !account.waitForExistence(timeout: 3) {
            app.buttons["ToggleSideBar"].tapWhenReady()
        }

        // Open New Playlist from sidebar action
        let sidebarCreate = app.buttons["新建播放列表"].firstMatch
        let sidebarCell = app.cells.containing(NSPredicate(format: "label CONTAINS %@", "新建播放列表")).firstMatch
        if sidebarCell.waitForExistence(timeout: 3) && sidebarCell.isHittable {
            sidebarCell.tap()
        } else {
            sidebarCreate.tapWhenReady()
        }

        let titleField = app.textFields["播放列表标题"]
        titleField.assertReady()
        titleField.tap()
        titleField.typeText("测试歌单")
        XCTAssertTrue(titleField.waitForValue("测试歌单", timeout: 5), "TextField value was: \(String(describing: titleField.value))")

        let createButton = app.buttons["创建"]
        XCTAssertTrue(createButton.wait(for: \.isEnabled, toEqual: true, timeout: 5))
        app.buttons["取消"].tapWhenReady()
        if app.buttons["放弃更改"].waitForExistence(timeout: 3) {
            app.buttons["放弃更改"].tap()
        }
        XCTAssertTrue(titleField.waitForNonExistence(timeout: 5))

        // Verify Downloaded hub and Downloaded Songs empty state match Apple Music
        let downloadedSidebar = app.cells.containing(NSPredicate(format: "label CONTAINS %@", "已下载")).firstMatch
        if downloadedSidebar.waitForExistence(timeout: 3) && downloadedSidebar.isHittable {
            downloadedSidebar.tap()
        } else {
            app.buttons["已下载"].firstMatch.tapWhenReady()
        }
        let downloadedSongsCard = app.buttons["歌曲"].firstMatch
        downloadedSongsCard.tapWhenReady()
        XCTAssertTrue(app.staticTexts["下载音乐以供离线收听"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["已下载的音乐将在这里显示。"].exists)
        XCTAssertFalse(app.searchFields["搜索歌曲"].exists)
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

    func waitForValue(_ value: String, timeout: TimeInterval = 5) -> Bool {
        let predicate = NSPredicate(format: "value == %@", value)
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: self)], timeout: timeout) == .completed
    }

    func waitForFrame(timeout: TimeInterval = 5, _ matches: (CGRect) -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if matches(frame) { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        } while Date() < deadline
        return false
    }
}
