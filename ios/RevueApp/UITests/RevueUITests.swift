import XCTest

/// Experiment A1 XCUITest: opens the bundled btcd fixture from the Inbox, verifies left-hand rail
/// and Core Text CodeCanvasView, taps a code token, steps Next/Back, and attaches a screenshot.
final class RevueUITests: XCTestCase {
    @MainActor
    func testStage1TapAndScreenshot() throws {
        let app = XCUIApplication()
        app.launch()

        let bundledButton = app.buttons["revue.inbox.bundledBTCD"]
        XCTAssertTrue(bundledButton.waitForExistence(timeout: 5), "Inbox bundled btcd fixture button should exist")
        bundledButton.tap()

        let canvas = app.scrollViews["revue.codeCanvas"]
        XCTAssertTrue(canvas.waitForExistence(timeout: 5), "CodeCanvasView should appear")

        let nextButton = app.buttons["revue.rail.next"]
        let backButton = app.buttons["revue.rail.back"]
        XCTAssertTrue(nextButton.exists, "Left-hand rail Next button should exist")
        XCTAssertTrue(backButton.exists, "Left-hand rail Back button should exist")

        let codeTap = canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.35))
        codeTap.tap()

        let shot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = "stage2-after-tap"
        attachment.lifetime = .keepAlways
        add(attachment)

        nextButton.tap()
        backButton.tap()
    }
}
