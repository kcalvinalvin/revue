import XCTest

/// XCUITest verifying the redesigned full-width iPadOS reader:
/// opens the bundled btcd fixture, confirms no permanent side rail by default,
/// verifies top bar + docked bottom toolbar, taps a code token to inspect the
/// self-contained Peek card, opens the slide-over Navigator drawer, and steps commits.
final class RevueUITests: XCTestCase {
    @MainActor
    func testWorkspaceSwitchPreservesThreadDraft() {
        let app = XCUIApplication()
        app.launch()

        let threads = app.buttons["revue.workspaceTab.threads"]
        XCTAssertTrue(threads.waitForExistence(timeout: 5))
        threads.tap()

        // Unified sidebar keeps Reviews, Threads, and Files tabs visible directly (no back-button detour).
        let reviewsTab = app.buttons["revue.workspaceTab.reviews"]
        let filesTab = app.buttons["revue.workspaceTab.files"]
        XCTAssertTrue(reviewsTab.waitForExistence(timeout: 5))
        XCTAssertTrue(filesTab.exists)

        let prompt = app.descendants(matching: .any)["revue.newSession.promptEditor"]
        XCTAssertTrue(prompt.waitForExistence(timeout: 5))
        prompt.tap()
        prompt.typeText("Review the parser")

        filesTab.tap()
        XCTAssertTrue(app.buttons["revue.files.searchButton"].waitForExistence(timeout: 5))

        threads.tap()
        XCTAssertEqual(prompt.value as? String, "Review the parser")

        // Fixed top-bar flip toggle switches straight back to Files with one tap.
        let flipCode = app.buttons["revue.topBar.flipCode"]
        XCTAssertTrue(flipCode.waitForExistence(timeout: 5))
        flipCode.tap()
        XCTAssertTrue(app.buttons["revue.files.overviewSidebarButton"].waitForExistence(timeout: 5))
    }

