import XCTest

/// The Solve-and-send screen on fixture brokers that hold for the person (a page with no form, a page that is down): the real engine and web view, nothing
/// faked. docs/TESTING.md, "End-to-end tests against fixture pages".
final class SolveAndSendUITests: UITestCase {
    private var server: FixtureBrokers!

    override func setUpWithError() throws {
        continueAfterFailure = false
        server = try FixtureBrokers.start()
    }

    /// Launch arguments for Solve and send on two sites that hold for the person, so nothing is sent while the screen is looked at.
    private func holding(_ extra: [String] = []) -> [String] {
        ["-uitest-reset", "-uitest-seed-profile"] + server.launchArguments + ["-semi-domains", "noform-1.fixture.test,down-1.fixture.test"] + extra
    }

    func testPreviousSiteReopensTheEarlierSiteAndNextSiteBringsYouForwardAgain() {
        let app = XCUIApplication()
        app.launchArguments = holding()
        app.launch()
        let label = app.staticTexts["assisted-site"]
        XCTAssertTrue(label.waitForExistence(timeout: 20), "the Solve-and-send screen opened")
        let first = label.label

        // "Send it for me" is on by default and can be turned off for the session.
        let box = app.buttons["auto-submit-toggle"]
        XCTAssertTrue(box.waitForExistence(timeout: 10))
        XCTAssertEqual(box.value as? String, "on")
        // Sets the switch: taps only while it still shows the other value, and waits for each tap to take (on GitHub's slower simulator a tap landing while
        // the pill re-lays out its new label can be lost). A switch that ignored taps would still fail after three.
        func set(_ v: String) -> Bool {
            for _ in 0..<3 where (box.value as? String) != v {
                box.tap()
                if XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", v), object: box)], timeout: 4) == .completed { break }
            }
            return (box.value as? String) == v
        }
        XCTAssertTrue(set("off"), "Send it for me turns off")
        XCTAssertTrue(set("on"), "and on again")

        // The first site has nothing before it.
        app.buttons["assisted-more"].tap()
        XCTAssertTrue(app.buttons["assisted-skip"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["assisted-back"].exists, "no Previous site on the first site")
        app.buttons["assisted-skip"].tap()

        expectation(for: NSPredicate(format: "label != %@", first), evaluatedWith: label)
        waitForExpectations(timeout: 20)
        let second = label.label

        app.buttons["assisted-more"].tap()
        let back = app.buttons["assisted-back"]
        XCTAssertTrue(back.waitForExistence(timeout: 5), "Previous site is in the menu from the second site on")
        back.tap()

        expectation(for: NSPredicate(format: "label == %@", first), evaluatedWith: label)
        waitForExpectations(timeout: 20)
        let words = app.staticTexts["assisted-instruction"]
        XCTAssertTrue(words.waitForExistence(timeout: 10))
        // The earlier site's page loads again first; once it is up the app says it will not send anything for a site visited again.
        expectation(for: NSPredicate(format: "label CONTAINS 'back on this site'"), evaluatedWith: words); waitForExpectations(timeout: 30)
        let next = app.buttons["assisted-next"]
        XCTAssertTrue(next.waitForExistence(timeout: 5))
        next.tap()
        expectation(for: NSPredicate(format: "label == %@", second), evaluatedWith: label)
        waitForExpectations(timeout: 20)
    }

    func testMyDataIsInTheMenuAndOffersEachDetailToCopy() {
        let app = XCUIApplication()
        app.launchArguments = holding()
        app.launch()
        XCTAssertTrue(app.staticTexts["assisted-site"].waitForExistence(timeout: 20))
        app.buttons["assisted-more"].tap()
        let myData = app.buttons["assisted-my-data"]
        XCTAssertTrue(myData.waitForExistence(timeout: 5), "My data is in the … menu")
        XCTAssertTrue(app.buttons["assisted-open-browser"].exists, "the page's items are listed even while it loads, so the menu never changes shape under a tap")
        myData.tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS '@'")).firstMatch.waitForExistence(timeout: 5), "the person's email is listed to copy")
        XCTAssertTrue(app.buttons["assisted-maid"].exists, "the advertising ID (MAID) is offered too")
    }

    /// 2026-12-03: a page showed "send an email to support@cinqdi.com", an address we had not found. The person types it and gets the same prepared message.
    func testIEmailAnAddressIFoundOnThePageAndTheSiteIsDone() {
        let app = XCUIApplication()
        app.launchArguments = holding()
        app.launch()
        let site = app.staticTexts["assisted-site"]
        XCTAssertTrue(site.waitForExistence(timeout: 20))
        let first = site.label
        app.buttons["assisted-more"].tap()
        let item = app.buttons["assisted-email-address"]
        XCTAssertTrue(item.waitForExistence(timeout: 5), "the menu offers an address I found")
        item.tap()
        let ask = app.alerts["Email an address I found"]
        XCTAssertTrue(ask.waitForExistence(timeout: 5), "I am asked for the address: \(app.debugDescription)")
        let box = ask.textFields.firstMatch
        box.tap(); box.typeText("support@noform-1.fixture.test")
        ask.buttons.matching(identifier: "Write the email").firstMatch.tap()
        // The simulator has no Mail account, so the message opens as a mail link and the app asks whether I sent it.
        let asked = app.alerts["Did you send it?"]
        XCTAssertTrue(asked.waitForExistence(timeout: 10), "the message was handed to a mail app: \(app.debugDescription)")
        asked.buttons["Yes, I sent it"].tap()
        let moved = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label != %@", first), object: site)
        XCTAssertEqual(XCTWaiter.wait(for: [moved], timeout: 15), .completed, "the site counts as done and the next one is open")
        XCTAssertTrue(server.sentSites.isEmpty, "no form was sent: the email was the request")
    }

    /// Fill the form again reads the page the way opening the site does (2026-12-03): I went on to another page myself, its form appears only after a "Delete my
    /// data" button, and Fill again finds and fills it. Before, it only glanced at the page as it stood, so it filled nothing.
    func testFillAgainOnAPageIWentToFindsAndFillsItsFormLikeOpeningTheSite() {
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-reset", "-uitest-seed-profile"] + server.launchArguments + ["-semi-domains", "movedform-1.fixture.test", "-assisted-no-send"]
        app.launch()
        XCTAssertTrue(app.staticTexts["assisted-site"].waitForExistence(timeout: 20))
        let next = app.webViews.links["Next page"]
        XCTAssertTrue(next.waitForExistence(timeout: 20), "the opt-out page, with no form, is held for me: \(app.debugDescription)")
        next.tap()
        XCTAssertTrue(app.webViews.staticTexts["Your privacy choices"].waitForExistence(timeout: 10), "I am on the next page")
        app.buttons["assisted-more"].tap()
        let again = app.buttons["assisted-fill-again"]
        XCTAssertTrue(again.waitForExistence(timeout: 5), "Fill the form again is in the menu")
        again.tap()
        let name = app.webViews.textFields.firstMatch
        XCTAssertTrue(name.waitForExistence(timeout: 20), "the form behind Delete my data is open: \(app.debugDescription)")
        let filled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value CONTAINS 'Pat'"), object: name)
        XCTAssertEqual(XCTWaiter.wait(for: [filled], timeout: 20), .completed, "my name is filled in: \(String(describing: name.value))")
    }

    /// Fill the form again on the same page, once a form is there that the app's first look did not see: one the page builds 20 seconds after it opened
    /// (`lateform`), and one I bring up myself with a button the app never presses (`revealform`). Fill again finds and fills it.
    func testFillAgainFillsAFormThatAppearedLaterOrThatIBroughtUpMyself() {
        for site in ["lateform", "revealform"] {
            let app = XCUIApplication()
            app.launchArguments = ["-uitest-reset", "-uitest-seed-profile"] + server.launchArguments + ["-semi-domains", "\(site)-1.fixture.test", "-assisted-no-send"]
            app.launch()
            XCTAssertTrue(app.staticTexts["assisted-site"].waitForExistence(timeout: 20))
            XCTAssertTrue(app.webViews.staticTexts["Privacy requests"].waitForExistence(timeout: 30), "\(site): the page, with no form yet, is held for me: \(app.debugDescription)")
            fillAgainFindsTheForm(app, site: site, menu: "assisted-more", again: "assisted-fill-again")
            XCTAssertTrue(server.sentSites.isEmpty, "\(site): nothing is sent")
            app.terminate()
        }
    }

    /// A page still loading after the app's 15 s that already shows its text, and holds no form, is shown to me as it is with Next site and Skip (2026-12-03:
    /// "a lot of loading and then stopping and moving on"). Before, it was skipped as "would not load".
    func testASlowPageWithNoFormIsShownToMeAsItIsNotSkipped() {
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-reset", "-uitest-seed-profile"] + server.launchArguments + ["-semi-domains", "slowload-1.fixture.test"]
        app.launch()
        XCTAssertTrue(app.staticTexts["assisted-site"].waitForExistence(timeout: 20))
        let text = app.webViews.staticTexts["Opt out of fx_slowload_1"]
        XCTAssertTrue(text.waitForExistence(timeout: 90), "the page is shown as it is: \(app.debugDescription)")
        XCTAssertTrue(app.buttons["assisted-next"].exists, "I can move on with Next site")
        app.buttons["assisted-more"].tap()
        XCTAssertTrue(app.buttons["assisted-skip"].waitForExistence(timeout: 5), "and skip it from the menu")
        XCTAssertTrue(server.sentSites.isEmpty, "nothing is sent")
    }

    /// A site that answers "403 Forbidden" (targetsmart.com, 2026-12-03) is not a page to work on: it is not shown as one with no form, and the run says the
    /// site refused this phone.
    func testASiteThatRefusesThePhoneIsNotShownAndSaysWhy() {
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-reset", "-uitest-seed-profile"] + server.launchArguments + ["-semi-domains", "refused-1.fixture.test"]
        app.launch()
        XCTAssertTrue(app.staticTexts["assisted-summary"].waitForExistence(timeout: 90), "the run ends without holding the page: \(app.debugDescription)")
        XCTAssertFalse(app.webViews.staticTexts["Access denied"].exists, "the refusal page is not shown to me")
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "would not show its page")).firstMatch.exists, "the reason is the site refusing this phone")
        XCTAssertTrue(server.sentSites.isEmpty, "nothing is sent")
    }

    /// I press the page's own Send and nothing comes of it (MissionWired's HubSpot form, 2026-12-03). The app says so; and when the page shows an error far
    /// above the button, the app says what it is. The guide opens to say it even when I rolled it up.
    func testWhenMyPressOnThePagesButtonComesToNothingTheAppSaysWhatTheErrorIsOrThatNothingHappened() {
        for (site, words) in [("silentsend", "Nothing happened when you pressed"), ("errorabove", "Please enter a valid email address.")] {
            let app = XCUIApplication()
            app.launchArguments = ["-uitest-reset", "-uitest-seed-profile"] + server.launchArguments + ["-semi-domains", "\(site)-1.fixture.test"]
            app.launch()
            let submit = app.webViews.buttons["Submit request"]
            XCTAssertTrue(submit.waitForExistence(timeout: 60), "\(site): the form is on screen: \(app.debugDescription)")
            // The app pressed Send itself and saw nothing come of it; then I press it.
            XCTAssertTrue(app.buttons["assisted-mark-done"].waitForExistence(timeout: 60), "\(site): the app's own send ended: \(app.debugDescription)")
            let collapse = app.buttons["guide-collapse"]
            if collapse.waitForExistence(timeout: 5) { collapse.tap() }
            var taps = 0
            while taps < 3, !submit.isHittable { app.swipeUp(); taps += 1 }
            submit.tap()
            let notice = app.staticTexts.matching(identifier: "assisted-notice").firstMatch
            let said = NSPredicate(format: "label CONTAINS %@", words)
            let seen = XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: said, object: notice)], timeout: 40) == .completed
            XCTAssertTrue(seen, "\(site): the app says \"\(words)\": \(app.debugDescription)")
            XCTAssertTrue(server.sentSites.isEmpty, "\(site): nothing reached the site")
            app.terminate()
        }
    }

    func testAConfirmationNobodyPressedAnythingForAsksWasThisSent() {
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-reset", "-uitest-seed-profile"] + server.launchArguments + ["-semi-domains", "selfconfirm-1.fixture.test"]
        app.launch()
        // The page says "Your request has been received" by itself, though I pressed nothing: the app asks rather than assuming.
        let alert = app.alerts["Was this sent?"]
        XCTAssertTrue(alert.waitForExistence(timeout: 60), "the question is on screen")
        XCTAssertTrue(server.sentSites.isEmpty, "nothing was sent: the page only said so")
        XCTAssertTrue(alert.buttons["Yes, it was sent"].exists)
        XCTAssertTrue(alert.buttons["No, stay on this page"].exists)
        alert.buttons["No, stay on this page"].tap()
        XCTAssertFalse(alert.waitForExistence(timeout: 2), "answering closes it")
        XCTAssertFalse(app.buttons["finish-done"].exists, "No means it is not counted as sent or done")
    }

    func testTheFirstGuidedFlowOpensWithAWalkthroughThatCanBePagedThroughOrSkipped() {
        let args = holding(["-show-guided-intro"])
        let app = XCUIApplication()
        app.launchArguments = args
        app.launch()
        XCTAssertTrue(app.staticTexts["This is a guided site"].waitForExistence(timeout: 20), "the walkthrough opens before the first site")
        for _ in 0..<4 { app.buttons["guided-intro-next"].tap() }
        XCTAssertTrue(app.staticTexts["Emails after you send"].waitForExistence(timeout: 5), "the last page explains the email follow-ups")
        app.buttons["guided-intro-done"].tap()
        XCTAssertTrue(app.staticTexts["assisted-site"].waitForExistence(timeout: 20), "the flow starts once the walkthrough closes")

        let again = XCUIApplication()
        again.launchArguments = args
        again.launch()
        XCTAssertTrue(again.buttons["guided-intro-skip"].waitForExistence(timeout: 20), "it can be skipped")
        again.buttons["guided-intro-skip"].tap()
        XCTAssertTrue(again.staticTexts["assisted-site"].waitForExistence(timeout: 20))
    }

    func testTheGuidedWalkthroughIsReplayedFromAbout() {
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-reset", "-uitest-seed-profile"]
        app.launch()
        app.tab("Settings", 3).tap()
        let replay = app.buttons["show-guided-intro"]
        XCTAssertTrue(replay.waitForExistence(timeout: 10))
        replay.tap()
        XCTAssertTrue(app.staticTexts["This is a guided site"].waitForExistence(timeout: 5))
        app.buttons["guided-intro-skip"].tap()
        XCTAssertTrue(app.buttons["show-guided-intro"].waitForExistence(timeout: 5), "back on About")
    }
}

