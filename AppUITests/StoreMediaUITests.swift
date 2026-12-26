import XCTest

/// The App Store screenshots and app preview, made from the app itself (store/metadata.md, "Screenshots and app preview"). Not a test of behaviour: it runs only
/// when `tools/store_media.sh` gives it a folder (`STORE_MEDIA_DIR`), and is skipped everywhere else. The run is the debug demo run over the real catalog with
/// sending faked, so no broker is contacted.
final class StoreMediaUITests: UITestCase {
    private var folder: String {
        get throws {
            guard let dir = ProcessInfo.processInfo.environment["STORE_MEDIA_DIR"], !dir.isEmpty else { throw XCTSkip("store media only (tools/store_media.sh)") }
            return dir
        }
    }

    private func snap(_ name: String, into dir: String) {
        Thread.sleep(forTimeInterval: 1.2)          // let animations settle
        let png = XCUIScreen.main.screenshot().pngRepresentation
        try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name + ".png"))
    }

    private func launchAfterADemoRun(sites: Int) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-reset", "-uitest-seed-profile", "-uitest-fake-submit", "-uitest-demo-run", "-uitest-sites", String(sites)]
        app.launch()
        return app
    }

    private func dismissCarryOn(_ app: XCUIApplication) {
        let notNow = app.alerts.buttons["Not now"]
        if notNow.waitForExistence(timeout: 2) { notNow.tap() }
    }

    func testStoreScreenshots() throws {
        let dir = try folder
        let app = launchAfterADemoRun(sites: 200)
        let done = app.buttons["run-report-done"]
        XCTAssertTrue(done.waitForExistence(timeout: 900), "the demo run finished")
        snap("c-run-report", into: dir)
        done.tap()
        dismissCarryOn(app)
        snap("c-home", into: dir)
        let today = app.buttons["today-continue"]
        if today.waitForExistence(timeout: 5) {
            today.tap()
            snap("c-batch", into: dir)
            app.navigationBars.buttons.firstMatch.tap()
        }
        // Coming back shows what was sent so far ("Welcome back"); it covers the tabs until closed.
        let summary = app.buttons["summary-continue"]
        if summary.waitForExistence(timeout: 3) { snap("c-summary", into: dir); summary.tap() }
        let choose = app.buttons["goal-choose"]
        if app.scrollUntilExists(choose, maxSwipes: 3) {
            choose.tap()
            snap("c-kinds", into: dir)
            let kind = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'kind-'")).firstMatch
            if kind.waitForExistence(timeout: 5) { kind.tap(); snap("c-briefing", into: dir) }
            let go = app.buttons["briefing-go"]
            if go.waitForExistence(timeout: 3) { go.tap() }
        }
        app.tab("Sites", 1).tap()
        snap("c-sites", into: dir)
        app.tab("Email links", 2).tap()
        snap("c-email-tour", into: dir)
        for _ in 0..<6 {
            let next = app.buttons["Next"], gotIt = app.buttons["Got it"]
            if gotIt.waitForExistence(timeout: 1) { gotIt.tap(); break }
            if next.exists { next.tap() }
        }
        snap("c-email-links", into: dir)
        app.tab("Settings", 3).tap()
        snap("c-settings", into: dir)
        let status = app.buttons["auto-activity"]
        if app.scrollUntilExists(status) {
            snap("c-settings-scrolled", into: dir)
            status.tap()
            _ = app.buttons["activity-count-sent"].waitForExistence(timeout: 10)
            snap("c-activity", into: dir)
            let sent = app.buttons["activity-count-sent"]
            if sent.exists { sent.tap(); snap("c-activity-sent", into: dir) }
            app.tab("Settings", 3).tap()
            app.tab("Settings", 3).tap()            // a second tap goes back to the top of the tab
        }
        // Open source and auditable: the repository and what it holds.
        let repo = app.descendants(matching: .any)["about-repo"]
        if app.scrollUntilExists(repo, maxSwipes: 30) {
            for _ in 0..<2 where repo.frame.midY > app.frame.height * 0.45 { app.swipeUp(velocity: .slow) }
            snap("c-open-source", into: dir)
        }
    }

    /// The first screen of a person with a profile: step 1 runs without them, step 2 needs them for one step.
    func testStoreFirstScreen() throws {
        let dir = try folder
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-reset", "-uitest-seed-profile"]
        app.launch()
        dismissCarryOn(app)
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 10))
        // Scrolled past "People search", whose text says "for free" (about those sites, not this app): App Review refuses price words in store images.
        let priced = app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] 'for free'")).firstMatch
        let nextKind = app.staticTexts["Device and location data"].firstMatch
        XCTAssertTrue(nextKind.waitForExistence(timeout: 5))
        let top = app.frame.height * 0.135
        let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.80))
        from.press(forDuration: 0.1, thenDragTo: from.withOffset(CGVector(dx: 0, dy: top - nextKind.frame.minY)), withVelocity: .slow, thenHoldForDuration: 0.5)
        XCTAssertFalse(priced.exists && priced.frame.maxY > app.frame.height * 0.10, "the price word is behind the navigation bar")
        snap("c-first", into: dir)
    }

    /// The app preview: `tools/store_media.sh` records the screen from the moment this test is ready to the moment it ends, then scales it. Run now over a sample of the real catalog with
    /// sending faked, the run's report, today's batch, the sites and the email links.
    func testStorePreview() throws {
        let dir = try folder
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-reset", "-uitest-seed-profile", "-uitest-fake-submit", "-uitest-fake-scan", "-uitest-sites", "60"]
        app.launch()
        dismissCarryOn(app)
        app.tab("Settings", 3).tap()
        let status = app.buttons["auto-activity"]
        XCTAssertTrue(app.scrollUntilExists(status))
        status.tap()
        let run = app.buttons["auto-run-now"]
        XCTAssertTrue(run.waitForExistence(timeout: 10))
        // The script starts recording now and says when it has: the video begins here, with no cutting.
        try? "ready".write(toFile: dir + "/preview-ready.txt", atomically: true, encoding: .utf8)
        let go = Date()
        while !FileManager.default.fileExists(atPath: dir + "/preview-go.txt") && Date().timeIntervalSince(go) < 60 { Thread.sleep(forTimeInterval: 0.2) }
        Thread.sleep(forTimeInterval: 1.5)
        run.tap()
        let done = app.buttons["run-report-done"]
        XCTAssertTrue(done.waitForExistence(timeout: 600))
        Thread.sleep(forTimeInterval: 3)
        done.tap()
        Thread.sleep(forTimeInterval: 2.5)
        app.tab("Queue", 0).tap()
        Thread.sleep(forTimeInterval: 2.5)
        let today = app.buttons["today-continue"]
        if today.waitForExistence(timeout: 3) { today.tap(); Thread.sleep(forTimeInterval: 3); app.navigationBars.buttons.firstMatch.tap() }
        app.tab("Sites", 1).tap()
        Thread.sleep(forTimeInterval: 1.5)
        app.swipeUp(velocity: .slow)
        Thread.sleep(forTimeInterval: 1.5)
        try? "end".write(toFile: dir + "/preview-end.txt", atomically: true, encoding: .utf8)
        Thread.sleep(forTimeInterval: 3)          // still on screen while the recording stops
    }
}
