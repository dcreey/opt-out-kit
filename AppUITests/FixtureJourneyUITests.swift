import XCTest

/// Journeys that run the real engine against broker fixture pages served by the test itself (`FixtureServer`): nothing in the app is faked, so what the
/// screen says is what really happened on a page. docs/TESTING.md, "End-to-end tests against fixture pages"; the list of journeys is docs/JOURNEYS.md.
final class FixtureJourneyUITests: UITestCase {
    private var server: FixtureBrokers!

    /// The fixture brokers whose pages the app completes by itself: plain forms, request-type tiles, a choice that reveals the form, a cookie banner over the
    /// form, a form in a frame, and one that promises an email. Left for the person: a Cloudflare box, an "I'm not a robot" box, an emailed code, a page with no form and a page that is down.
    /// The sites the broad Run now covers (not the slow ones, which have a test of their own).
    static let runNowDomains = ["plain-1", "plain-2", "plain-3", "tiles-1", "reveal-1", "cookie-1", "iframe-1", "emaillink-1", "turnstile-1", "robot-1", "noform-1", "down-1", "code-1"].map { $0 + ".fixture.test" }.joined(separator: ",")

    static let sendable: Set<String> = ["fx_plain_1", "fx_plain_2", "fx_plain_3", "fx_tiles_1", "fx_reveal_1", "fx_cookie_1", "fx_iframe_1", "fx_emaillink_1"]

    override func setUpWithError() throws {
        continueAfterFailure = false
        server = try FixtureBrokers.start()
    }

    /// As a user I want to press Run now and have my request sent to every broker whose page can be completed without me, in whatever way its page is built:
    /// the form is filled with my name and email, sent, and the app says so; the brokers that need me are left alone.
    func testRunNowFillsAndSendsTheFormOnEachBrokerPage() {
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-reset", "-only-domains", Self.runNowDomains] + server.launchArguments
        app.launch()
        app.openProfileEditor()
        app.fillRequiredProfile()
        app.buttons["editor-done"].tap()
        app.tab("Settings", 3).tap()
        var scrolls = 0
        while !app.buttons["auto-activity"].isHittable && scrolls < 8 { app.swipeUp(); scrolls += 1 }
        app.buttons["auto-activity"].tap()
        XCTAssertTrue(app.buttons["auto-run-now"].waitForExistence(timeout: 5))
        app.buttons["auto-run-now"].tap()
        let done = app.buttons["run-report-done"]
        XCTAssertTrue(done.waitForExistence(timeout: 240), "the run finished and reported")
        done.tap()

        let a = XCTAttachment(screenshot: app.screenshot()); a.lifetime = .keepAlways; add(a)
        let sent = server.requests.filter { $0.path == "send" }
        XCTAssertEqual(Set(sent.map(\.site)), Self.sendable, "every broker whose page the app can complete was sent, and no other: \(server.requests)")
        XCTAssertEqual(sent.count, Self.sendable.count, "each was sent once")
        for request in sent {
            XCTAssertTrue(request.fields["email"]?.contains("@") == true, "\(request.site) was sent an email: \(request.fields)")
            XCTAssertFalse(request.fields["name"]?.isEmpty ?? true, "\(request.site) was sent a name: \(request.fields)")
        }
        let count = app.buttons["activity-count-sent"]
        XCTAssertTrue(count.waitForExistence(timeout: 5))
        let start = Date()
        while !count.label.hasPrefix("\(Self.sendable.count)") && Date().timeIntervalSince(start) < 15 { Thread.sleep(forTimeInterval: 1) }
        XCTAssertTrue(count.label.hasPrefix("\(Self.sendable.count)"), "the page counts the sites that were sent: \(count.label)")
    }

    /// As a user I want the app to fill each form for me and send it, and when a site shows a check, to wait for me to clear it first (Solve and send): the
    /// first broker has none and is sent at once; the second shows a Cloudflare box that only I can tap, and is sent when I have.
    func testSolveAndSendFillsTheFormWaitsForMyCheckThenSendsAndMovesOn() {
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-reset", "-uitest-seed-profile"] + server.launchArguments + ["-semi-domains", "plain-1.fixture.test,turnstile-1.fixture.test"]
        app.launch()
        XCTAssertTrue(app.staticTexts["assisted-site"].waitForExistence(timeout: 30), "the Solve-and-send screen opened")

        // After each send the app asks whether it is completely done (some brokers email a link afterwards); I say yes, and it moves to the next broker.
        let done = app.buttons.matching(identifier: "finish-done").firstMatch          // the alert lists its buttons twice
        XCTAssertTrue(done.waitForExistence(timeout: 60), "the first broker was filled and sent, and the app asks whether it is completely done: \(server.requests)")
        XCTAssertEqual(server.sentSites, ["fx_plain_1"], "the form with no check was sent")
        done.tap()

        let verify = app.webViews.buttons["Verify you are human"]
        XCTAssertTrue(verify.waitForExistence(timeout: 60), "the second broker's page shows its check")
        XCTAssertEqual(server.sentSites, ["fx_plain_1"], "nothing more is sent while the check is waiting for me: \(server.requests)")
        // The page is still being filled and laid out when it first shows, so a tap can land beside the box: tap again until the page says it took.
        var taps = 0
        while !app.webViews.buttons["Verified"].exists && taps < 8 {
            if verify.isHittable { verify.tap() }
            _ = app.webViews.buttons["Verified"].waitForExistence(timeout: 3)
            taps += 1
        }
        XCTAssertTrue(app.webViews.buttons["Verified"].exists || done.exists, "the page took my tap on its check")
        XCTAssertTrue(done.waitForExistence(timeout: 60), "the form was sent once I cleared the check, and the app asks again: \(server.requests)")
        XCTAssertEqual(server.sentSites, ["fx_plain_1", "fx_turnstile_1"])
        done.tap()
        for request in server.requests.filter({ $0.path == "send" }) {
            XCTAssertTrue(request.fields["email"]?.contains("@") == true && request.fields["name"]?.isEmpty == false, "\(request.site) got my name and email: \(request.fields)")
        }
        XCTAssertEqual(server.requests.filter { $0.site == "fx_turnstile_1" && $0.fields["cf-turnstile-response"] == "token" }.count, 1, "the broker got the check's token")
    }

