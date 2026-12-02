import XCTest

final class PlayerInteractionTests: XCTestCase {
    @MainActor func testLandscapeLaunchKeepsQueueAndControlsUsableAfterRotation() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { app.terminate(); XCUIDevice.shared.orientation = .portrait }
        app.launchArguments = ["-frontendReviewPreview", "player-performance"]
        app.launch()
        let next = app.buttons["下一首"].firstMatch
        XCTAssertTrue(next.waitForExistence(timeout: 12))
        XCTAssertGreaterThan(app.frame.width, app.frame.height)
        next.tap()
        let title = app.staticTexts["2 · 沿着海岸"].firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        XCTAssertGreaterThan(title.frame.minX, app.frame.midX)
        XCTAssertLessThan(title.frame.maxY, next.frame.minY)
        let transportFrame = next.frame
        let cover = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        cover.name = "Landscape artwork"
        cover.lifetime = .keepAlways
        add(cover)

        let queue = app.buttons["继续播放"].firstMatch
        queue.tap()
        let queuedTrack = app.staticTexts["5 · 沿着海岸"].firstMatch
        XCTAssertTrue(queuedTrack.waitForExistence(timeout: 5))
        XCTAssertTrue(queuedTrack.isHittable)
        XCTAssertLessThan(queuedTrack.frame.maxX, title.frame.minX)
        XCTAssertEqual(next.frame.midY, transportFrame.midY, accuracy: 1)
        XCTAssertTrue(title.isHittable)
        let capture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        capture.name = "Landscape queue"
        capture.lifetime = .keepAlways
        add(capture)
        queuedTrack.tap()
        XCTAssertTrue(app.buttons["对3 · 晚风经过、NeoMusic 示例重新排序"].waitForNonExistence(timeout: 5))