/// Brings the form up (`revealform`: I tap its button; `lateform`: it builds itself 20 seconds in), then taps Fill the form again and checks my name went in.
/// Shared by Solve and send and the guided steps.
func fillAgainFindsTheForm(_ app: XCUIApplication, site: String, menu: String, again: String, file: StaticString = #filePath, line: UInt = #line) {
    if site == "revealform" {
        let reveal = app.webViews.buttons["I would like to make a request"]
        XCTAssertTrue(reveal.waitForExistence(timeout: 20), "\(site): the page's own button is there", file: file, line: line)
        reveal.tap()
    }
    let name = app.webViews.textFields.firstMatch
    XCTAssertTrue(name.waitForExistence(timeout: 40), "\(site): the form is on the page: \(app.debugDescription)", file: file, line: line)
    XCTAssertFalse((name.value as? String ?? "").contains("Pat"), "\(site): nothing filled it before I asked", file: file, line: line)
    app.buttons[menu].tap()
    let button = app.buttons[again]
    XCTAssertTrue(button.waitForExistence(timeout: 5), "\(site): Fill the form again is in the menu", file: file, line: line)
    button.tap()
    let filled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value CONTAINS 'Pat'"), object: name)
    XCTAssertEqual(XCTWaiter.wait(for: [filled], timeout: 20), .completed, "\(site): my name is filled in: \(String(describing: name.value))", file: file, line: line)
}
