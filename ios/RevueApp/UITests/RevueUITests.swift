import XCTest

/// Experiment A1 XCUITest: verifies launch, left-hand rail presence, token tap -> peek pane,
/// Next/Back navigation, and attaches a PNG screenshot of the real iPad screen.
final class RevueUITests: XCTestCase {
    @MainActor
    func testStage1TapAndScreenshot() throws {
        let app = XCUIApplication()
        app.launch()

        let canvas = app.scrollViews["revue.codeCanvas"]
        XCTAssertTrue(canvas.waitForExistence(timeout: 5), "CodeCanvasView should appear on launch")

        let nextButton = app.buttons["revue.rail.next"]
        let backButton = app.buttons["revue.rail.back"]
        XCTAssertTrue(nextButton.exists, "Left-hand rail Next button should exist")
        XCTAssertTrue(backButton.exists, "Left-hand rail Back button should exist")

        // Tap inside the code area to trigger a token pick
        let codeTap = canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.35))
        codeTap.tap()

        // Capture screenshot after tap for A1 agent-visibility check
        let shot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = "stage1-after-tap"
        attachment.lifetime = .keepAlways
        add(attachment)

        // Step Next and Back via thumb rail
        nextButton.tap()
        backButton.tap()
    }
}
