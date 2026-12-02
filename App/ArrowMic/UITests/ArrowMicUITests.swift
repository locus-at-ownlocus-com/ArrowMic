import XCTest

final class ArrowMicUITests: XCTestCase {
    func testRecordListShare() throws {
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(en)"]
        addUIInterruptionMonitor(withDescription: "Microphone") { alert in
            for b in ["Allow", "允许", "OK"] where alert.buttons[b].exists { alert.buttons[b].tap(); return true }
            return false
        }
        app.launch()
        // System microphone prompt on a fresh install (device runs).
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Allow"]
        if allow.waitForExistence(timeout: 3) { allow.tap() }
        // First-launch warning (Simulator has no FOA → "cannot aim").
        let use = app.buttons["Use as a normal recorder"]
        if use.waitForExistence(timeout: 5) { use.tap() }
        let rec = app.buttons["Record"]
        XCTAssertTrue(rec.waitForExistence(timeout: 10))
        // Wait until the microphone runs (the record button is enabled then).
        let enabled = NSPredicate(format: "isEnabled == true")
        expectation(for: enabled, evaluatedWith: rec)
        waitForExpectations(timeout: 10)
        rec.tap()
        sleep(3)
        app.buttons["Stop recording"].tap()
        XCTAssertTrue(app.staticTexts["Saved · WAV 44.1 kHz"].waitForExistence(timeout: 5))
        app.buttons["Recordings"].tap()
        let share = app.buttons["Share"].firstMatch
        XCTAssertTrue(share.waitForExistence(timeout: 5))
        share.tap()
        // The standard share sheet.
        XCTAssertTrue(app.otherElements["ActivityListView"].waitForExistence(timeout: 8)
                      || app.buttons["Save to Files"].waitForExistence(timeout: 2)
                      || app.cells["Save to Files"].waitForExistence(timeout: 2))
    }
}
