//
//  FeedbackClientUITests.swift
//  FeedbackClientUITests
//

//

import XCTest

final class FeedbackClientUITests: XCTestCase {

    override func setUpWithError() throws {
        // Put setup code here. This method is called before the invocation of each test method in the class.

        // In UI tests it is usually best to stop immediately when a failure occurs.
        continueAfterFailure = false

        // In UI tests it’s important to set the initial state - such as interface orientation - required for your tests before they run. The setUp method is a good place to do this.
    }

    override func tearDownWithError() throws {
        // Put teardown code here. This method is called after the invocation of each test method in the class.
    }

    @MainActor
    func testExample() throws {
        // UI tests must launch the application that they test.
        let app = XCUIApplication()
        app.launch()

        // Use XCTAssert and related functions to verify your tests produce the correct results.
        // XCUIAutomation Documentation
        // https://developer.apple.com/documentation/xcuiautomation
    }

    @MainActor
    func testLaunchPerformance() throws {
        // This measures how long it takes to launch your application.
        measure(metrics: [XCTApplicationLaunchMetric()]) {
            XCUIApplication().launch()
        }
    }

    // MARK: - Phase 1 Task 3/4: Persistence across relaunch

    /// Verifies that host and port values entered in `SettingsView` are persisted
    /// via `@AppStorage` and restored after the app is terminated and relaunched.
    ///
    /// Known risk: `BonjourBrowser.start()` runs in `SettingsView.onAppear` and may
    /// trigger a system "Local Network" permission alert on first launch in a given
    /// simulator. If that alert appears, this test will fail waiting for the text
    /// fields to be hittable. This is not handled here (no interruption monitor is
    /// installed); if observed, grant Local Network permission once for this
    /// simulator/test target out of band, or pre-accept it before this test runs.
    @MainActor
    func testHostAndPortPersistAcrossRelaunch() throws {
        let testHost = "192.168.1.123"
        let testPort = "9090"

        let app = XCUIApplication()
        app.launch()

        let hostField = app.textFields["hostField"]
        let portField = app.textFields["portField"]

        XCTAssertTrue(hostField.waitForExistence(timeout: 5), "Host field should exist on launch")
        XCTAssertTrue(portField.waitForExistence(timeout: 5), "Port field should exist on launch")

        hostField.tap()
        // Clear any existing value first.
        if let currentValue = hostField.value as? String, !currentValue.isEmpty {
            hostField.tap()
            let deleteString = String(repeating: XCUIKeyboardKey.delete.rawValue, count: currentValue.count)
            hostField.typeText(deleteString)
        }
        hostField.typeText(testHost)

        portField.tap()
        if let currentValue = portField.value as? String, !currentValue.isEmpty {
            let deleteString = String(repeating: XCUIKeyboardKey.delete.rawValue, count: currentValue.count)
            portField.typeText(deleteString)
        }
        portField.typeText(testPort)

        // Dismiss keyboard / commit onChange by tapping elsewhere.
        // Uses the Form's container element rather than a section header's rendered
        // text: SwiftUI renders Section header text in all-caps at the platform level
        // (e.g. "Server Address" -> "SERVER ADDRESS"), so matching on the literal
        // source string is brittle and breaks if that styling or the header text
        // changes. app.otherElements.firstMatch targets the Form container itself,
        // which exists regardless of header casing or wording.
        app.otherElements.firstMatch.tap()

        // Terminate and relaunch to verify persistence (not just in-memory state).
        app.terminate()
        app.launch()

        let hostFieldAfterRelaunch = app.textFields["hostField"]
        let portFieldAfterRelaunch = app.textFields["portField"]

        XCTAssertTrue(hostFieldAfterRelaunch.waitForExistence(timeout: 5), "Host field should exist after relaunch")
        XCTAssertTrue(portFieldAfterRelaunch.waitForExistence(timeout: 5), "Port field should exist after relaunch")

        XCTAssertEqual(
            hostFieldAfterRelaunch.value as? String,
            testHost,
            "Host should be restored from UserDefaults after relaunch"
        )
        XCTAssertEqual(
            portFieldAfterRelaunch.value as? String,
            testPort,
            "Port should be restored from UserDefaults after relaunch"
        )
    }
}
