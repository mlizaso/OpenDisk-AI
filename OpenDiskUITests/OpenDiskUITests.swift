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
    func testInspectionPanelsOpenWithoutStartingAScan() throws {
        let app = XCUIApplication()
        app.launchEnvironment["OPENDISK_UI_TEST"] = "1"
        app.launch()
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 15))
        for title in ["Projects", "What grew?", "Model manager", "Duplicates", "Scan coverage", "Always keep"] {
            if app.state != .runningForeground { app.activate() }
            let button = window.buttons[title]
            try XCTUnwrap(button.wait(for: \.isHittable, toEqual: true, timeout: 10) ? button : nil, title).click()
            let sheet = app.sheets.firstMatch
            XCTAssertTrue(sheet.waitForExistence(timeout: 5), title)
            if title == "Scan coverage" {
                XCTAssertTrue(sheet.buttons["Add folder or drive…"].exists)
                XCTAssertFalse(sheet.buttons["Export summary…"].isEnabled)
            }
            if app.state != .runningForeground { app.activate() }
            sheet.buttons["Done"].click()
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
        let duplicates = window.buttons["Duplicates"]
        XCTAssertTrue(duplicates.wait(for: \.isHittable, toEqual: true, timeout: 15))
        duplicates.click()
        let sheet = app.sheets.firstMatch
        let verify = sheet.buttons["Verify Mac files"]
        XCTAssertTrue(verify.waitForExistence(timeout: 10))
        let copies = sheet.checkBoxes.matching(identifier: "select-verified-duplicate")
        XCTAssertEqual(copies.count, 0)
        verify.click()
        XCTAssertTrue(copies.element(boundBy: 1).waitForExistence(timeout: 10))
        copies.firstMatch.click()
        XCTAssertTrue(copies.element(boundBy: 1).waitForNonExistence(timeout: 5))
        XCTAssertEqual(copies.count, 1)
        sheet.buttons["Done"].click()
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
        func click(_ element: XCUIElement) throws {
            for _ in 0..<3 {
                if app.state != .runningForeground { app.activate() }
                if element.wait(for: \.isHittable, toEqual: true, timeout: 5), app.state == .runningForeground {
                    element.click()
                    return
                }
            }
            XCTFail("Could not reach \(element) in the test window. \(window.debugDescription)")
            throw CocoaError(.userCancelled)
        }
        try click(window.checkBoxes["select-group-logs"])
        XCTAssertTrue(window.staticTexts["2 selected"].waitForExistence(timeout: 10))
        try click(window.buttons["containers-scope"])
        XCTAssertTrue(window.staticTexts["2 hidden"].waitForExistence(timeout: 10))
        try click(window.buttons["Review selection"])
        let sheet = app.sheets.firstMatch
        try click(sheet.checkBoxes.matching(identifier: "include-reviewed-item").firstMatch)
        let count = NSPredicate(format: "label BEGINSWITH '1 selected' OR value BEGINSWITH '1 selected'")
        XCTAssertTrue(sheet.staticTexts.containing(count).firstMatch.waitForExistence(timeout: 5))
        try click(sheet.buttons["Cancel"])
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
        func clickWhenReady(_ button: XCUIElement) throws {
            if app.state != .runningForeground { app.activate() }
            let ready = button.isHittable || button.wait(for: \.isHittable, toEqual: true, timeout: 15)
            let target = ready && app.state == .runningForeground ? button : nil
            try XCTUnwrap(target, "OpenDisk lost focus or the button is unavailable").click()
        }

        try clickWhenReady(minimize)
        XCTAssertTrue(window.wait(for: \.isHittable, toEqual: false, timeout: 15))
        // Send the same reopen request as clicking the app's Dock icon.
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.environment = app.launchEnvironment
        _ = try await NSWorkspace.shared.openApplication(at: bundle, configuration: configuration)
        XCTAssertTrue(window.wait(for: \.isHittable, toEqual: true, timeout: 15))
        XCTAssertEqual(app.windows.count, 1)
        try clickWhenReady(window.buttons["Disk Analyzer"])
        // The picker resizes the window as its controls appear.
        let picker = window.buttons["Scan Folder…"]
        XCTAssertTrue(picker.waitForExistence(timeout: 15))
        try clickWhenReady(window.buttons[XCUIIdentifierCloseWindow])
        XCTAssertTrue(window.waitForNonExistence(timeout: 15))
        _ = try await NSWorkspace.shared.openApplication(at: bundle, configuration: configuration)
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 15))
    }
}