        let lyrics = app.buttons["歌词"].firstMatch
        lyrics.tap()
        XCTAssertTrue(lyrics.isSelected)
        let hidden = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == false"), object: next)
        hidden.isInverted = true
        XCTAssertEqual(XCTWaiter.wait(for: [hidden], timeout: 5), .completed)
        XCTAssertEqual(next.frame.midY, transportFrame.midY, accuracy: 1)
        let lyricPage = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        lyricPage.name = "Landscape lyrics"
        lyricPage.lifetime = .keepAlways
        add(lyricPage)
        XCUIDevice.shared.orientation = .portrait
        XCTAssertLessThan(app.frame.width, app.frame.height)
        XCTAssertTrue(lyrics.isSelected)
        XCTAssertTrue(app.buttons["player.dismiss"].isHittable)
    }

    @MainActor func testQueueRowMarginsFollowRotation() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        defer { app.terminate(); XCUIDevice.shared.orientation = .portrait }
        app.launchArguments = ["-frontendReviewPreview", "player-performance"]
        let heading = app.staticTexts["继续播放"].firstMatch
        let lastMode = app.buttons["三秒交叉淡化"].firstMatch
        let firstTitle = app.staticTexts["2 · 沿着海岸"].firstMatch
        let firstHandle = app.buttons["对2 · 沿着海岸、NeoMusic 示例重新排序"].firstMatch

        func waitForQueueLayout() {
            var previous: CGRect?
            let stable = NSPredicate { _, _ in
                let bounds = heading.frame.union(lastMode.frame)
                defer { previous = bounds }
                return !bounds.isEmpty && bounds == previous
            }
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: stable, object: nil)],
                                          timeout: 6), .completed)
        }

        func freshInsets(in orientation: UIDeviceOrientation) -> (title: CGFloat, handle: CGFloat) {
            XCUIDevice.shared.orientation = orientation
            app.launch()
            let queue = app.buttons["继续播放"].firstMatch
            XCTAssertTrue(queue.waitForExistence(timeout: 12))
            queue.tap()
            waitForQueueLayout()
            XCTAssertTrue(firstTitle.isHittable && firstHandle.isHittable)
            return (firstTitle.frame.minX - heading.frame.minX, lastMode.frame.maxX - firstHandle.frame.maxX)
        }

        let portrait = freshInsets(in: .portrait)
        app.terminate()
        let landscape = freshInsets(in: .landscapeLeft)
        for orientation in [UIDeviceOrientation.portrait, .landscapeRight, .portrait] {
            XCUIDevice.shared.orientation = orientation
            waitForQueueLayout()
            let expected = orientation == .portrait ? portrait : landscape
            for (number, song) in [(2, "沿着海岸"), (3, "晚风经过"), (4, "窗边的光")] {
                let title = app.staticTexts["\(number) · \(song)"].firstMatch
                let handle = app.buttons["对\(number) · \(song)、NeoMusic 示例重新排序"].firstMatch
                XCTAssertTrue(title.isHittable && handle.isHittable)
                XCTAssertEqual(title.frame.minX - heading.frame.minX, expected.title, accuracy: 1)
                XCTAssertEqual(lastMode.frame.maxX - handle.frame.maxX, expected.handle, accuracy: 1)
            }
        }

        let capture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        capture.name = "Portrait queue after rotations"
        capture.lifetime = .keepAlways
        add(capture)

        let expectedTitleX = firstTitle.frame.minX
        let expectedHandleX = firstHandle.frame.maxX
        let lower = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.54))
        let upper = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.38))
        lower.press(forDuration: 0.05, thenDragTo: upper, withVelocity: .slow, thenHoldForDuration: 0)
        let laterTitle = app.staticTexts["6 · 晚风经过"].firstMatch
        let laterHandle = app.buttons["对6 · 晚风经过、NeoMusic 示例重新排序"].firstMatch
        XCTAssertTrue(laterTitle.isHittable && laterHandle.isHittable)
        XCTAssertEqual(laterTitle.frame.minX, expectedTitleX, accuracy: 1)
        XCTAssertEqual(laterHandle.frame.maxX, expectedHandleX, accuracy: 1)
    }

    @MainActor func testPausedLyricsArtworkRoundTrip() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-frontendReviewPreview", "player-performance"]
        app.launch()
        defer { app.terminate() }
        if app.buttons["暂停"].firstMatch.isHittable { app.buttons["暂停"].firstMatch.tap() }
        let lyrics = app.buttons["歌词"].firstMatch
        XCTAssertTrue(lyrics.waitForExistence(timeout: 15))
        for selected in [true, false, true] {
            lyrics.tap()
            let state = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "selected == %@", NSNumber(value: selected)), object: lyrics
            )
            XCTAssertEqual(XCTWaiter.wait(for: [state], timeout: 4), .completed)
        }
    }

    @MainActor func testOffscreenQueueHeaderReturnsAtLyricsPosition() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-frontendReviewPreview", "player-performance"]
        app.launch()
        defer { app.terminate() }
        let pause = app.buttons["暂停"].firstMatch
        XCTAssertTrue(pause.waitForExistence(timeout: 15))
        XCTAssertTrue(pause.wait(for: \.isHittable, toEqual: true, timeout: 5))
        pause.tap()
        XCTAssertTrue(app.buttons["播放"].firstMatch.waitForExistence(timeout: 5))
        let queue = app.buttons["继续播放"].firstMatch
        let lyrics = app.buttons["歌词"].firstMatch
        XCTAssertTrue(queue.waitForExistence(timeout: 15))
        queue.tap()
        let upcoming = app.staticTexts["2 · 沿着海岸"].firstMatch
        XCTAssertTrue(upcoming.waitForExistence(timeout: 5))
        let lower = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.60))
        let upper = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.22))
        lower.press(forDuration: 0.05, thenDragTo: upper, withVelocity: .fast, thenHoldForDuration: 0)
        XCTAssertFalse(upcoming.isHittable)
        lyrics.tap()
        let selected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "selected == true"), object: lyrics)
        XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 5), .completed)
        let title = app.staticTexts["1 · 窗边的光"].firstMatch
        let lyricsHeaderY = title.frame.minY
        queue.tap()
        XCTAssertTrue(upcoming.waitForExistence(timeout: 5))
        XCTAssertEqual(title.frame.minY, lyricsHeaderY, accuracy: 1)
    }

    @MainActor func testQueueArtworkReturnsToTheCurrentTrackFromBothScrollDirections() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-frontendReviewPreview", "player-performance"]
        app.launch()
        XCTAssertTrue(app.buttons["player.dismiss"].waitForExistence(timeout: 15))
        defer { app.terminate() }

        let next = app.buttons["下一首"].firstMatch
        let titles = ["窗边的光", "沿着海岸", "晚风经过"]
        for number in 2...13 {
            let title = "\(number) · \(titles[(number - 1) % titles.count])"
            next.tap()
            XCTAssertTrue(app.staticTexts[title].firstMatch.waitForExistence(timeout: 3))
        }
        let currentTitle = "13 · 窗边的光"
        let current = app.staticTexts[currentTitle].firstMatch
        let upcoming = app.staticTexts["14 · 沿着海岸"].firstMatch
        let queue = try XCTUnwrap(app.buttons.matching(identifier: "继续播放").allElementsBoundByIndex.first {
            $0.isHittable
        })
        let queueButton = app.coordinate(withNormalizedOffset:
            CGVector(dx: queue.frame.midX / app.frame.width, dy: queue.frame.midY / app.frame.height)
        )
        let artworkTitleY = current.frame.minY
        queueButton.tap()
        XCTAssertTrue(upcoming.waitForExistence(timeout: 5))
        let queueTitleY = current.frame.minY
        let upper = app.coordinate(withNormalizedOffset: CGVector(dx: 0.52, dy: 0.18))
        let lower = app.coordinate(withNormalizedOffset: CGVector(dx: 0.52, dy: 0.60))

        func leaveAndReturn() {
            queueButton.tap()
            XCTAssertTrue(current.waitForExistence(timeout: 3))
            XCTAssertEqual(current.frame.minY, artworkTitleY, accuracy: 2)
            queueButton.tap()
            XCTAssertTrue(upcoming.waitForExistence(timeout: 3))
            XCTAssertEqual(current.frame.minY, queueTitleY, accuracy: 2)
        }

        lower.press(forDuration: 0.04, thenDragTo: upper, withVelocity: .fast, thenHoldForDuration: 0)
        XCTAssertFalse(current.isHittable)
        leaveAndReturn()

        for _ in 0..<2 {
            upper.press(forDuration: 0.04, thenDragTo: lower, withVelocity: .fast, thenHoldForDuration: 0)
        }
        XCTAssertTrue(app.buttons["player.dismiss"].exists)
        XCTAssertFalse(upcoming.isHittable)
        XCTAssertFalse(current.isHittable)
        leaveAndReturn()
    }

    @MainActor func testShortTrackDragsReturnToCurrentSongForFiveRounds() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-frontendReviewPreview", "player-motion"]
        app.launch()
        let title = app.staticTexts["窗边的光"].firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 8))
        let originalFrame = title.frame
        for round in 0..<5 {
            let start = title.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            let finish = start.withOffset(CGVector(dx: round.isMultiple(of: 2) ? -35 : 35, dy: 0))
            start.press(forDuration: 0.05, thenDragTo: finish, withVelocity: .slow, thenHoldForDuration: 0.3)
            XCTAssertTrue(title.exists, "A short drag must keep the current song")
            XCTAssertEqual(title.frame.minX, originalFrame.minX, accuracy: 1)
            XCTAssertEqual(title.frame.minY, originalFrame.minY, accuracy: 1)
        }
        app.buttons["下一首"].tap()
        XCTAssertTrue(app.staticTexts["沿着海岸"].firstMatch.waitForExistence(timeout: 5))
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Five short drags followed by next track"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        app.terminate()
    }

    @MainActor func testTitleAndArtistDragSwitchTracksImmediatelyAndArtworkDragDoesNot() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-frontendReviewPreview", "player-motion"]
        app.launch()

        let firstTitle = app.staticTexts["窗边的光"].firstMatch
        XCTAssertTrue(firstTitle.waitForExistence(timeout: 8))
        let artist = app.buttons["NeoMusic 示例"].firstMatch
        XCTAssertTrue(artist.waitForExistence(timeout: 5))
        let artistX = artist.frame.minX

        let titleStart = firstTitle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        titleStart.press(forDuration: 0.05, thenDragTo: titleStart.withOffset(CGVector(dx: -140, dy: 0)),
                         withVelocity: .slow, thenHoldForDuration: 0.05)
        XCTAssertTrue(app.staticTexts["沿着海岸"].firstMatch.waitForExistence(timeout: 2))
        XCTAssertEqual(artist.frame.minX, artistX, accuracy: 1)

        let artistStart = artist.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        artistStart.press(forDuration: 0.05, thenDragTo: artistStart.withOffset(CGVector(dx: -140, dy: 0)),
                          withVelocity: .slow, thenHoldForDuration: 0.05)
        XCTAssertTrue(app.staticTexts["晚风经过"].firstMatch.waitForExistence(timeout: 2))

        let artworkStart = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.32))
        artworkStart.press(forDuration: 0.05, thenDragTo: artworkStart.withOffset(CGVector(dx: -160, dy: 0)))
        XCTAssertTrue(app.staticTexts["晚风经过"].firstMatch.exists)

        let thirdTitle = app.staticTexts["晚风经过"].firstMatch
        let rightStart = thirdTitle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        rightStart.press(forDuration: 0.05, thenDragTo: rightStart.withOffset(CGVector(dx: 140, dy: 0)),
                         withVelocity: .slow, thenHoldForDuration: 0.05)
        XCTAssertTrue(app.staticTexts["沿着海岸"].firstMatch.waitForExistence(timeout: 2))
        app.terminate()
    }

    @MainActor func testPlaybackFailureOpensAndDismissesOverExpandedPlayer() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-onlineLibraryPreview", "queue", "-missingPreviewAudio"]
        app.launch()

        let closePlayer = app.buttons["收起播放器"]
        XCTAssertTrue(closePlayer.waitForExistence(timeout: 8))
        let play = try XCTUnwrap(app.buttons.matching(identifier: "播放").allElementsBoundByIndex.first(where: \.isHittable))
        for attempt in 0..<2 {
            play.tap()
            let error = app.alerts["无法播放"]
            XCTAssertTrue(error.waitForExistence(timeout: 5))
            XCTAssertTrue(error.staticTexts["文件已移除或不可用"].exists)
            if attempt == 0 {
                let capture = XCTAttachment(screenshot: app.screenshot())
                capture.name = "Playback alert over expanded player"
                capture.lifetime = .keepAlways
                add(capture)
            }
            error.buttons["好"].tap()
            XCTAssertTrue(error.waitForNonExistence(timeout: 5))
            XCTAssertTrue(closePlayer.isHittable)
        }
    }

    @MainActor func testMiniPlayerAndQueueHeaderTrackSwipeOnLiveShell() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = [
            "-onlineLibraryPreview", "playlists",
            "-playerSwipeQueue",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL"
        ]
        app.launch()

        let playPause = app.buttons["mini.playPause"]
        XCTAssertTrue(playPause.waitForExistence(timeout: 8))

        let miniTitleArea = try XCTUnwrap(app.buttons.allElementsBoundByIndex.first {
            $0.frame.width > 80 && $0.frame.height > 26 && $0.frame.height < 64
                && abs($0.frame.midY - playPause.frame.midY) < 14
                && $0.frame.maxX <= playPause.frame.minX + 12
                && $0.isHittable
        }, "Mini-player title area")

        let track0Predicate = NSPredicate(format: "label CONTAINS %@", "物語りのワルツ")
        let track1Predicate = NSPredicate(format: "label CONTAINS %@", "Midnight Echo Across The Harbor")
        let track2Predicate = NSPredicate(format: "label CONTAINS %@", "Sunburst Skyline")
        XCTAssertTrue(app.descendants(matching: .any).matching(track0Predicate).firstMatch.waitForExistence(timeout: 3))

        let miniCenter = miniTitleArea.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        miniCenter.press(forDuration: 0.02, thenDragTo: miniCenter.withOffset(CGVector(dx: -120, dy: 0)),
                         withVelocity: .slow, thenHoldForDuration: 0.02)
        XCTAssertTrue(app.descendants(matching: .any).matching(track1Predicate).firstMatch.waitForExistence(timeout: 2))
        XCTAssertFalse(app.buttons["收起播放器"].exists)

        miniCenter.press(forDuration: 0.02, thenDragTo: miniCenter.withOffset(CGVector(dx: -120, dy: 0)),
                         withVelocity: .slow, thenHoldForDuration: 0.02)
        XCTAssertTrue(app.descendants(matching: .any).matching(track2Predicate).firstMatch.waitForExistence(timeout: 2))

        let artworkX = max(16, miniTitleArea.frame.minX - 24)
        let artworkCenter = app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: artworkX, dy: miniTitleArea.frame.midY))
        artworkCenter.press(forDuration: 0.02, thenDragTo: artworkCenter.withOffset(CGVector(dx: 120, dy: 0)),
                            withVelocity: .slow, thenHoldForDuration: 0.02)
        XCTAssertTrue(app.descendants(matching: .any).matching(track2Predicate).firstMatch.exists)

        miniCenter.press(forDuration: 0.02, thenDragTo: miniCenter.withOffset(CGVector(dx: 120, dy: 0)),
                         withVelocity: .slow, thenHoldForDuration: 0.02)
        XCTAssertTrue(app.descendants(matching: .any).matching(track1Predicate).firstMatch.waitForExistence(timeout: 2))

        miniTitleArea.tap()
        let dismiss = app.buttons["收起播放器"]
        XCTAssertTrue(dismiss.waitForExistence(timeout: 5))

        let queueButton = try XCTUnwrap(app.buttons.matching(identifier: "继续播放").allElementsBoundByIndex.first { $0.isHittable })
        queueButton.tap()
        let headerTitle = app.staticTexts["Midnight Echo Across The Harbor"].firstMatch
        XCTAssertTrue(headerTitle.waitForExistence(timeout: 3))
        let headerStart = headerTitle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        headerStart.press(forDuration: 0.03, thenDragTo: headerStart.withOffset(CGVector(dx: 140, dy: 0)),
                          withVelocity: .slow, thenHoldForDuration: 0.03)
        XCTAssertTrue(app.staticTexts["物語りのワルツ"].firstMatch.waitForExistence(timeout: 2))

        dismiss.tap()
        XCTAssertTrue(playPause.waitForExistence(timeout: 5))
        miniCenter.press(forDuration: 0.02, thenDragTo: miniCenter.withOffset(CGVector(dx: 0, dy: -220)),
                         withVelocity: .default, thenHoldForDuration: 0.02)
        XCTAssertTrue(dismiss.waitForExistence(timeout: 5))
        app.terminate()
    }
}
