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

        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.22, dy: 0.5))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0)

        let expectClosed = expectation(
            for: NSPredicate(format: "exists == false"),
            evaluatedWith: threadsButton
        )
        wait(for: [expectClosed], timeout: 3)

        // Reopen sidebar via toggle and verify swiping left from the right pane also closes it.
        let sidebarToggle = app.buttons["revue.overview.sidebarButton"]
        XCTAssertTrue(sidebarToggle.waitForExistence(timeout: 3))
        sidebarToggle.tap()
        XCTAssertTrue(threadsButton.waitForExistence(timeout: 3), "Sidebar should reopen")

        let rightStart = app.coordinate(withNormalizedOffset: CGVector(dx: 0.65, dy: 0.5))
        let rightEnd = app.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.5))
        rightStart.press(forDuration: 0.05, thenDragTo: rightEnd, withVelocity: .fast, thenHoldForDuration: 0)

        let expectClosedFromRightPane = expectation(
            for: NSPredicate(format: "exists == false"),
            evaluatedWith: threadsButton
        )
        wait(for: [expectClosedFromRightPane], timeout: 3)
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
}
