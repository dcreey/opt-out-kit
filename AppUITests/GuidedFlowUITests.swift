import XCTest

final class SiteViewLayoutUITests: UITestCase {
    private func scrollToBottom(_ app: XCUIApplication) {
        for _ in 0..<8 { app.swipeUp() }
    }

    func testABrokerSiteViewLeadsWithTheGuideAndEndsWithTheSiteLink() {
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-reset", "-uitest-seed-profile"]          // a guide needs a complete profile
        app.launch()
        app.tab("Sites", 1).tap()
        app.searchSites("peopleconnect")
        XCTAssertTrue(app.buttons["task-flow-peopleconnect"].waitForExistence(timeout: 10))
        app.buttons["task-flow-peopleconnect"].tap()
        let guide = app.buttons["guide-me"]
        XCTAssertTrue(guide.waitForExistence(timeout: 5))
        let screen = app.windows.firstMatch.frame
        XCTAssertLessThan(guide.frame.minY, screen.height * 0.4, "the guide is front and center, at the top")
        XCTAssertGreaterThan(guide.frame.width, screen.width * 0.7, "and it is big")
        let a = XCTAttachment(screenshot: app.screenshot()); a.name = "9-site-view-guide-first"; a.lifetime = .keepAlways; add(a)
        scrollToBottom(app)
        let link = app.buttons["site-link"]
        XCTAssertTrue(link.waitForExistence(timeout: 3), "the site link is at the bottom")
        XCTAssertFalse(guide.isHittable, "the guide is far above it")
    }

    func testADirectorySiteViewHasTheSiteLinkAtTheTopAndNotAgainAtTheBottom() {
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-reset", "-uitest-seed-profile"]          // a guide needs a complete profile
        app.launch()
        app.tab("Sites", 1).tap()
        app.searchSites("texascourtrecords")
        let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'task-site-'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5)); row.tap()
        let guide = app.buttons["guide-me"]
        XCTAssertTrue(guide.waitForExistence(timeout: 5))
        XCTAssertLessThan(guide.frame.minY, app.windows.firstMatch.frame.height * 0.5)
        let link = app.buttons["site-link"]
        XCTAssertTrue(link.waitForExistence(timeout: 3), "the site link is in the status block at the top")
        XCTAssertLessThan(link.frame.minY, app.windows.firstMatch.frame.height * 0.5)
        XCTAssertEqual(app.buttons.matching(identifier: "site-link").count, 1, "one link, not a second one at the bottom")
    }

    func testTheGuideOpensFromTheSiteView() {
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-reset", "-uitest-seed-profile"]          // a guide needs a complete profile
        app.launch()
        app.tab("Sites", 1).tap()
        app.searchSites("peopleconnect")
        app.buttons["task-flow-peopleconnect"].tap()
        app.buttons["guide-me"].tap()
        XCTAssertTrue(app.staticTexts["guided-progress"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["guided-more"].exists, "the guide's menu is on top")
    }

    /// Fill the form again in the guided steps, on the same page, once a form is there that the first look did not see: one built 20 seconds in (`lateform`)
    /// and one I bring up myself (`revealform`).
    func testFillAgainFillsAFormThatAppearedLaterOrThatIBroughtUpMyself() throws {
        let server = try FixtureBrokers.start()
        for site in ["lateform", "revealform"] {
            let app = XCUIApplication()
            app.launchArguments = ["-uitest-reset", "-uitest-seed-profile"] + server.launchArguments
            app.launch()
            if app.buttons["summary-continue"].waitForExistence(timeout: 3) { app.buttons["summary-continue"].tap() }
            app.tab("Sites", 1).tap()
            app.searchSites(site)
            let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'task-site-'")).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 10), "\(site): the fixture site is listed"); row.tap()
            let guide = app.buttons["guide-me"]
            XCTAssertTrue(guide.waitForExistence(timeout: 10), "\(site): its page offers the guide"); guide.tap()
            XCTAssertTrue(app.webViews.staticTexts["Privacy requests"].waitForExistence(timeout: 30), "\(site): the page is open in the guide: \(app.debugDescription)")
            fillAgainFindsTheForm(app, site: site, menu: "guided-more", again: "guided-fill-again")
            XCTAssertTrue(server.sentSites.isEmpty, "\(site): Fill again never sends")
            app.terminate()
        }
    }

    /// Fill the form again in the guided steps reads the page the way opening a site does (2026-12-03): I went on to another page myself, its form shows only
    /// after "Delete my data", and Fill again presses it and fills the form. The site has a known form, whose boxes are not on this page.
    func testFillAgainOnAPageIWentToFindsAndFillsItsFormLikeOpeningTheSite() throws {
        let server = try FixtureBrokers.start()
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-reset", "-uitest-seed-profile"] + server.launchArguments
        app.launch()
        if app.buttons["summary-continue"].waitForExistence(timeout: 3) { app.buttons["summary-continue"].tap() }
        app.tab("Sites", 1).tap()
        app.searchSites("movedform")
        let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'task-site-'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10), "the fixture site is listed"); row.tap()
        let guide = app.buttons["guide-me"]
        XCTAssertTrue(guide.waitForExistence(timeout: 10), "its page offers the guide"); guide.tap()
        let next = app.webViews.links["Next page"]
        XCTAssertTrue(next.waitForExistence(timeout: 30), "the opt-out page, with no form, is open in the guide: \(app.debugDescription)")
        next.tap()
        XCTAssertTrue(app.webViews.staticTexts["Your privacy choices"].waitForExistence(timeout: 10), "I am on the next page")
        app.buttons["guided-more"].tap()
        let again = app.buttons["guided-fill-again"]
        XCTAssertTrue(again.waitForExistence(timeout: 5), "Fill the form again is in the menu")
        again.tap()
        let name = app.webViews.textFields.firstMatch
        XCTAssertTrue(name.waitForExistence(timeout: 20), "the form behind Delete my data is open: \(app.debugDescription)")
        let filled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value CONTAINS 'Pat'"), object: name)
        XCTAssertEqual(XCTWaiter.wait(for: [filled], timeout: 20), .completed, "my name is filled in: \(String(describing: name.value))")
        XCTAssertTrue(server.sentSites.isEmpty, "Fill again never sends")
    }
}
