import AppKit
import XCTest

final class OpenDiskUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    // A sheet transition or another application can change focus while an
    // element is becoming hittable. Check both conditions before a single click.
    @MainActor
    private func click(_ element: XCUIElement, in app: XCUIApplication, timeout: TimeInterval = 15,
                       file: StaticString = #filePath, line: UInt = #line) throws {
        guard app.wait(for: .runningForeground, timeout: timeout),
              element.wait(for: \.isHittable, toEqual: true, timeout: timeout),
              app.state == .runningForeground else {
            XCTFail("OpenDisk could not reach \(element). App state \(app.state.rawValue).", file: file, line: line)
            throw CocoaError(.userCancelled)
        }
        element.click()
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
    func testInspectionPanelsOpenWithoutStartingAScan() throws {
        let app = XCUIApplication()
        app.launchEnvironment["OPENDISK_UI_TEST"] = "1"
        app.launch()
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 15))
        for title in ["Projects", "What grew?", "Model manager", "Duplicates", "Scan coverage", "Always keep"] {
            try click(window.buttons[title], in: app, timeout: 10)
            let sheet = app.sheets.firstMatch
            XCTAssertTrue(sheet.waitForExistence(timeout: 5), title)
            if title == "Scan coverage" {
                XCTAssertTrue(sheet.buttons["Add folder or drive…"].exists)
                XCTAssertFalse(sheet.buttons["Export summary…"].isEnabled)
            }
            if title == "Always keep" {
                XCTAssertTrue(sheet.buttons["Add files or folders…"].isEnabled)
            }
            try click(sheet.buttons["Done"], in: app)
            XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
        }
        XCTAssertTrue(window.buttons["Deep scan"].isEnabled)
    }

    private func makeLogFixture() throws -> URL {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let logs = root.appendingPathComponent(".codex/log")
        try fm.createDirectory(at: logs, withIntermediateDirectories: true)
        for name in ["alpha", "beta"] {
            let file = logs.appendingPathComponent(name)
            try Data("sample".utf8).write(to: file)
            try fm.setAttributes([.modificationDate: Date.now.addingTimeInterval(-7200)], ofItemAtPath: file.path)
        }
        return root
    }

    @MainActor
    func testVerificationKeepsOneCopyAcrossViews() throws {
        let root = try makeLogFixture()
        let app = XCUIApplication()
        app.launchEnvironment["OPENDISK_UI_TEST"] = "1"
        app.launchEnvironment["OPENDISK_UI_FIXTURE_ROOT"] = root.path
        app.launch()
        let window = app.windows.firstMatch
        try click(window.buttons["Duplicates"], in: app)
        let sheet = app.sheets.firstMatch
        let verify = sheet.buttons["Verify Mac files"]
        XCTAssertTrue(verify.waitForExistence(timeout: 10))
        XCTAssertTrue(sheet.checkBoxes["Include session history"].exists)
        let copies = sheet.checkBoxes.matching(identifier: "select-verified-duplicate")
        XCTAssertEqual(copies.count, 0)
        try click(verify, in: app)
        XCTAssertTrue(copies.element(boundBy: 1).waitForExistence(timeout: 10))
        XCTAssertTrue(sheet.buttons["Select all but newest"].exists)
        try click(copies.firstMatch, in: app)
        XCTAssertTrue(copies.element(boundBy: 1).waitForNonExistence(timeout: 5))
        XCTAssertEqual(copies.count, 1)
        try click(sheet.buttons["Done"], in: app)
        XCTAssertTrue(window.staticTexts["1 selected"].waitForExistence(timeout: 10))
        let logs = root.appendingPathComponent(".codex/log")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: logs.path).count, 2)
    }

    @MainActor
    func testFilteredSelectionAndEditableReview() throws {
        let root = try makeLogFixture()
        let logs = root.appendingPathComponent(".codex/log")
        let app = XCUIApplication()
        app.launchEnvironment["OPENDISK_UI_TEST"] = "1"
        app.launchEnvironment["OPENDISK_UI_FIXTURE_ROOT"] = root.path
        app.launch()
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 15))
        try click(window.checkBoxes["select-group-logs"], in: app)
        XCTAssertTrue(window.staticTexts["2 selected"].waitForExistence(timeout: 10))
        try click(window.buttons["containers-scope"], in: app)
        XCTAssertTrue(window.staticTexts["2 hidden"].waitForExistence(timeout: 10))
        try click(window.buttons["Review selection"], in: app)
        let sheet = app.sheets.firstMatch
        try click(sheet.checkBoxes.matching(identifier: "include-reviewed-item").firstMatch, in: app)
        let count = NSPredicate(format: "label BEGINSWITH '1 selected' OR value BEGINSWITH '1 selected'")
        XCTAssertTrue(sheet.staticTexts.containing(count).firstMatch.waitForExistence(timeout: 5))
        try click(sheet.buttons["Cancel"], in: app)
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: logs.path).count, 2)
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
        try click(minimize, in: app)
        XCTAssertTrue(window.wait(for: \.isHittable, toEqual: false, timeout: 15))
        // Send the same reopen request as clicking the app's Dock icon.
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.environment = app.launchEnvironment
        _ = try await NSWorkspace.shared.openApplication(at: bundle, configuration: configuration)
        XCTAssertTrue(window.wait(for: \.isHittable, toEqual: true, timeout: 15))
        XCTAssertEqual(app.windows.count, 1)
        try click(window.buttons["Disk Analyzer"], in: app)
        // The picker resizes the window as its controls appear.
        let picker = window.buttons["Scan Folder…"]
        XCTAssertTrue(picker.waitForExistence(timeout: 15))
        try click(window.buttons[XCUIIdentifierCloseWindow], in: app)
        XCTAssertTrue(window.waitForNonExistence(timeout: 15))
        _ = try await NSWorkspace.shared.openApplication(at: bundle, configuration: configuration)
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 15))
    }
}