    @MainActor
    func testSidebarSwipeLeftClosesSidebar() {
        let app = XCUIApplication()
        app.launch()

        let threadsButton = app.buttons["revue.workspaceTab.threads"]
        XCTAssertTrue(threadsButton.waitForExistence(timeout: 5), "Sidebar should start visible")

        // 1. Reviews overview: fast no-hold drag over the sidebar list closes sidebar.
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.22, dy: 0.5))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.5))
        start.press(forDuration: 0.0, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0)

        let expectClosed = expectation(
            for: NSPredicate(format: "exists == false"),
            evaluatedWith: threadsButton
        )
        wait(for: [expectClosed], timeout: 3)

        // 2. Reviews overview: reopen sidebar and verify swiping left from the right pane closes it.
        let sidebarToggle = app.buttons["revue.overview.sidebarButton"]
        XCTAssertTrue(sidebarToggle.waitForExistence(timeout: 3))
        sidebarToggle.tap()
        XCTAssertTrue(threadsButton.waitForExistence(timeout: 3), "Sidebar should reopen")

        let rightStart = app.coordinate(withNormalizedOffset: CGVector(dx: 0.65, dy: 0.5))
        let rightEnd = app.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.5))
        rightStart.press(forDuration: 0.0, thenDragTo: rightEnd, withVelocity: .fast, thenHoldForDuration: 0)

        let expectClosedFromRightPane = expectation(
            for: NSPredicate(format: "exists == false"),
            evaluatedWith: threadsButton
        )
        wait(for: [expectClosedFromRightPane], timeout: 3)

        // 3. Open bundled btcd diff (ReviewShellViewController) and verify swipe-to-close works
        // starting on both the sidebar and CodeCanvasView.
        XCTAssertTrue(sidebarToggle.waitForExistence(timeout: 3))
        sidebarToggle.tap()
        XCTAssertTrue(threadsButton.waitForExistence(timeout: 3))

        let bundledButton = app.buttons["revue.inbox.bundledBTCD"]
        XCTAssertTrue(bundledButton.waitForExistence(timeout: 5))
        bundledButton.tap()

        let canvas = app.scrollViews["revue.codeCanvas"]
        XCTAssertTrue(canvas.waitForExistence(timeout: 5), "CodeCanvasView should appear")

        let reviewSidebarBtn = app.buttons["revue.topBar.reviewsSidebar"]
        if !threadsButton.exists {
            XCTAssertTrue(reviewSidebarBtn.waitForExistence(timeout: 3))
            reviewSidebarBtn.tap()
            XCTAssertTrue(threadsButton.waitForExistence(timeout: 3))
        }
        start.press(forDuration: 0.0, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0)
        let expectClosedInReview = expectation(
            for: NSPredicate(format: "exists == false"),
            evaluatedWith: threadsButton
        )
        wait(for: [expectClosedInReview], timeout: 3)

        XCTAssertTrue(reviewSidebarBtn.waitForExistence(timeout: 3))
        reviewSidebarBtn.tap()
        XCTAssertTrue(threadsButton.waitForExistence(timeout: 3))

        let canvasStart = canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.5))
        let canvasEnd = canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.5))
        canvasStart.press(forDuration: 0.0, thenDragTo: canvasEnd, withVelocity: .fast, thenHoldForDuration: 0)
        let expectClosedFromCanvas = expectation(
            for: NSPredicate(format: "exists == false"),
            evaluatedWith: threadsButton
        )
        wait(for: [expectClosedFromCanvas], timeout: 3)

        // 4. Switch to Threads tab via unified sidebar and verify swipe-to-close works there too.
        XCTAssertTrue(reviewSidebarBtn.waitForExistence(timeout: 3))
        reviewSidebarBtn.tap()
        XCTAssertTrue(threadsButton.waitForExistence(timeout: 3))
        threadsButton.tap()

        let newThreadBtn = app.buttons["revue.workQueue.newButton"]
        XCTAssertTrue(newThreadBtn.waitForExistence(timeout: 5), "Threads sidebar should be visible")
        start.press(forDuration: 0.0, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0)
        let expectClosedInThreads = expectation(
            for: NSPredicate(format: "exists == false"),
            evaluatedWith: newThreadBtn
        )
        wait(for: [expectClosedInThreads], timeout: 3)

        // 5. Reopen unified sidebar, switch straight to Files tab, and verify swipe-to-close works there too.
        let threadsToggle = app.buttons["revue.workQueue.sidebarToggle"]
        XCTAssertTrue(threadsToggle.waitForExistence(timeout: 3))
        threadsToggle.tap()
        XCTAssertTrue(newThreadBtn.waitForExistence(timeout: 3))

        let filesTab = app.buttons["revue.workspaceTab.files"]
        XCTAssertTrue(filesTab.waitForExistence(timeout: 3))
        filesTab.tap()

        let filesSearch = app.buttons["revue.files.searchButton"]
        XCTAssertTrue(filesSearch.waitForExistence(timeout: 5), "Files sidebar should be visible")
        start.press(forDuration: 0.0, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0)
        let expectClosedInFiles = expectation(
            for: NSPredicate(format: "exists == false"),
            evaluatedWith: filesSearch
        )
        wait(for: [expectClosedInFiles], timeout: 3)
    }

    @MainActor
    func testStage1TapAndScreenshot() throws {
        let app = XCUIApplication()
        app.launch()

        let bundledButton = app.buttons["revue.inbox.bundledBTCD"]
        XCTAssertTrue(bundledButton.waitForExistence(timeout: 5), "Inbox bundled btcd fixture button should exist")
        bundledButton.tap()

        let canvas = app.scrollViews["revue.codeCanvas"]
        XCTAssertTrue(canvas.waitForExistence(timeout: 5), "CodeCanvasView should appear")

        let navButton = app.buttons["revue.topBar.navigator"]
        let nextCommitButton = app.buttons["revue.toolbar.nextCommit"]
        let filesButton = app.buttons["revue.toolbar.files"]
        XCTAssertTrue(navButton.exists, "Top-bar Navigator button should exist")
        XCTAssertTrue(nextCommitButton.exists, "Bottom toolbar next commit button should exist")
        XCTAssertTrue(filesButton.exists, "Bottom toolbar Files button should exist")
        XCTAssertFalse(app.buttons["revue.rail.next"].exists, "Legacy permanent side rail should be hidden by default")

        let codeTap = canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.35))
        codeTap.tap()

        let shot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = "stage2-after-tap"
        attachment.lifetime = .keepAlways
        add(attachment)

        let closePeek = app.buttons["revue.peek.close"]
        if closePeek.waitForExistence(timeout: 2) {
            closePeek.tap()
        }

        navButton.tap()
        let closeNav = app.buttons["revue.navigator.close"]
        XCTAssertTrue(closeNav.waitForExistence(timeout: 3), "Slide-over Navigator drawer should open")
        closeNav.tap()

        // Reopen Navigator and verify left-swipe over a SwiftUI commit row closes only the Navigator
        // without collapsing the outer split sidebar behind it.
        navButton.tap()
        let firstCommitRow = app.buttons["revue.navigator.commit.0"]
        XCTAssertTrue(firstCommitRow.waitForExistence(timeout: 3), "Navigator commit row should appear")
        let navDragStart = firstCommitRow.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.5))
        let navDragEnd = firstCommitRow.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.5))
        navDragStart.press(forDuration: 0.05, thenDragTo: navDragEnd, withVelocity: .fast, thenHoldForDuration: 0)
        let expectNavSwipedClosed = expectation(
            for: NSPredicate(format: "exists == false"),
            evaluatedWith: closeNav
        )
        wait(for: [expectNavSwipedClosed], timeout: 3)

        nextCommitButton.tap()
    }

    @MainActor
    func testSeamlessReviewThreadsFlipAndQuoteFromReview() {
        let app = XCUIApplication()
        app.launch()

        let bundledButton = app.buttons["revue.inbox.bundledBTCD"]
        XCTAssertTrue(bundledButton.waitForExistence(timeout: 5))
        bundledButton.tap()

        let canvas = app.scrollViews["revue.codeCanvas"]
        XCTAssertTrue(canvas.waitForExistence(timeout: 5))

        // 1. Tap fixed top-bar Threads segment -> flips directly into full Threads workspace.
        let flipThreads = app.buttons["revue.topBar.flipThreads"]
        XCTAssertTrue(flipThreads.waitForExistence(timeout: 3))
        flipThreads.tap()

        let prompt = app.descendants(matching: .any)["revue.newSession.promptEditor"]
        XCTAssertTrue(prompt.waitForExistence(timeout: 3))
        prompt.tap()
        prompt.typeText("Check validation path")

        // 2. Tap fixed top-bar Review segment -> flips straight back to the same diff with 0 state loss.
        let flipCode = app.buttons["revue.topBar.flipCode"]
        XCTAssertTrue(flipCode.waitForExistence(timeout: 3))
        flipCode.tap()
        XCTAssertTrue(canvas.waitForExistence(timeout: 3))

        // 3. Tap code to open Peek and tap Quote -> inserts code reference and flips to Threads with draft intact.
        let codeTap = canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.35))
        codeTap.tap()

        let quoteBtn = app.buttons["revue.peek.quoteInThread"]
        if quoteBtn.waitForExistence(timeout: 3) {
            quoteBtn.tap()
            XCTAssertTrue(prompt.waitForExistence(timeout: 3))
            let updatedPrompt = (prompt.value as? String) ?? ""
            XCTAssertTrue(updatedPrompt.contains("Check validation path"))
            XCTAssertTrue(updatedPrompt.contains("`"))
        }
    }
}
