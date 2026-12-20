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

        let backToRevue = app.buttons["revue.threads.backToRevueButton"]
        XCTAssertTrue(backToRevue.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["revue.workspaceTab.reviews"].exists)
        XCTAssertFalse(app.buttons["revue.workspaceTab.files"].exists)

        app.buttons["revue.workQueue.sidebarToggle"].tap()

        let prompt = app.descendants(matching: .any)["revue.newSession.promptEditor"]
        prompt.tap()
        prompt.typeText("Review the parser")
        app.buttons["revue.workQueue.sidebarToggle"].press(forDuration: 1)
        app.buttons["Files"].tap()

        app.buttons["revue.files.overviewSidebarButton"].tap()
        threads.tap()
        XCTAssertEqual(prompt.value as? String, "Review the parser")

        backToRevue.tap()
        XCTAssertTrue(app.buttons["revue.workspaceTab.files"].waitForExistence(timeout: 5))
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

        // 4. Switch to Threads tab and verify swipe-to-close works there too.
        XCTAssertTrue(reviewSidebarBtn.waitForExistence(timeout: 3))
        reviewSidebarBtn.tap()
        XCTAssertTrue(threadsButton.waitForExistence(timeout: 3))
        threadsButton.tap()

        let backToRevue = app.buttons["revue.threads.backToRevueButton"]
        XCTAssertTrue(backToRevue.waitForExistence(timeout: 5), "Threads sidebar should be visible")
        start.press(forDuration: 0.0, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0)
        let expectClosedInThreads = expectation(
            for: NSPredicate(format: "exists == false"),
            evaluatedWith: backToRevue
        )
        wait(for: [expectClosedInThreads], timeout: 3)

        // 5. Return to Reviews, switch to Files tab, and verify swipe-to-close works there too.
        let threadsToggle = app.buttons["revue.workQueue.sidebarToggle"]
        XCTAssertTrue(threadsToggle.waitForExistence(timeout: 3))
        threadsToggle.tap()
        XCTAssertTrue(backToRevue.waitForExistence(timeout: 3))
        backToRevue.tap()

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
    func testCompanionThreadDrawerMinimizesRestoresAndQuotesFromReview() {
        let app = XCUIApplication()
        app.launch()

        let bundledButton = app.buttons["revue.inbox.bundledBTCD"]
        XCTAssertTrue(bundledButton.waitForExistence(timeout: 5))
        bundledButton.tap()

        let canvas = app.scrollViews["revue.codeCanvas"]
        XCTAssertTrue(canvas.waitForExistence(timeout: 5))

        // 1. Open Companion Thread drawer directly from Review top bar.
        let threadToggle = app.buttons["revue.topBar.companionThreadButton"]
        XCTAssertTrue(threadToggle.waitForExistence(timeout: 3))
        threadToggle.tap()

        let companionPanel = app.descendants(matching: .any)["revue.companion.panel"]
        XCTAssertTrue(companionPanel.waitForExistence(timeout: 3))

        let prompt = app.descendants(matching: .any)["revue.newSession.promptEditor"]
        XCTAssertTrue(prompt.waitForExistence(timeout: 3))
        prompt.tap()
        prompt.typeText("Check validation path")

        // 2. Minimize to floating mini-pill so full code is unobstructed, then restore with draft intact.
        let minimizeBtn = app.buttons["revue.companion.minimizeButton"]
        XCTAssertTrue(minimizeBtn.waitForExistence(timeout: 3))
        minimizeBtn.tap()

        let miniPill = app.buttons["revue.companion.miniPill"]
        XCTAssertTrue(miniPill.waitForExistence(timeout: 3))
        miniPill.tap()

        XCTAssertTrue(companionPanel.waitForExistence(timeout: 3))
        XCTAssertEqual(prompt.value as? String, "Check validation path")

        // 3. Close drawer, tap code to open Peek, and tap Quote to drop a reference straight into the thread composer.
        let closeBtn = app.buttons["revue.companion.closeButton"]
        XCTAssertTrue(closeBtn.waitForExistence(timeout: 3))
        closeBtn.tap()

        let codeTap = canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.35))
        codeTap.tap()

        let quoteBtn = app.buttons["revue.peek.quoteInThread"]
        if quoteBtn.waitForExistence(timeout: 3) {
            quoteBtn.tap()
            XCTAssertTrue(companionPanel.waitForExistence(timeout: 3))
            let updatedPrompt = (prompt.value as? String) ?? ""
            XCTAssertTrue(updatedPrompt.contains("Check validation path"))
            XCTAssertTrue(updatedPrompt.contains("`"))
        }
    }
}