    /// As a user I want a site I opened from today's list to stay open while I send it: sending moves it down the list, and the page opened from its row
    /// was rebuilt as the next site, closing Opt out under me (2026-12-01).
    func testASiteOpenedFromTodaysListStaysOpenWhileISendIt() {
        let app = openTodaysList()
        // A site in the middle of the list: once sent it moves down to the finished ones, and the next site takes its row.
        let domain = "cookie-1.fixture.test"
        let row = app.buttons["queue-site-\(domain)"]
        XCTAssertTrue(app.scrollUntilExists(row), "the site is in today's list")
        row.tap()
        let optOut = app.buttons["Opt out"]
        XCTAssertTrue(app.scrollUntilExists(optOut), "its page offers Opt out")
        optOut.tap()
        let done = app.buttons.matching(identifier: "finish-done").firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 90), "Opt out is still open after the send and asks whether it is completely done: \(server.requests)")
        XCTAssertEqual(server.sentSites, ["fx_cookie_1"])
        done.tap()
        let after = XCTAttachment(screenshot: app.screenshot()); after.name = "after-send"; after.lifetime = .keepAlways; add(after)
        let finished = app.buttons["Done"].firstMatch
        if finished.waitForExistence(timeout: 10) { finished.tap() }
        XCTAssertTrue(app.navigationBars[domain].waitForExistence(timeout: 10),
                      "back on the same site's page, not the next site's: \(app.debugDescription)")
    }

    /// As a user I want Solve and send, started from today's list, to stay open when I skip a site: the skip takes the site out of the list and the next site
    /// takes its place under the open flow (2026-12-01: "it took me out of it to the details of the following site").
    func testSkippingASiteInTodaysSolveAndSendKeepsItOpenOnTheNextSite() {
        // Auto-send off: otherwise the first site can be filled and sent, and "Is it completely done?" cover the menu, before the test opens it (GitHub, 2026-12-06).
        let app = openTodaysList(["-uitest-auto-send-off"])
        let start = app.buttons["verify-start"]
        XCTAssertTrue(start.waitForExistence(timeout: 10))
        start.tap()
        let label = app.staticTexts["assisted-site"]
        XCTAssertTrue(label.waitForExistence(timeout: 30), "Solve and send opened")
        let first = label.label
        app.buttons["assisted-more"].tap()
        let skip = app.buttons["assisted-skip"]
        XCTAssertTrue(skip.waitForExistence(timeout: 5))
        skip.tap()
        // The skip takes the site out of today's list and the next site of the kind takes its place, under the open flow.
        let moved = NSPredicate { _, _ in label.exists && label.label != first }
        let next = expectation(for: moved, evaluatedWith: nil)
        let result = XCTWaiter().wait(for: [next], timeout: 30)
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "after-skip"; shot.lifetime = .keepAlways; add(shot)
        XCTAssertEqual(result, .completed, "Solve and send stays open and moves to the next site: \(app.debugDescription)")
        Thread.sleep(forTimeInterval: 5)
        XCTAssertTrue(label.exists, "and is still open a moment later: \(app.debugDescription)")
    }

    /// As a user I want to finish a batch, take another of a different kind and send it without being thrown out: each site was in my queue only because an
    /// automatic try met a check, so sending it makes it automatic again. It left today's batch, the batch filled up with other sites, and the flow closed onto
    /// another site's page (2026-12-01: "Today: People search 2 / 3", and "it took me out of it to the details of the following site in the next batch").
    func testFinishingABatchAndTakingAnotherOfOneSiteKeepsMeInTheFlow() {
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-reset", "-uitest-seed-profile", "-uitest-seed-challenged", "plain-4.fixture.test,plain-5.fixture.test,plain-6.fixture.test"]
            + server.launchArguments
        app.launch()
        if app.buttons["summary-continue"].waitForExistence(timeout: 3) { app.buttons["summary-continue"].tap() }
        let change = app.buttons["goal-choose"]
        if !app.buttons["kind-people_search"].exists, app.scrollUntilExists(change) { change.tap() }
        let people = app.buttons["kind-people_search"]
        XCTAssertTrue(people.waitForExistence(timeout: 5) || app.scrollUntilExists(people), "people search is offered: \(app.debugDescription)")
        people.tap()
        sendTodaysBatch(app, expecting: ["fx_plain_4", "fx_plain_5"])
        // The day's "Welcome back" summary opens once there is something to sum up, here after the first sends; it is not what this journey is about.
        if app.buttons["summary-continue"].waitForExistence(timeout: 3) { app.buttons["summary-continue"].tap() }
        let more = app.buttons["goal-more"]
        XCTAssertTrue(app.scrollUntilExists(more), "the batch is finished and I can take another: \(app.debugDescription)")
        let finishedShot = XCTAttachment(screenshot: app.screenshot()); finishedShot.name = "batch-finished"; finishedShot.lifetime = .keepAlways; add(finishedShot)
        more.tap()
        let arrests = app.buttons["kind-arrests"]
        XCTAssertTrue(arrests.waitForExistence(timeout: 5), "arrest records are offered for the next batch")
        arrests.tap()
        closeBriefing(app)
        // The card is about the new batch: its kind and its own count, not "Today: People search" with both batches counted (2026-12-03).
        XCTAssertTrue(app.staticTexts["Today: Arrest and court records"].waitForExistence(timeout: 5), "the card names the new batch: \(app.debugDescription)")
        XCTAssertFalse(app.staticTexts["Today: People search"].exists, "the card no longer names the first batch")
        sendTodaysBatch(app, expecting: ["fx_plain_4", "fx_plain_5", "fx_plain_6"])
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "second-batch-finished"; shot.lifetime = .keepAlways; add(shot)
        XCTAssertTrue(app.buttons["goal-more"].waitForExistence(timeout: 10), "both batches are finished: \(app.debugDescription)")
    }

    /// The kind's briefing opens a moment after a kind is chosen; its "Let's go" is at the end of a list that loads as it scrolls.
    private func closeBriefing(_ app: XCUIApplication) {
        let sheet = app.navigationBars["Today's briefing"]
        guard sheet.waitForExistence(timeout: 5) else { return }
        let go = app.buttons["briefing-go"]
        var swipes = 0
        while !go.isHittable && swipes < 8 { app.swipeUp(); swipes += 1 }
        go.tap()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5), "the briefing closed")
    }

    /// Start today's batch from the Queue tab, send each site and say it is completely done, and come back to the Queue tab.
    private func sendTodaysBatch(_ app: XCUIApplication, expecting sent: [String]) {
        let start = app.buttons["today-continue"]
        XCTAssertTrue(app.scrollUntilExists(start), "today's batch is offered: \(app.debugDescription)")
        closeBriefing(app)
        start.tap()
        let go = app.buttons["verify-start"]
        XCTAssertTrue(go.waitForExistence(timeout: 10), "the batch's list opened: \(app.debugDescription)")
        go.tap()
        XCTAssertTrue(app.staticTexts["assisted-site"].waitForExistence(timeout: 30), "Solve and send opened")
        let done = app.buttons.matching(identifier: "finish-done").firstMatch
        for n in 1...(sent.count) {
            if server.sentSites == sent { break }
            XCTAssertTrue(done.waitForExistence(timeout: 60), "site \(n) was sent and the app asks whether it is completely done: \(server.requests) \(app.debugDescription)")
            done.tap()
        }
        XCTAssertTrue(server.waitForSent(timeout: 30) { $0 == sent }, "\(server.requests)")
        let summary = app.buttons["Done"].firstMatch
        XCTAssertTrue(summary.waitForExistence(timeout: 30), "Solve and send stays open and ends with its summary: \(app.debugDescription)")
        XCTAssertTrue(app.staticTexts["assisted-site"].exists || summary.exists)
        summary.tap()
        XCTAssertTrue(app.buttons["verify-start"].waitForExistence(timeout: 10), "back on the batch's list, not on another site's page: \(app.debugDescription)")
        app.navigationBars.buttons.firstMatch.tap()
    }

    /// The Queue tab's "Tap to verify" list of today's batch, for the seeded profile.
    private func openTodaysList(_ extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-reset", "-uitest-seed-profile"] + server.launchArguments + extra
        app.launch()
        if app.buttons["summary-continue"].waitForExistence(timeout: 3) { app.buttons["summary-continue"].tap() }
        let kind = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'kind-'")).firstMatch
        if kind.waitForExistence(timeout: 5) {
            kind.tap()
            let go = app.buttons["briefing-go"]
            if go.waitForExistence(timeout: 5) { go.tap() }
        }
        let start = app.buttons["today-continue"]
        XCTAssertTrue(app.scrollUntilExists(start), "today's batch is offered")
        start.tap()
        return app
    }

    private func solveAndSend(_ domain: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-reset", "-uitest-seed-profile"] + server.launchArguments + ["-semi-domains", "\(domain).fixture.test"]
        app.launch()
        XCTAssertTrue(app.staticTexts["assisted-site"].waitForExistence(timeout: 30), "the Solve-and-send screen opened")
        return app
    }

    /// As a user I want a site that asks "I'm not a robot" to wait for me: my details are filled in, I tick the box, and it is sent.
    func testSolveAndSendWaitsForTheNotARobotBoxAndSendsWhenITickIt() {
        let app = solveAndSend("robot-1")
        let box = app.webViews.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] 'not a robot'")).firstMatch
        XCTAssertTrue(box.waitForExistence(timeout: 30), "the page shows its box")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Solve the check'")).firstMatch.waitForExistence(timeout: 30), "the app says it is waiting for my check")
        XCTAssertTrue(server.sentSites.isEmpty, "nothing is sent while the box is unticked: \(server.requests)")
        var taps = 0
        let f = box.frame          // read once: after the tick the label reads "Verified" and no element matches "not a robot" any more
        while server.sentSites.isEmpty && taps < 8 {
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: f.minX + 24, dy: f.midY)).tap()          // the tick box at the left of its label
            Thread.sleep(forTimeInterval: 3); taps += 1
        }
        XCTAssertEqual(server.sentSites, ["fx_robot_1"], "the form was sent once I ticked the box: \(server.requests)")
        XCTAssertEqual(server.requests.last?.fields["human"], "yes", "the broker saw the box ticked")
        XCTAssertTrue(app.buttons.matching(identifier: "finish-done").firstMatch.waitForExistence(timeout: 30), "the app asks whether it is completely done")
    }

    /// As a user I want what I typed to stay: the app fills the form and waits for my check; I change the name it typed; and when I clear the check the form is sent with
    /// my name, not the app's (a refill never undoes the person's edit).
    func testAWordIChangeInTheFormIsNotUndoneWhenTheAppFillsAgainAndSends() {
        let app = solveAndSend("turnstile-1")
        let name = app.webViews.textFields["Full name"]
        XCTAssertTrue(name.waitForExistence(timeout: 40), "the page shows the name box")
        let filled = NSPredicate(format: "value == 'Pat Example'")
        expectation(for: filled, evaluatedWith: name); waitForExpectations(timeout: 40)
        name.tap()
        name.typeTextChecked("Patricia Edited ")          // typed where the cursor was put, before the app's words
        if app.buttons["keyboard-hide"].exists { app.buttons["keyboard-hide"].tap() }
        Thread.sleep(forTimeInterval: 6)          // the app watches the page and may fill again: it must leave my words
        let verify = app.webViews.buttons["Verify you are human"]
        XCTAssertTrue(verify.waitForExistence(timeout: 30), "the check is waiting for me")
        var taps = 0
        while server.sentSites.isEmpty && taps < 8 {
            if verify.isHittable { verify.tap() }
            Thread.sleep(forTimeInterval: 3); taps += 1
        }
        XCTAssertTrue(server.waitForSent(timeout: 60) { $0.contains("fx_turnstile_1") }, "the form was sent: \(server.requests)")
        XCTAssertEqual(server.requests.last { $0.site == "fx_turnstile_1" }?.fields["name"], "Patricia Edited Pat Example", "my words were kept, and the app did not type its own over them")
    }

    /// As a user I want a site whose confirmation says it will email me a link to be told so: the app sees the promise in the page, does not ask, and lists the
    /// site as sent with the email still to confirm.
    func testSolveAndSendSeesThatASitePromisesAnEmailAndListsItForTheFollowUp() {
        let app = solveAndSend("emaillink-1")
        let row = app.staticTexts["Sent; confirm the email they sent you"]
        XCTAssertTrue(row.waitForExistence(timeout: 60), "the form was sent and the summary says an email is still to come: \(server.requests)")
        XCTAssertEqual(server.sentSites, ["fx_emaillink_1"])
        XCTAssertTrue(app.staticTexts["Sent 1 of 1."].exists)
    }

    /// As a user I want a page that has no form to send nothing, and to be able to say I did it another way.
    func testSolveAndSendSendsNothingToAPageWithNoFormAndLetsMeMarkItDone() {
        let app = solveAndSend("noform-1")
        XCTAssertTrue(app.webViews.staticTexts.matching(NSPredicate(format: "label CONTAINS 'do not offer an online form'")).firstMatch.waitForExistence(timeout: 30), "the page loaded")
        Thread.sleep(forTimeInterval: 10)
        XCTAssertTrue(server.sentSites.isEmpty, "there is no form to send: \(server.requests)")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'could not find a form'")).firstMatch.exists, "and the app says so, not that it pressed Send and saw no confirmation")
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'pressed Send'")).firstMatch.exists)
        let done = app.buttons["Mark as done"]
        XCTAssertTrue(done.waitForExistence(timeout: 10), "I can mark it done myself")
    }

    /// As a user I want a broker whose page is down to be left unsent, not counted as done, and to be able to skip it.
    func testSolveAndSendLeavesABrokerThatIsDownUnsentAndLetsMeSkipIt() {
        let app = solveAndSend("down-1")
        XCTAssertTrue(app.webViews.staticTexts["Service unavailable"].waitForExistence(timeout: 30), "the page shows what the broker answered")
        Thread.sleep(forTimeInterval: 10)
        XCTAssertTrue(server.sentSites.isEmpty, "nothing is sent to a page that is down: \(server.requests)")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'could not find a form'")).firstMatch.exists, "the app says it found no form, not that it pressed Send")
        app.buttons["assisted-more"].tap()
        XCTAssertTrue(app.buttons["assisted-skip"].waitForExistence(timeout: 5), "I can skip it")
    }

    /// As a user I want a page that asks "Who is this request for?" before it shows its form to be answered for me (myself), and the form that appears to be
    /// filled and sent.
    func testSolveAndSendAnswersWhoTheRequestIsForAndFillsTheFormThatAppears() {
        let app = solveAndSend("reveal-1")
        XCTAssertTrue(app.buttons.matching(identifier: "finish-done").firstMatch.waitForExistence(timeout: 60), "the form that appeared was filled and sent: \(server.requests)")
        XCTAssertEqual(server.sentSites, ["fx_reveal_1"])
        XCTAssertEqual(server.requests.last?.fields["email"], "pat@example.com")
    }

    /// As a user I want a site that emails me a code before it accepts a request to stay on my list until I have entered the code: my details are filled in, the
    /// site emails me, nothing counts as sent or done while it waits, and when I type the code and send, it is done.
    func testSolveAndSendIsNotDoneUntilIHaveEnteredTheCodeFromTheEmail() {
        let app = solveAndSend("code-1")
        let getCode = app.webViews.buttons["Email me a verification code"]
        XCTAssertTrue(getCode.waitForExistence(timeout: 30), "the page shows its code step")
        Thread.sleep(forTimeInterval: 10)
        XCTAssertTrue(server.sentSites.isEmpty, "nothing is sent before the code: \(server.requests)")
        let early = XCTAttachment(screenshot: app.screenshot()); early.name = "code-early"; early.lifetime = .keepAlways; add(early)
        XCTAssertFalse(app.buttons["finish-done"].exists, "the site is not done: \(server.requests)")

        var taps = 0
        while !server.requests.contains(where: { $0.path == "code" }) && taps < 6 { if getCode.isHittable { getCode.tap() }; Thread.sleep(forTimeInterval: 2); taps += 1 }
        XCTAssertTrue(server.requests.contains { $0.path == "code" }, "the site was asked to email me the code: \(server.requests)")
        let field = app.webViews.textFields["Verification code"]
        XCTAssertTrue(field.waitForExistence(timeout: 10), "the code box appeared")
        XCTAssertTrue(server.sentSites.isEmpty, "still nothing sent while the code is not entered")
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "code-step"; shot.lifetime = .keepAlways; add(shot)
        field.tap()
        field.typeTextChecked("750439")
        XCTAssertTrue(server.waitForSent(timeout: 40) { $0 == ["fx_code_1"] }, "the request was accepted once the code was entered: \(server.requests)")
        XCTAssertEqual(server.requests.last?.fields["code"], "750439")
        XCTAssertFalse(server.requests.contains { $0.path == "rejected" }, "the site never saw a wrong code")
        let finished = app.buttons.matching(identifier: "finish-done").firstMatch.waitForExistence(timeout: 30)
        let end = XCTAttachment(screenshot: app.screenshot()); end.name = "code-end"; end.lifetime = .keepAlways; add(end)
        XCTAssertTrue(finished, "now the app asks whether it is completely done: \(app.staticTexts.allElementsBoundByIndex.prefix(10).map(\.label))")
    }

    /// As a user I want the automatic page to show the run I just started, and a button that shows every site over all runs together: after a run one line
    /// above the counts gives the last and next run dates, and "Every site, all runs" lists the site the run sent, with how often it was sent; the site opens its page.
    func testTheAutomaticPageShowsThisRunAndEverySiteAllRunsCombinesThem() {
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-reset", "-only-domains", "plain-1.fixture.test"] + server.launchArguments
        app.launch()
        startRunNow(app)
        let done = app.buttons["run-report-done"]
        XCTAssertTrue(done.waitForExistence(timeout: 120), "the run finished and reported")
        done.tap()
        let dates = app.staticTexts["run-dates"]
        XCTAssertTrue(dates.waitForExistence(timeout: 10), "one line above the counts gives the last and next run")
        XCTAssertTrue(dates.label.hasPrefix("Last run"), dates.label)
        XCTAssertFalse(app.staticTexts["run-started"].exists || app.staticTexts["period-summary"].exists, "the run's other lines are gone")
        XCTAssertFalse(app.buttons["review-last-run"].exists, "the screenshots of the last run are no longer on this page")
        let all = app.buttons["all-runs"]
        XCTAssertTrue(app.scrollUntilExists(all), "the page offers every site over all runs")
        all.tap()
        let row = app.buttons["all-runs-site-plain-1.fixture.test"]
        XCTAssertTrue(app.scrollUntilExists(row), "the site the run sent is listed")
        XCTAssertTrue(row.label.contains("Sent once"), "with how often it was sent: \(row.label)")
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "every-site-all-runs"; shot.lifetime = .keepAlways; add(shot)
        row.tap()
        XCTAssertTrue(app.descendants(matching: .any)["site-state"].waitForExistence(timeout: 10), "the site's page opens")
    }

    /// As a user I want a run to work out of sight while I use the app: a page that puts the cursor in its own boxes (autofocus, and again a moment later),
    /// and a menu the app opens by focusing its box, never bring up the keyboard, and the run still sends the form.
    func testARunNeverBringsUpTheKeyboardWhenItsPagesFocusABox() {
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-reset", "-only-domains", "autofocus-1.fixture.test,requestmenu-1.fixture.test"] + server.launchArguments
        app.launch()
        startRunNow(app)
        let done = app.buttons["run-report-done"]
        var keyboardSeen = false
        let deadline = Date().addingTimeInterval(120)
        while !done.exists && Date() < deadline {
            if app.keyboards.firstMatch.exists { keyboardSeen = true; add(XCTAttachment(screenshot: app.screenshot())); break }
            Thread.sleep(forTimeInterval: 0.3)
        }
        XCTAssertFalse(keyboardSeen, "no keyboard came up while the run worked on pages that focus their boxes")
        XCTAssertTrue(done.waitForExistence(timeout: 120), "the run finished and reported")
        XCTAssertTrue(server.sentSites.contains("fx_autofocus_1"), "the page that focuses its boxes was still filled and sent: \(server.sentSites)")
    }

    /// As a user I want a site whose form searches for me and finds nothing to count as done: there is nothing there to opt out of. The run presses its
    /// Submit once (before, it pressed again and again until the time ran out and said "the form had more steps than the time allowed"), the automatic page
    /// counts it as not listed, and the site's page says so.
    func testASiteWhoseSearchFindsNoRecordOfMeIsMarkedNotListedAndDone() {
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-reset", "-only-domains", "nodata-1.fixture.test"] + server.launchArguments
        app.launch()
        startRunNow(app)
        let done = app.buttons["run-report-done"]
        XCTAssertTrue(done.waitForExistence(timeout: 120), "the run finished and reported")
        add(XCTAttachment(screenshot: app.screenshot()))
        done.tap()
        XCTAssertEqual(server.sentSites.filter { $0 == "fx_nodata_1" }.count, 1, "the search was pressed once, not again and again")
        let count = app.buttons["activity-count-noAction"]
        XCTAssertTrue(count.waitForExistence(timeout: 10), "the automatic page counts a site that is not listed as no action needed")
        XCTAssertTrue(count.becomes("label BEGINSWITH '1'"), "one: \(count.label)")
        count.tap()
        let row = app.buttons["period-site-nodata-1.fixture.test"]
        XCTAssertTrue(app.scrollUntilExists(row), "the site is in the no-action-needed group")
        row.tap()
        let state = app.staticTexts["site-state"]
        XCTAssertTrue(state.waitForExistence(timeout: 10), "the site's page opened")
        XCTAssertTrue(state.label.contains("Not listed"), "the site's page says it is not listed: \(state.label)")
        add(XCTAttachment(screenshot: app.screenshot()))
    }

    /// As a user I want a site whose search I run myself to be marked not listed when it finds nothing (courtrecords.us and its 50 state sites): its Submit
    /// stays off until I tick its Cloudflare box, I press Submit myself, and the page answers "No data was found, try other criteria...". The app reads that
    /// answer, says there is nothing to opt out of, and counts the site as done; it does not sit waiting for a confirmation.
    func testASearchIRunMyselfBehindACheckThatFindsNoRecordOfMeIsMarkedNotListed() {
        let app = XCUIApplication()
        // Auto-send off: the press is mine, as it is on these sites, whose check makes the button the person's to press.
        app.launchArguments = ["-uitest-reset", "-uitest-seed-profile", "-uitest-auto-send-off"] + server.launchArguments + ["-semi-domains", "nodatacheck-1.fixture.test"]
        app.launch()
        XCTAssertTrue(app.staticTexts["assisted-site"].waitForExistence(timeout: 30), "the Solve-and-send screen opened")
        let verify = app.webViews.buttons["Verify you are human"]
        XCTAssertTrue(verify.waitForExistence(timeout: 40), "the page shows its check")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'details are filled in'")).firstMatch.waitForExistence(timeout: 40), "the app filled in my details")
        verify.tap()
        let submit = app.webViews.buttons["Submit"]
        var taps = 0
        while server.sentSites.isEmpty && taps < 6 {
            if submit.exists, submit.isEnabled { submit.tap() }
            Thread.sleep(forTimeInterval: 2); taps += 1
        }
        XCTAssertEqual(server.sentSites, ["fx_nodatacheck_1"], "my press sent the search once: \(server.requests)")
        let said = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'found no record'")).firstMatch
        XCTAssertTrue(said.waitForExistence(timeout: 30), "the app read the page's answer and says there is nothing to opt out of")
        add(XCTAttachment(screenshot: app.screenshot()))
        // With sending for me on it moves on by itself; off, it waits for my Next site.
        let next = app.buttons["assisted-next"]
        if next.waitForExistence(timeout: 3) { next.tap() }
        Thread.sleep(forTimeInterval: 2)
        XCTAssertEqual(server.sentSites.count, 1, "nothing was sent again")
        let done = app.buttons["Done"].firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 30), "with nothing left, Solve and send ends with its summary")
        done.tap()
        // The site's own page says it is not listed.
        app.tab("Sites", 1).tap()
        app.searchSites("nodatacheck-1")
        let row = app.buttons.matching(NSPredicate(format: "label CONTAINS 'nodatacheck-1.fixture.test'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10), "the site is found")
        row.tap()
        let state = app.staticTexts["site-state"]
        XCTAssertTrue(state.waitForExistence(timeout: 10), "the site's page opened")
        XCTAssertTrue(state.label.contains("Not listed"), "the site's page says it is not listed: \(state.label)")
    }

    /// As a user I want a request wizard with no form (privacy.datarate.ai: what to do, then who is asking, then my details, then Submit) completed for me: each
    /// step of choices is answered (deletion, myself) and its Next pressed, my details are filled on the step that asks, and the request is sent once.
    func testARequestWizardIsAnsweredStepByStepAndSent() {
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-reset", "-only-domains", "wizard-1.fixture.test"] + server.launchArguments
        app.launch()
        startRunNow(app)
        let done = app.buttons["run-report-done"]
        XCTAssertTrue(done.waitForExistence(timeout: 120), "the run finished and reported")
        add(XCTAttachment(screenshot: app.screenshot()))
        let sent = server.requests.filter { $0.site == "fx_wizard_1" && $0.path == "send" }
        XCTAssertEqual(sent.count, 1, "the wizard was sent once: \(server.requests.map { "\($0.site) \($0.path)" })")
        XCTAssertEqual(sent.first?.fields["requestType"], "deletion")
        XCTAssertEqual(sent.first?.fields["submitterType"], "self", "Myself, not an agent")
        XCTAssertFalse(sent.first?.fields["firstName"]?.isEmpty ?? true, "the details step was filled")
        XCTAssertTrue(sent.first?.fields["email"]?.contains("@") ?? false)
    }

    /// As a user I want the run to wait for a Cloudflare check that passes by itself ("Verifying..." then done, nothing clicked) and send the form, while a check
    /// that asks for a person is still left for me (coloradoarrests.org).
    func testARunWaitsForACloudflareCheckThatPassesByItselfAndLeavesOneThatNeedsMe() {
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-reset", "-only-domains", "turnstilepass-1.fixture.test,turnstile-1.fixture.test"] + server.launchArguments
        app.launch()
        startRunNow(app)
        let done = app.buttons["run-report-done"]
        XCTAssertTrue(done.waitForExistence(timeout: 180), "the run finished and reported")
        add(XCTAttachment(screenshot: app.screenshot()))
        if !server.sentSites.contains("fx_turnstilepass_1") {
            // What the app recorded for the site, in the failure message (GitHub's runner shows only that): open the automatic page and read its row.
            if done.exists { done.tap() }
            XCTFail("the check passed by itself and the form was sent: \(server.sentSites); the app says: \(siteLine(app, "turnstilepass-1.fixture.test"))")
        }
        XCTAssertFalse(server.sentSites.contains("fx_turnstile_1"), "a check that needs a person is never solved for them")
    }

    /// As a user I want a portal whose form appears only after its menus (country of residence, then state, then "delete and opt out": choreograph.com) answered
    /// for me and sent; and one whose state menu does not list my state left unsent, never claiming another state.
    func testAPortalWhoseFormAppearsAfterCountryAndStateMenusIsAnsweredAndSent() {
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-reset", "-only-domains", "gatemenus-1.fixture.test,gatelaw-1.fixture.test"] + server.launchArguments
        app.launch()
        startRunNow(app)
        let done = app.buttons["run-report-done"]
        XCTAssertTrue(done.waitForExistence(timeout: 180), "the run finished and reported")
        add(XCTAttachment(screenshot: app.screenshot()))
        let sent = server.requests.filter { $0.site == "fx_gatemenus_1" && $0.path == "send" }
        XCTAssertEqual(sent.count, 1, "the form behind the menus was sent: \(server.requests.map { "\($0.site) \($0.path)" })")
        XCTAssertEqual(sent.first?.fields["firstname"], "Pat")
        XCTAssertFalse(server.sentSites.contains("fx_gatelaw_1"), "a portal that does not take the person's state is not sent, and no other state is claimed")
    }

    /// As a user I want to keep using the app while a run works: the screen never stops answering for long (reported: "I can't scroll; it's stuck for 5 seconds or
    /// so", and on 2026-11-24 "quite slow every few seconds"). The app's debug watchdog (`MainThreadWatch`, `-uitest-watch-main`) records every stall of the main
    /// thread and the step the run was on. The person has months of history on the sites this run leaves alone and a full run log (`-uitest-seed-history`): the
    /// stall of 2026-11-24 grew with history and did not show on a blank profile. How the screens' cost grows with the catalog's 800 sites is held on the Mac by
    /// `PerformanceBudgetTests` (this catalog has only the fixture sites).
    func testTheScreenKeepsAnsweringWhileARunWorks() {
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-reset", "-uitest-watch-main", "-uitest-seed-history", "-only-domains", Self.runNowDomains] + server.launchArguments
        app.launch()
        startRunNow(app)
        // A person scrolling while the run works, until every form the run can send has arrived (scrolling may close the report sheet, so it is not waited for).
        let deadline = Date().addingTimeInterval(300)
        while Set(server.sentSites).intersection(Self.sendable).count < Self.sendable.count && Date() < deadline { app.swipeUp(); app.swipeDown() }
        XCTAssertEqual(Set(server.sentSites).intersection(Self.sendable), Self.sendable, "the run sent every form it can while the person scrolled")
        Thread.sleep(forTimeInterval: 3)
        if app.buttons["run-report-done"].exists { app.buttons["run-report-done"].tap() }          // the report is a sheet over the label
        let label = app.staticTexts["main-stalls"]
        XCTAssertTrue(label.waitForExistence(timeout: 10))
        Thread.sleep(forTimeInterval: 1.5)          // refreshed every second
        let stalls = label.label
        let note = XCTAttachment(string: "worst main-thread stall: \(stalls)"); note.lifetime = .keepAlways; add(note)
        print("MainStalls: worst main-thread stall: \(stalls)")
        // 500 ms for the app's own work (was 1 s until 2026-11-24): the watchdog counts stalls over 250 ms, and a Mac's simulator showed none with this
        // history. 1 s while WebKit loads a page (`MainThreadWatch.limit`).
        if ProcessInfo.processInfo.environment["OPTOUT_ON_GITHUB"] == "1" {
            // GitHub's shared machine, without a graphics processor, held the screen 530 ms to 1.7 s in any step, a different one each run (2026-12-06
            // and 07), and pauses the whole simulator: there only a stall like the one reported (about 5 s) fails; every stall is listed in a notice.
            let worst = Int(stalls.split(separator: "m").first ?? "") ?? 0
            XCTAssertLessThan(worst, 3000, "the screen stopped answering for \(stalls)")
        } else {
            XCTAssertEqual(app.staticTexts["main-stalls-over"].label, "none", "the screen stopped answering for too long: \(stalls)")
        }
    }

    /// The pages reported on 2026-11-23, in the app's real web view, sent by the background run with what each must receive:
    /// - comscore.com (`countryreset`): the State menu the page rebuilds after Country is filled again (Illinois); the floating labels moved out of the boxes.
    /// - datatowin.com (`hubspot`): "Myself", never "Another Individual"; the phone country is the US entry (its flag only), and the number follows the dial code.
    /// - klear.com (`klear`): boxes named by a title beside them get the person's name and email, not the example placeholders; the shadow-root banner is denied.
    /// - focus-usa.com, cashmereai.com (`cmplz`): the bot trap and the cookie-service toggles neither stop the run nor are ticked; the opt-out box is.
    /// - dnb.com (`residentof`): "Resident of", named by aria-labelledby, is Illinois; the company's country menu is left alone.
    func testTheFormsReportedOnTheNovember23rdRunAreFilledAndSentCorrectly() {
        let app = XCUIApplication()
        let sites = ["countryreset", "hubspot", "klear", "cmplz", "residentof"]
        app.launchArguments = ["-uitest-reset", "-uitest-seed-profile", "-uitest-seed-multi", "-only-domains", sites.map { "\($0)-1.fixture.test" }.joined(separator: ",")] + server.launchArguments
        app.launch()
        app.tab("Settings", 3).tap()
        let activity = app.buttons["auto-activity"]
        XCTAssertTrue(app.scrollUntilExists(activity)); activity.tap()
        XCTAssertTrue(app.buttons["auto-run-now"].waitForExistence(timeout: 10)); app.buttons["auto-run-now"].tap()
        XCTAssertTrue(app.buttons["run-report-done"].waitForExistence(timeout: 400), "the run finished and reported")
        add(XCTAttachment(screenshot: app.screenshot()))
        func got(_ kind: String) -> [String: String] {
            let all = server.requests.filter { $0.site == "fx_\(kind)_1" && $0.path == "send" }
            XCTAssertEqual(all.count, 1, "\(kind) was sent once: \(server.requests.map { "\($0.site) \($0.path)" })")
            return all.first?.fields ?? [:]
        }
        let comscore = got("countryreset")
        XCTAssertEqual(comscore["C_Country"], "United States of America"); XCTAssertEqual(comscore["C_State_Prov"], "Illinois", "the rebuilt State menu was filled again")
        XCTAssertEqual(comscore["C_FirstName"], "Pat"); XCTAssertEqual(comscore["labelsFloated"], "yes", "every filled box's label moved out of the way")
        let hubspot = got("hubspot")
        XCTAssertEqual(hubspot["submittedFor"], "Myself"); XCTAssertEqual(hubspot["phoneCountry"], "US", "the US entry, by its flag")
        XCTAssertEqual(hubspot["phone"], "+1 7735550101", "the number after the dial code the menu wrote")
        let klear = got("klear")
        XCTAssertEqual(klear["first"], "Pat"); XCTAssertEqual(klear["email"], "pat@example.com"); XCTAssertEqual(klear["consent"], "denied", "the banner was denied, never accepted")
        let cmplz = got("cmplz")
        XCTAssertNil(cmplz["botcheck"], "the bot trap was never ticked"); XCTAssertEqual(cmplz["global_optout"], "1"); XCTAssertNil(cmplz["access"], "an access request is never chosen")
        let dnb = got("residentof")
        XCTAssertEqual(dnb["resident"], "Illinois"); XCTAssertEqual(dnb["companyCountry"], "", "the company's country is not the person's")
    }

    /// As a user I want the forms the 2026-11-24 run left undone filled and sent correctly, one fixture page per shape:
    /// - arrests.org (`wpforms`): the bot traps stay empty, "for myself" is ticked and the agent box is not, a deletion or opt out is chosen, and the form
    ///   marked novalidate is sent.
    /// - 360mediadirect.com (`placemenu`): a Country and State menu the page set to Mexico and Zacatecas get the United States and Illinois.
    /// - blueprintaudiences.com (`choiceonly`): a form of only choices is sent with a deletion or opt out, never access.
    /// - privacy.sojern.com (`idtype`): the identifier is Email, and of Export, Delete and Opt Out, Delete is pressed.
    /// - fastbackgroundcheck.com (`subjectcert`): "I certify that I am the subject of the request" is ticked on the owner's profile.
    /// - blackbaud.com (`captchacode`): a picture code is a human check; nothing is sent.
    /// - cashmereai.com (`submitting`): a page left at "Submitting…" counts as sent, without a confirmation.
    func testTheFormsReportedOnTheNovember24thRunAreFilledAndSentCorrectly() {
        let app = XCUIApplication()
        let sites = ["wpforms", "placemenu", "choiceonly", "idtype", "subjectcert", "captchacode", "submitting"]
        app.launchArguments = ["-uitest-reset", "-uitest-seed-profile", "-uitest-seed-multi", "-only-domains", sites.map { "\($0)-1.fixture.test" }.joined(separator: ",")] + server.launchArguments
        app.launch()
        app.tab("Settings", 3).tap()
        let activity = app.buttons["auto-activity"]
        XCTAssertTrue(app.scrollUntilExists(activity)); activity.tap()
        XCTAssertTrue(app.buttons["auto-run-now"].waitForExistence(timeout: 10)); app.buttons["auto-run-now"].tap()
        XCTAssertTrue(app.buttons["run-report-done"].waitForExistence(timeout: 400), "the run finished and reported")
        add(XCTAttachment(screenshot: app.screenshot()))
        func sends(_ kind: String) -> [[String: String]] { server.requests.filter { $0.site == "fx_\(kind)_1" && $0.path == "send" }.map(\.fields) }
        func got(_ kind: String) -> [String: String] {
            let all = sends(kind)
            XCTAssertEqual(all.count, 1, "\(kind) was sent once: \(server.requests.map { "\($0.site) \($0.path)" })")
            return all.first ?? [:]
        }
        let wp = got("wpforms")
        XCTAssertEqual(wp["trap1"], "", "a trap hidden from assistive tech stays empty"); XCTAssertEqual(wp["trap2"], "", "a trap in a box one pixel tall stays empty")
        XCTAssertEqual(wp["self"], "myself"); XCTAssertNil(wp["agent"], "never an authorized agent")
        XCTAssertTrue(wp["delete"] == "1" || wp["optout"] == "1", "a removing request was chosen: \(wp)"); XCTAssertNil(wp["access"], "an access request is never chosen")
        XCTAssertEqual(wp["state"], "Illinois")
        let place = got("placemenu")
        XCTAssertEqual(place["country"], "United States", "the country the page set is replaced by the person's"); XCTAssertEqual(place["state"], "Illinois")
        let choice = got("choiceonly")
        XCTAssertTrue(choice["deletion"] == "on" || choice["optout"] == "on", "a removing request was chosen: \(choice)")
        XCTAssertNil(choice["access"]); XCTAssertNil(choice["correction"])
        let id = got("idtype")
        XCTAssertEqual(id["id_type"], "email"); XCTAssertEqual(id["email_address"], "pat@example.com"); XCTAssertEqual(id["op"], "Delete", "Delete, never Export")
        XCTAssertTrue(sends("captchacode").isEmpty, "a picture code is left to the person")
        XCTAssertEqual(got("submitting")["email"], "pat@example.com")
        app.buttons["run-report-done"].tap()
        let cert = sends("subjectcert")
        if cert.isEmpty { XCTFail("subjectcert was not sent; the app says: \(siteLine(app, "subjectcert-1.fixture.test"))") }
        XCTAssertEqual(cert.first?["legal"], "on", "the owner is the subject of the request")
        let submitting = siteLine(app, "submitting-1.fixture.test")
        XCTAssertTrue(submitting.hasPrefix("sent") && submitting.localizedCaseInsensitiveContains("did not show a confirmation"), submitting)
        let captcha = siteLine(app, "captchacode-1.fixture.test")
        XCTAssertTrue(captcha.hasPrefix("needsYou") && captcha.localizedCaseInsensitiveContains("human check"), captcha)
        // Two rows of counts, this run's and this period's, and no "Handled previously" count (rules: AutoProtectionTests, the period's counts).
        let page = XCTAttachment(screenshot: app.screenshot()); page.name = "automatic-page"; page.lifetime = .keepAlways; add(page)
        XCTAssertTrue(app.buttons["activity-count-needsYou"].label.contains("Needs you"), app.buttons["activity-count-needsYou"].label)
        // The top row is what the run tried, part of the period's row below it (rules: AutoProtectionTests, this run's counts are part of the period's).
        let runSent = app.descendants(matching: .any)["run-count-sent"]
        XCTAssertTrue(runSent.exists && runSent.label.hasPrefix("6"), runSent.exists ? runSent.label : "no row for this run")
        XCTAssertTrue(app.buttons["activity-count-sent"].label.hasPrefix("6"), app.buttons["activity-count-sent"].label)
        XCTAssertFalse(app.buttons["activity-count-earlier"].exists)
        // Opened, the Needs you group says what to do and links the queue above its sites, not under them (decided 2026-11-28).
        XCTAssertFalse(app.descendants(matching: .any)["activity-explain-needsYou"].exists, "folded, a group shows no explanation")
        app.buttons["activity-count-needsYou"].tap()
        let toQueue = app.buttons["activity-open-semi"], firstSite = app.descendants(matching: .any)["period-site-captchacode-1.fixture.test"]
        XCTAssertTrue(toQueue.waitForExistence(timeout: 5) && firstSite.waitForExistence(timeout: 5), "the group opened with its link and its site")
        XCTAssertLessThan(toQueue.frame.minY, firstSite.frame.minY, "the link is above the group's sites")
        let opened = XCTAttachment(screenshot: app.screenshot()); opened.name = "needs-you-open"; opened.lifetime = .keepAlways; add(opened)
        app.buttons["activity-count-needsYou"].tap()
        // Each other group opened on its own, for the record of how its explanation sits above its sites.
        // Sent and Still to do opened from their counts, for the record of how each explanation sits above its sites.
        for g in ["sent", "notTried"] {
            let count = app.buttons["activity-count-\(g)"]
            var ups = 0
            while !count.isHittable && ups < 6 { app.swipeDown(); ups += 1 }
            count.tap()
            let explain = app.descendants(matching: .any)["activity-explain-\(g)"]
            XCTAssertTrue(explain.waitForExistence(timeout: 5) || app.scrollUntilExists(explain, maxSwipes: 3), "opened, the \(g) group says what its sites are")
            if explain.exists, !explain.isHittable { app.swipeUp(velocity: .slow) }
            let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "group-\(g)-open"; shot.lifetime = .keepAlways; add(shot)
            ups = 0
            while !count.isHittable && ups < 6 { app.swipeDown(); ups += 1 }
            count.tap()
        }
        // The run went through every site, so the next is a repeat pass: it never tries the human check again, and the page says no retry (rules:
        // AutoProtectionTests, which sites that need you Run now tries again).
        XCTAssertFalse(app.descendants(matching: .any)["activity-retry"].exists, app.descendants(matching: .any)["activity-retry"].label)
        // The Queue tab's card says the same sites in short, without crediting the run with the person's work (rules: AutoProtectionTests, the card's numbers).
        app.tab("Queue", 0).tap()
        // The day's summary can open over the Queue tab when the journey has run a while: it is closed first.
        if app.buttons["summary-continue"].waitForExistence(timeout: 3) { app.buttons["summary-continue"].tap() }
        let counts = app.staticTexts["home-auto-counts"]
        XCTAssertTrue(counts.waitForExistence(timeout: 10), "the card's numbers")
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "queue-card"; shot.lifetime = .keepAlways; add(shot)
        XCTAssertEqual(counts.label, "Scanned 7 sites")
        // The run was pinned to the fixture sites, so the catalog's other sites are still to do: the run ended on its own, so the card is green and says how
        // many more can run (rules: AutoProtectionTests.testTheCardIsGreenOnceARunEndedAndSaysHowManyMoreSitesCanRun).
        XCTAssertTrue(app.buttons["home-auto-status"].label.contains("complete"), app.buttons["home-auto-status"].label)
        let more = app.staticTexts["home-auto-more"]
        XCTAssertTrue(more.exists && more.label.hasSuffix("more sites can run automatically"), more.exists ? more.label : "no line about the sites still to do")
        let done = app.buttons["home-sites-done"]
        XCTAssertTrue(app.scrollUntilExists(done), "the Sites tab's Done count, below")
        XCTAssertTrue(done.label.hasSuffix(" sites done") || done.label == "1 site done", done.label)
        // It sits just above the tab bar, which XCTest can count as covering it ("not hittable"): tapped where it shows.
        var swipes = 0
        while !done.isHittable && swipes < 2 { app.swipeUp(velocity: .slow); swipes += 1 }
        done.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(app.descendants(matching: .any)["sites-list"].waitForExistence(timeout: 5), "tapping the count opens the Sites tab")
    }

    /// As a user I want the forms the 2026-11-25 run (another person's phone) left undone handled correctly, one fixture page per shape:
    /// - trustsuperset.com (`promptmenu`): a request-type menu showing only its prompt ("Select request type") is opened and Erasure chosen.
    /// - jmr-media.com (`norequired`): a confirmation ending "No further action is required" counts as sent, not as an error.
    /// - the arrests.org sites from abroad (`wrongcountry`): "does not accept submissions from your country" says so, and suggests a VPN.
    /// - equifax.com (`processing`): a button left at "Processing...", beside "requests will be processed within 15 days", counts as sent, not confirmed.
    /// - truepeoplesearch.com (`firewall`): a 403 with Cloudflare's "Just a moment..." that never passes is a human check, never "the page was gone".
    /// - a site that blocks the connection (`refused`): a bare 403 says the site would not show its page to this phone.
    func testTheFormsReportedOnTheNovember25thRunAreFilledAndReadCorrectly() {
        let app = XCUIApplication()
        let sites = ["promptmenu", "norequired", "wrongcountry", "processing", "firewall", "refused"]
        app.launchArguments = ["-uitest-reset", "-uitest-seed-profile", "-only-domains", sites.map { "\($0)-1.fixture.test" }.joined(separator: ",")] + server.launchArguments
        app.launch()
        app.tab("Settings", 3).tap()
        let activity = app.buttons["auto-activity"]
        XCTAssertTrue(app.scrollUntilExists(activity)); activity.tap()
        XCTAssertTrue(app.buttons["auto-run-now"].waitForExistence(timeout: 10)); app.buttons["auto-run-now"].tap()
        XCTAssertTrue(app.buttons["run-report-done"].waitForExistence(timeout: 300), "the run finished and reported")
        add(XCTAttachment(screenshot: app.screenshot()))
        func sends(_ kind: String) -> [[String: String]] { server.requests.filter { $0.site == "fx_\(kind)_1" && $0.path == "send" }.map(\.fields) }
        XCTAssertEqual(sends("promptmenu").first?["request_type"], "erasure", "the prompt-only menu was opened and a deletion chosen: \(server.requests.map { "\($0.site) \($0.path)" })")
        app.buttons["run-report-done"].tap()
        // The sent sites first: the helper leaves the group it opened open, so a needs-you site looked up before would leave that list showing.
        let processing = siteLine(app, "processing-1.fixture.test")
        XCTAssertTrue(processing.hasPrefix("sent") && processing.localizedCaseInsensitiveContains("did not show a confirmation"), processing)
        let jmr = siteLine(app, "norequired-1.fixture.test")
        XCTAssertTrue(jmr.hasPrefix("sent"), jmr)
        let abroad = siteLine(app, "wrongcountry-1.fixture.test")
        XCTAssertTrue(abroad.hasPrefix("needsYou") && abroad.localizedCaseInsensitiveContains("VPN"), abroad)
        XCTAssertEqual(sends("processing").first?["email"], "pat@example.com")
        let firewall = siteLine(app, "firewall-1.fixture.test")
        XCTAssertTrue(firewall.hasPrefix("needsYou") && firewall.localizedCaseInsensitiveContains("Cloudflare"), firewall)
        XCTAssertFalse(firewall.localizedCaseInsensitiveContains("gone"), firewall)
        let refused = siteLine(app, "refused-1.fixture.test")
        XCTAssertTrue(refused.hasPrefix("needsYou") && refused.localizedCaseInsensitiveContains("would not show its page"), refused)
    }

    /// As a user I want to see what happened when a site takes my request but never confirms it in time: the run counts it as sent and says the site showed no
    /// confirmation (decided 2026-11-24), and for that
    /// site I can see what its page said and a screenshot of how the page looked, so I can judge it myself.
    func testRunNowShowsWhatAPageSaidAndItsScreenshotWhenTheSiteDidNotConfirmInTime() {
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-reset", "-only-domains", "slow-1.fixture.test"] + server.launchArguments
        app.launch()
        func shot(_ name: String) { let a = XCTAttachment(screenshot: app.screenshot()); a.name = name; a.lifetime = .keepAlways; add(a) }
        app.openProfileEditor()
        app.fillRequiredProfile()
        app.buttons["editor-done"].tap()
        app.tab("Settings", 3).tap()
        var scrolls = 0
        while !app.buttons["auto-activity"].isHittable && scrolls < 8 { app.swipeUp(); scrolls += 1 }
        app.buttons["auto-activity"].tap()
        XCTAssertTrue(app.buttons["auto-run-now"].waitForExistence(timeout: 5))
        shot("1-before-the-run")
        app.buttons["auto-run-now"].tap()

        let done = app.buttons["run-report-done"]
        XCTAssertTrue(done.waitForExistence(timeout: 120), "the run finished and reported")
        shot("2-run-report")
        let title = app.staticTexts["run-report-title"].label
        XCTAssertEqual(server.sentSites, ["fx_slow_1"], "the request was posted to the site once: \(server.requests)")
        // The run gave up on the site: its page is ended, not left running hidden (it pinged every half second while it was open).
        let pingedBefore = server.pings["fx_slow_1"] ?? 0
        Thread.sleep(forTimeInterval: 3)
        XCTAssertGreaterThan(pingedBefore, 0, "the page was open and running while the run waited for it")
        XCTAssertEqual(server.pings["fx_slow_1"] ?? 0, pingedBefore, "a page the run gave up on stops running")

        // Review of the run, from its report: the site is listed as sent, and says the site showed no confirmation.
        let review = app.buttons["run-report-review"]
        XCTAssertTrue(app.scrollUntilExists(review), "the report offers the review of every site and its screenshot")
        review.tap()
        let row = app.buttons["review-fx_slow_1"]
        XCTAssertTrue(row.waitForExistence(timeout: 10), "the site is in the review (\(title))")
        shot("4-review-list")
        XCTAssertTrue(row.label.localizedCaseInsensitiveContains("Sent; the site did not show a confirmation"),
                      "the review counts it as sent and says the site showed no confirmation: \(row.label)")
        row.tap()

        // The site's page: what it said at the end, and a screenshot of it.
        let said = app.descendants(matching: .any).matching(identifier: "site-page-said").firstMatch
        XCTAssertTrue(app.scrollUntilExists(said), "what the page said is shown")
        XCTAssertTrue(said.label.contains("Processing your request"), "it shows the page's own words, that it was still processing: \(said.label)")
        shot("5-what-the-page-said")
        let picture = app.buttons["site-screenshot"]
        XCTAssertTrue(app.scrollUntilExists(picture), "a screenshot of the page was saved; on screen: \(app.buttons.allElementsBoundByIndex.map(\.identifier)) \(app.images.allElementsBoundByIndex.map(\.identifier))")
        picture.tap()
        let full = app.images["screenshot-full"]
        let opened = full.waitForExistence(timeout: 5)
        shot("6-the-screenshot-full-size")
        XCTAssertTrue(opened, "the screenshot opens full size")
        XCTAssertTrue(full.screenshot().image.showsSomething, "the screenshot shows the page, not a blank or black picture")
        // The review is opened from the run report's own sheet, so two back buttons exist: the one on the screenshot's bar goes back.
        app.navigationBars["slow-1.fixture.test"].buttons["BackButton"].tap()
        XCTAssertTrue(picture.waitForExistence(timeout: 5), "and I am back on the site's page")
    }

    /// As a user I want a screenshot even of a site whose answer never comes: its form is posted the ordinary way and its server does not reply (the page is
    /// still loading when the run gives up), as many real sites did on a phone ("sent, but the site did not confirm it in time", with no screenshot).
    func testASiteWhoseAnswerNeverArrivesStillKeepsAScreenshot() {
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-reset", "-only-domains", "hang-1.fixture.test"] + server.launchArguments
        app.launch()
        startRunNow(app)
        let done = app.buttons["run-report-done"]
        XCTAssertTrue(done.waitForExistence(timeout: 150), "the run finished and reported")
        XCTAssertEqual(server.sentSites, ["fx_hang_1"], "the form was posted")
        let review = app.buttons["run-report-review"]
        XCTAssertTrue(app.scrollUntilExists(review)); review.tap()
        let row = app.buttons["review-fx_hang_1"]
        XCTAssertTrue(row.waitForExistence(timeout: 10)); row.tap()
        let picture = app.buttons["site-screenshot"]
        XCTAssertTrue(app.scrollUntilExists(picture), "a screenshot was kept although the page was still loading")
        add(XCTAttachment(screenshot: app.screenshot()))
    }

    /// As a user I want to skip a site for now and bring it back later: it goes to my skipped list, and bringing it back puts it in my queue again.
    func testISkipASiteForNowAndBringItBackFromTheSkippedList() {
        let app = solveAndSend("noform-1")
        let label = app.staticTexts["assisted-site"]
        XCTAssertTrue(label.waitForExistence(timeout: 30))
        app.buttons["assisted-more"].tap()
        let skip = app.buttons["assisted-skip"]
        XCTAssertTrue(skip.waitForExistence(timeout: 5), "I can skip it")
        skip.tap()
        let done = app.buttons["Done"].firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 30), "with nothing left, Solve and send ends with its summary")
        let sumShot = XCTAttachment(screenshot: app.screenshot()); sumShot.name = "summary-after-skip"; sumShot.lifetime = .keepAlways; add(sumShot)
        done.tap()
        app.tab("Sites", 1).tap()
        app.searchSites("noform-1")
        let row = app.buttons.matching(NSPredicate(format: "label CONTAINS 'noform-1.fixture.test'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10), "the site is found")
        row.tap()
        let bring = app.buttons["site-bring-back"]
        XCTAssertTrue(app.scrollUntilExists(bring), "its page offers to bring it back to my list")
        let before = XCTAttachment(screenshot: app.screenshot()); before.name = "skipped-site"; before.lifetime = .keepAlways; add(before)
        bring.tap()
        XCTAssertFalse(app.buttons["site-bring-back"].waitForExistence(timeout: 3), "once brought back it is no longer set aside")
    }

    /// The line the automatic page shows for a site after a run (its result), or what could be found instead.
    private func siteLine(_ app: XCUIApplication, _ domain: String) -> String {
        if !app.buttons["activity-count-sent"].exists {
            app.tab("Settings", 3).tap()
            let activity = app.buttons["auto-activity"]
            if app.scrollUntilExists(activity) { activity.tap() }
        }
        for g in ["needsYou", "notTried", "sent", "noAction", "earlier"] {
            // "Handled previously" has no count at the top (decided 2026-11-26): its group's header opens it.
            let count = g == "earlier" ? app.buttons["activity-group-earlier"] : app.buttons["activity-count-\(g)"]
            guard count.waitForExistence(timeout: 5) else { continue }
            count.tap()
            let row = app.buttons["period-site-\(domain)"]
            // The group is closed again before answering, so the next lookup does not find a row of this group still showing under another's label.
            // A group opens with its explanation above its sites, so a site can be below the screen: scrolled to, then back up to close the group.
            let found = row.waitForExistence(timeout: 3) || app.scrollUntilExists(row, maxSwipes: 4)
            let line = found ? "\(g): \(row.label)" : nil
            var ups = 0
            while !count.isHittable && ups < 8 { app.swipeDown(); ups += 1 }
            count.tap()
            if let line { return line }
        }
        return "no row for \(domain)"
    }

    private func startRunNow(_ app: XCUIApplication) {
        app.openProfileEditor()
        app.fillRequiredProfile()
        app.buttons["editor-done"].tap()
        app.tab("Settings", 3).tap()
        var scrolls = 0
        while !app.buttons["auto-activity"].isHittable && scrolls < 8 { app.swipeUp(); scrolls += 1 }
        app.buttons["auto-activity"].tap()
        XCTAssertTrue(app.buttons["auto-run-now"].waitForExistence(timeout: 5))
        app.buttons["auto-run-now"].tap()
    }

    /// As a user I want the automatic run to send what it can and then take me straight to the sites that need me: the report says one moved to semi-automatic,
    /// starting them opens the site with its check, and when I clear it the form is sent.
    func testRunNowThenTheSemiAutomatedQueueFinishesWhatTheRunCouldNot() {
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-reset", "-only-domains", "plain-1.fixture.test,turnstile-1.fixture.test"] + server.launchArguments
        app.launch()
        startRunNow(app)
        let start = app.buttons["run-report-start-semi"]
        XCTAssertTrue(start.waitForExistence(timeout: 120), "the run finished and offers the semi-automated sites")
        XCTAssertEqual(server.sentSites, ["fx_plain_1"], "the plain form was sent by the run; the Cloudflare one was left for me")
        start.tap()

        // The report sends me to my queue; the site the run left for my check is found by its name and opened.
        app.tab("Sites", 1).tap()
        app.searchSites("turnstile-1")
        let row = app.buttons.matching(NSPredicate(format: "label CONTAINS 'turnstile-1.fixture.test'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15), "the site the run could not send is found")
        row.tap()
        XCTAssertTrue(app.staticTexts["Blocked by a human check: only you can clear it"].waitForExistence(timeout: 10), "the site says why the run left it for me")
        XCTAssertTrue(app.buttons["site-screenshot"].waitForExistence(timeout: 10), "with a screenshot of the form as far as the run got")
        app.buttons["Opt out"].tap()
        let verify = app.webViews.buttons["Verify you are human"]
        let opened = verify.waitForExistence(timeout: 60)
        let afterStart = XCTAttachment(screenshot: app.screenshot()); afterStart.name = "after-start-semi"; afterStart.lifetime = .keepAlways; add(afterStart)
        XCTAssertTrue(opened, "the site that needs me opens with its check")
        var taps = 0
        while !app.webViews.buttons["Verified"].exists && taps < 8 {
            if verify.isHittable { verify.tap() }
            _ = app.webViews.buttons["Verified"].waitForExistence(timeout: 3)
            taps += 1
        }
        XCTAssertTrue(server.waitForSent(timeout: 60) { $0 == ["fx_plain_1", "fx_turnstile_1"] }, "the form was sent once I cleared the check: \(server.requests)")
        XCTAssertTrue(app.buttons.matching(identifier: "finish-done").firstMatch.waitForExistence(timeout: 30), "and the app asks whether it is completely done")
    }

    /// As a user I want a run that stopped while I was away to wait for me: back in the app I am asked "Carry on with the opt-out run?", and Carry on finishes it
    /// and sends what is left (decided 2026-11-24; until build 59 it carried on by itself, and on the phone it stopped again and again).
    func testARunThatStoppedWhileIWasAwayAsksMeBeforeCarryingOn() {
        let app = XCUIApplication()
        let sites = ["plain-1", "plain-2", "plain-3", "cookie-1", "steps-1"]
        app.launchArguments = ["-uitest-reset", "-only-domains", sites.map { "\($0).fixture.test" }.joined(separator: ",")] + server.launchArguments
        app.launch()
        startRunNow(app)
        Thread.sleep(forTimeInterval: 2)
        XCUIDevice.shared.press(.home)
        Thread.sleep(forTimeInterval: 90)          // the run stops after the site in progress; nothing carries it on
        let sentWhileAway = server.sentSites.count
        XCTAssertLessThan(sentWhileAway, sites.count, "the run stopped while I was away: \(server.sentSites)")
        app.activate()
        let carryOn = app.alerts.buttons["Carry on"].firstMatch
        XCTAssertTrue(carryOn.waitForExistence(timeout: 20), "back in the app, I am asked whether to carry on")
        let asked = XCTAttachment(screenshot: app.screenshot()); asked.name = "asked"; asked.lifetime = .keepAlways; add(asked)
        XCTAssertEqual(server.sentSites.count, sentWhileAway, "nothing was sent before I answered")
        carryOn.tap()
        let done = app.buttons["run-report-done"]
        XCTAssertTrue(done.waitForExistence(timeout: 240), "carried on, the run finished and reported")
        let report = XCTAttachment(screenshot: app.screenshot()); report.name = "report"; report.lifetime = .keepAlways; add(report)
        // The site in progress when I left may have been cut off (and is then mine to finish); every other one is sent.
        XCTAssertGreaterThanOrEqual(Set(server.sentSites).count, sites.count - 1, "carried on, the sites left were sent: \(server.sentSites)")
    }

    /// As a user I want to tell the app I did a site by myself: it is marked done, and my list shows it.
    func testIMarkASiteDoneByHandAndItShowsAsDone() {
        let app = solveAndSend("noform-1")
        let mark = app.buttons["Mark as done"]
        XCTAssertTrue(mark.waitForExistence(timeout: 30), "I can mark the site done")
        mark.tap()
        let summary = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'noform-1.fixture.test'")).firstMatch
        XCTAssertTrue(summary.waitForExistence(timeout: 20), "the summary lists the site")
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "marked-done"; shot.lifetime = .keepAlways; add(shot)
        XCTAssertTrue(server.sentSites.isEmpty, "marking it done sent nothing: it was done by hand")
    }

    /// As a user I want to stop an automatic run part way and carry on later: what was already sent stays sent, and the next Run now sends only the rest.
    func testIStopTheRunPartWayAndRunNowCarriesOnWithOnlyWhatIsLeft() {
        let app = XCUIApplication()
        let sites = ["plain-1", "plain-2", "plain-3", "cookie-1", "tiles-1"].map { $0 + ".fixture.test" }.joined(separator: ",")
        app.launchArguments = ["-uitest-reset", "-only-domains", sites] + server.launchArguments
        app.launch()
        startRunNow(app)
        let stop = app.buttons["auto-stop"]
        XCTAssertTrue(stop.waitForExistence(timeout: 30), "a run in progress offers Stop")
        XCTAssertTrue(server.waitForSent(timeout: 60) { !$0.isEmpty }, "the run has begun sending")
        stop.tap()
        let rerun = app.buttons["auto-run-now"]
        let ended = NSPredicate(format: "exists == false")
        wait(for: [XCTNSPredicateExpectation(predicate: ended, object: stop)], timeout: 90)          // the sites in progress finish first
        XCTAssertTrue(rerun.waitForExistence(timeout: 10) && rerun.isEnabled, "the run stopped and Run now is offered again")
        let sentSoFar = server.sentSites
        XCTAssertFalse(sentSoFar.isEmpty)
        XCTAssertLessThan(sentSoFar.count, 5, "it stopped before the last site: \(sentSoFar)")
        let stoppedShot = XCTAttachment(screenshot: app.screenshot()); stoppedShot.name = "stopped"; stoppedShot.lifetime = .keepAlways; add(stoppedShot)

        rerun.tap()
        Thread.sleep(forTimeInterval: 25)
        let again = XCTAttachment(screenshot: app.screenshot()); again.name = "after-run-now-again"; again.lifetime = .keepAlways; add(again)
        XCTAssertTrue(server.waitForSent(timeout: 150) { Set($0).count == 5 }, "Run now carried on and sent the rest: \(server.sentSites)")
        XCTAssertEqual(server.sentSites.count, 5, "nothing already sent was sent a second time: \(server.sentSites)")
    }

    /// As a user I want a site that answers my request with an error to be reported as such: not counted as sent-and-done, with the page's own words and a
    /// screenshot of the error, so I can see what the site said.
    func testRunNowShowsTheErrorAPageAnsweredWithAndItsScreenshot() {
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-reset", "-only-domains", "errorpage-1.fixture.test"] + server.launchArguments
        app.launch()
        startRunNow(app)
        XCTAssertTrue(app.buttons["run-report-done"].waitForExistence(timeout: 120), "the run finished and reported")
        XCTAssertEqual(server.sentSites, ["fx_errorpage_1"], "the form was posted: \(server.requests)")
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "run-report-for-an-error"; shot.lifetime = .keepAlways; add(shot)
        let review = app.buttons["run-report-review"]
        XCTAssertTrue(app.scrollUntilExists(review))
        review.tap()
        let row = app.buttons["review-fx_errorpage_1"]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        let list = XCTAttachment(screenshot: app.screenshot()); list.name = "review-for-an-error"; list.lifetime = .keepAlways; add(list)
        row.tap()
        let said = app.descendants(matching: .any).matching(identifier: "site-page-said").firstMatch
        XCTAssertTrue(app.scrollUntilExists(said), "what the page said is shown")
        XCTAssertTrue(said.label.contains("Something went wrong"), "it shows the error the site gave: \(said.label)")
        XCTAssertTrue(app.scrollUntilExists(app.buttons["site-screenshot"]), "with a screenshot of the error")
    }

    /// As a user I want a wrong code to be reported as a failure, not as sent: the site answers "that code is not right", the app does not count the site as sent
    /// or done, and says what the page said so I can type the right code.
    func testAWrongEmailedCodeIsNotCountedAsSent() {
        let app = solveAndSend("code-1")
        let getCode = app.webViews.buttons["Email me a verification code"]
        XCTAssertTrue(getCode.waitForExistence(timeout: 30))
        var taps = 0
        while !server.requests.contains(where: { $0.path == "code" }) && taps < 6 { if getCode.isHittable { getCode.tap() }; Thread.sleep(forTimeInterval: 2); taps += 1 }
        let field = app.webViews.textFields["Verification code"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeTextChecked("000000")
        let start = Date()
        while !server.requests.contains(where: { $0.path == "rejected" }) && Date().timeIntervalSince(start) < 40 { Thread.sleep(forTimeInterval: 1) }
        XCTAssertTrue(server.requests.contains { $0.path == "rejected" }, "the app sent the form with the wrong code: \(server.requests)")
        Thread.sleep(forTimeInterval: 8)
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "wrong-code"; shot.lifetime = .keepAlways; add(shot)
        XCTAssertFalse(app.buttons["finish-done"].exists, "a rejected code is not a finished request")
        XCTAssertFalse(app.staticTexts["Sent."].exists, "and is not shown as sent")
        XCTAssertTrue(server.sentSites.isEmpty, "nothing was accepted by the broker")
    }
}
