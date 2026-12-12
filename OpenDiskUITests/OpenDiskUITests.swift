import AppKit
import XCTest

final class OpenDiskUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testAppLaunchesAndShowsMainWindow() throws {
        let app = XCUIApplication()
        app.launchEnvironment["OPENDISK_UI_TEST"] = "1"
        app.launch()

        XCTAssertTrue(
            app.wait(for: .runningForeground, timeout: 30),
            "App should reach the foreground after launch"
        )
        XCTAssertTrue(
            app.windows.firstMatch.waitForExistence(timeout: 30),
            "Main window should appear after launch"
        )

        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Launch"
        attachment.lifetime = .deleteOnSuccess
        add(attachment)
    }

    @MainActor
    func testNativeWindowControlsAndDiskNavigation() async throws {
        let app = XCUIApplication()
        app.launchEnvironment["OPENDISK_UI_TEST"] = "1"
        app.launch()
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 15))
        XCTAssertTrue(window.buttons["Deep scan"].exists)
        XCTAssertTrue(window.buttons[XCUIIdentifierCloseWindow].isEnabled)
        XCTAssertTrue(window.buttons[XCUIIdentifierFullScreenWindow].isEnabled)
        let minimize = window.buttons[XCUIIdentifierMinimizeWindow]
        XCTAssertTrue(minimize.isEnabled)
        let instances = NSRunningApplication.runningApplications(
            withBundleIdentifier: "dev.manex.OpenDiskAI"
        )
        // A notification or another app can take focus between the assertions.
        let instance = instances.count == 1 ? instances.first : instances.first(where: { $0.isActive })
        let bundle = try XCTUnwrap(instance?.bundleURL)
        app.activate()
        minimize.click()
        XCTAssertTrue(window.wait(for: \.isHittable, toEqual: false, timeout: 15))
        // Send the same reopen request as clicking the app's Dock icon.
        _ = try await NSWorkspace.shared.openApplication(at: bundle, configuration: .init())
        XCTAssertTrue(window.wait(for: \.isHittable, toEqual: true, timeout: 15))
        XCTAssertEqual(app.windows.count, 1)
        window.buttons["Disk Analyzer"].click()
        XCTAssertTrue(window.buttons["Scan Folder…"].waitForExistence(timeout: 15))
        window.buttons[XCUIIdentifierCloseWindow].click()
        XCTAssertTrue(window.waitForNonExistence(timeout: 15))
        _ = try await NSWorkspace.shared.openApplication(at: bundle, configuration: .init())
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 15))
    }
}
