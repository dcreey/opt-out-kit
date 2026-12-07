import XCTest

extension XCUIApplication {
    /// The Sites tab shows only a few sites, so find one by search: the tab's search field opens the search screen, whose field takes the text.
    func searchSites(_ text: String) {
        let open = buttons["sites-search"]
        // Right after another screen was put away the tab can still be showing it: tapping the tab again brings its first screen back.
        // On a slow machine that can take more than one tap and a while: a run's report may still be closing, or a pushed screen still covering the tab.
        for _ in 0..<4 where !open.waitForExistence(timeout: 8) {
            // A run's summary sheet covers the tab bar (a tap on a tab does nothing then): close it first.
            let summary = buttons["summary-continue"]
            if summary.exists { summary.tapWhenHittable(); _ = summary.waitForNonExistence(timeout: 5) }
            tab("Sites", 1).tap()
        }
        if !open.exists { let shot = XCTAttachment(screenshot: screenshot()); shot.name = "no-sites-search"; shot.lifetime = .keepAlways; XCTContext.runActivity(named: "no search") { $0.add(shot) } }
        // What was on screen instead, in the failure itself (CI's screenshots need a sign-in to download; its annotations do not).
        let onScreen = open.waitForExistence(timeout: 10) ? "" : "selected tab: \(tabBars.buttons.allElementsBoundByIndex.filter(\.isSelected).map(\.label)); buttons: \(buttons.allElementsBoundByIndex.prefix(25).map { $0.identifier.isEmpty ? $0.label : $0.identifier }); texts: \(staticTexts.allElementsBoundByIndex.prefix(12).map(\.label))"
        XCTAssertTrue(open.exists, "the Sites tab shows its search. \(onScreen)")
        open.tap()
        let search = textFields["site-search-field"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        search.typeTextChecked(text)
    }
}

extension XCUIApplication {
    /// Opens the profile editor from the top bar. With a history (`-uitest-seed-history`) the "Welcome back" summary comes up a moment after launch and
    /// covers the button: a tap that landed under it came to nothing (2026-12-04 and 05, on a Mac's simulator). So the summary is closed first, and the
    /// button tapped again, up to three times, until the editor shows. On GitHub's runner a tap was lost a moment after launch and the test went on to scroll
    /// the main list (2026-12-06), so every test opens the editor here; a tap can also arrive seconds late, so it is tapped again only after 10 s.
    func openProfileEditor() {
        XCTAssertTrue(buttons["profile-button"].waitForExistence(timeout: 15), "the app opened")
        for _ in 0..<3 where !textFields["legal-first"].exists {
            if buttons["summary-continue"].exists { buttons["summary-continue"].tap() }
            buttons["profile-button"].tap()
            _ = textFields["legal-first"].waitForExistence(timeout: 10)
        }
    }

    /// With the profile editor open: fills the required details (legal name, current address and, for the owner, the email)
    /// with a made-up person. Pass `email: nil` for a relative's profile, which has no email field.
    func fillRequiredProfile(first: String = "Pat", last: String = "Example", street: String = "1 Main St", city: String = "Springfield",
                             state: String = "IL", zip: String = "62701", email: String? = "pat@example.com") {
        func type(_ id: String, _ text: String) {
            let f = textFields[id]
            var tries = 0
            while !f.exists && tries < 10 { swipeDown(); tries += 1 }       // the form may be scrolled down
            XCTAssertTrue(f.waitForExistence(timeout: 5), id)
            if (f.value as? String) == text { return }
            f.tap(); f.typeTextChecked(text)
        }
        type("legal-first", first); type("legal-last", last)
        type("current-street", street); type("current-city", city); chooseState(state); type("current-zip", zip)
        if let email { type("contact-email", email) }
    }
}

extension XCUIApplication {
    /// Chooses a state (two-letter code) in the profile editor's state menu.
    func chooseState(_ code: String) {
        let menu = buttons["current-state"].exists ? buttons["current-state"] : descendants(matching: .any)["current-state"]
        var tries = 0
        while !menu.exists && tries < 10 { swipeDown(); tries += 1 }
        XCTAssertTrue(menu.waitForExistence(timeout: 5), "current-state")
        if (menu.value as? String)?.contains(code) == true || menu.label.contains(code) { return }
        menu.tap()
        let item = descendants(matching: .any).matching(NSPredicate(format: "label ENDSWITH %@", "(\(code))")).firstMatch
        // A short menu (the keyboard is up) shows only the first states: scroll within it until the state is there.
        let first = descendants(matching: .any).matching(NSPredicate(format: "label ENDSWITH %@", "(AL)")).firstMatch
        var swipes = 0
        while !item.waitForExistence(timeout: 1) && swipes < 8 { (first.exists ? first : item).swipeUp(); swipes += 1 }
        XCTAssertTrue(item.waitForExistence(timeout: 5), "state \(code) in the menu")
        item.tap()          // the menu scrolls to it
    }

    /// On the walkthrough's email page (the sixth): types the required email address and continues.
    func enterOnboardingEmail(_ email: String = "pat@example.com") {
        let field = textFields["onboarding-email"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertFalse(buttons["onboarding-next"].isEnabled, "cannot go on without an email address")
        field.tap(); field.typeTextChecked(email)
        XCTAssertTrue(buttons["onboarding-next"].becomes("enabled == true"), "an email address lets the walkthrough go on")
        tapNextOnboarding()
        // The next page asks where the person lives (optional; the state is asked only for the United States); move past it.
        XCTAssertTrue(descendants(matching: .any)["onboarding-country"].waitForExistence(timeout: 5))
        tapNextOnboarding()
        // Then the terms page (accepting site terms for you); move past it without allowing anything.
        XCTAssertTrue(staticTexts["Accept site terms for you?"].waitForExistence(timeout: 5))
        tapNextOnboarding()
        // Then the advertising ID page, which can be passed without sharing it.
        XCTAssertTrue(buttons["adid-allow"].waitForExistence(timeout: 5) || staticTexts["adid-allowed"].exists)
        tapNextOnboarding()
    }

    /// From the automatic-protection page: on to the last page, which points to the Settings tab, and Start.
    func finishOnboarding() {
        tapNextOnboarding()
        XCTAssertTrue(staticTexts["Your settings are in Settings"].waitForExistence(timeout: 5), "the last page points to the Settings tab")
        buttons["onboarding-done"].tap()
    }
}

extension XCUIApplication {
    /// Scrolls a long list (the lazy SwiftUI List renders rows only near the screen) until the element exists.
    @discardableResult
    func scrollUntilExists(_ element: XCUIElement, maxSwipes: Int = 12) -> Bool {
        if element.waitForExistence(timeout: 2) { return true }          // the screen may still be appearing
        var n = 0
        while !element.waitForExistence(timeout: 0.5) && n < maxSwipes { swipeUp(); n += 1 }
        return element.exists
    }
}

extension XCUIApplication {
    /// Goes to the Sites tab, searches, and opens the task of a hand-written flow (spokeo, peopleconnect...).
    func openFlowTask(_ id: String, search: String? = nil) {
        tab("Sites", 1).tap()
        searchSites(search ?? id)
        let row = buttons["task-flow-\(id)"]
        XCTAssertTrue(row.waitForExistence(timeout: 10), "\(id) missing from the queue")
        row.tap()
    }

    /// Opens a flow's step cards (the guided walk-through screen) from its task page.
    func openFlowSteps(_ id: String) {
        openFlowTask(id)
        let open = buttons["open-flow"]
        XCTAssertTrue(open.waitForExistence(timeout: 5))
        open.tap()
    }
}

extension XCUIApplication {
    /// Every walkthrough page must be scrolled to its bottom before Next works: scrolls until it is enabled, then taps it.
    func tapNextOnboarding() {
        var swipes = 0
        while !buttons["onboarding-next"].isEnabled && swipes < 12 { swipeUp(); swipes += 1 }
        buttons["onboarding-next"].tap()
    }
}

extension XCUIApplication {
    /// After the walkthrough with automatic protection on: the profile gate asks for the legal name and current address (the email was given in
    /// the walkthrough). Fills them in, continues, and passes the question about earlier addresses.
    func completeProfileGate(city: String = "Springfield", state: String = "IL", zip: String = "62701") {
        XCTAssertTrue(buttons["profile-gate-continue"].waitForExistence(timeout: 10), "the profile is asked for next")
        fillRequiredProfile(city: city, state: state, zip: zip, email: nil)
        buttons["profile-gate-continue"].tap()
        let skip = buttons.matching(identifier: "profile-gate-skip-previous").firstMatch          // its alert lists the button twice
        if skip.waitForExistence(timeout: 3) { skip.tap() }
    }

    /// A page whose reading is required: Next stays off until its last line has been on screen. On a tall screen a short page is read at once.
    func assertNextWaitsForTheEnd(of lastLine: XCUIElement, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        let next = buttons["onboarding-next"]
        XCTAssertTrue(!next.isEnabled || lastLine.exists, "\(what): Next is on only once the end has been seen", file: file, line: line)
        var swipes = 0
        while !next.isEnabled && swipes < 12 { swipeUp(); swipes += 1 }
        XCTAssertTrue(next.isEnabled, "\(what): scrolling to the end unlocks Next", file: file, line: line)
    }
}

extension XCUIApplication {
    /// Sets a SwiftUI toggle row. The row flips only when its switch is tapped, and where the switch sits depends on the phone's width, so it taps the
    /// switch itself and, if that did not take, the right-hand end of the row.
    func setSwitch(_ toggle: XCUIElement, on: Bool, file: StaticString = #filePath, line: UInt = #line) {
        let want = on ? "1" : "0"
        if (toggle.value as? String) == want { return }
        let inner = toggle.switches.firstMatch
        (inner.exists ? inner : toggle).tap()
        // On GitHub's runner a tap can arrive 9 s after it was sent, and a switch can be unreadable while the page redraws. A second tap then turned the switch
        // back (2026-12-05), so it is tapped again only after a long wait, and only if it can be read and still has the old value.
        if !toggle.becomes("value == '\(want)'", within: 15), toggle.exists, (toggle.value as? String) == (on ? "0" : "1") {
            toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        }
        XCTAssertTrue(toggle.becomes("value == '\(want)'"), "the switch is \(on ? "on" : "off")", file: file, line: line)
    }
}

extension XCUIApplication {
    /// Launch arguments that keep a whole automatic run small for a release: a representative sample of 40 sites with a known form (some of every kind of site:
    /// `SiteSample`). The weekly end-to-end job sets OPTOUT_ALL_SITES=1 (TEST_RUNNER_OPTOUT_ALL_SITES for xcodebuild) to run the same tests over every site.
    static var fewSites: [String] { ProcessInfo.processInfo.environment["OPTOUT_ALL_SITES"] == "1" ? [] : ["-uitest-sites", "40"] }
}

extension XCUIElement {
    /// Whether the element comes to match `predicate` ("enabled == true", "label == 'Done'", "value == '1'") within `timeout`. What a tap changes shows a moment
    /// later on a slow machine: a test waits for it, never reads it at once.
    func becomes(_ predicate: String, within timeout: TimeInterval = 8) -> Bool {
        XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: predicate), object: self)], timeout: timeout) == .completed
    }

    /// Where the element came to rest on screen: the same valid frame twice in a row, a quarter second apart, within `timeout`; nil if it never did. A menu's items
    /// exist while the menu is closed or still opening, with no place on screen or a moving one ("Activation point invalid"; asking `isHittable` then fails
    /// the test too, on GitHub's slower runner).
    func restingFrame(within timeout: TimeInterval) -> CGRect? {
        let end = Date().addingTimeInterval(timeout)
        var last: CGRect?
        var reads = 0
        // At least two reads however long they take: on GitHub's simulator one read can take a second, and a short window that allowed only one never found
        // anything at rest.
        while Date() < end || reads < 2 {
            let f = currentFrame
            reads += 1
            if let f {
                if let l = last, l.equalTo(f) { return f }
                last = f
            } else { last = nil }
            Thread.sleep(forTimeInterval: 0.25)
        }
        return nil
    }

    /// Its frame when it has a real place on screen (a closed menu's items exist with none), else nil. One read.
    var currentFrame: CGRect? {
        guard exists else { return nil }
        let f = frame
        return !f.isNull && !f.isEmpty && f.minX.isFinite && f.minY.isFinite && f.width > 1 && f.height > 1 ? f : nil
    }

    /// Whether it shows on screen within `timeout` (one read is enough).
    func appearsOnScreen(within timeout: TimeInterval) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        repeat { if currentFrame != nil { return true }; Thread.sleep(forTimeInterval: 0.25) } while Date() < end
        return false
    }

    /// Taps the element where it came to rest. The spot, not the element: asking the element again can find it gone mid-animation, and XCTest's own hit
    /// point is "invalid" for a menu item on GitHub's slower simulator.
    @discardableResult
    func tapWhenResting(within timeout: TimeInterval) -> Bool {
        guard let f = restingFrame(within: timeout) else { return false }
        XCUIApplication().coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: f.midX, dy: f.midY)).tap()
        return true
    }

    /// Taps once the element can be tapped (`tapWhenResting`); fails the test if it never can.
    func tapWhenHittable(timeout: TimeInterval = 15, file: StaticString = #filePath, line: UInt = #line) {
        if !tapWhenResting(within: timeout) { XCTFail("\(self) never became tappable", file: file, line: line) }
    }
}

extension XCUIApplication {
    /// Opens `menu` and taps `item` in it. A tap that opens a menu can be lost on a slow machine (the item then never comes to rest on screen): the menu is
    /// opened again, up to three times. `until`, when given, says the item's tap took (a submenu opened, a screen changed); without it, one tap of the item is
    /// enough.
    func chooseMenuItem(_ menu: XCUIElement, _ item: XCUIElement, until done: (() -> Bool)? = nil, file: StaticString = #filePath, line: UInt = #line) {
        // Four tries, each waiting up to 10 s for the choice to take: on GitHub's slower simulator a submenu took longer than 5 s to open (2026-11-23).
        for _ in 0..<4 {
            if done?() == true { return }
            // The menu is opened only when its item is not on screen after a moment's wait: tapping the menu while it is open closes it again.
            if !item.appearsOnScreen(within: 2) { _ = menu.tapWhenResting(within: 10) }
            if item.tapWhenResting(within: 6) {
                guard let done else { return }
                let end = Date().addingTimeInterval(10)
                while Date() < end { if done() { return }; Thread.sleep(forTimeInterval: 0.25) }
            }
        }
        if done?() == true { return }
        // What was on screen, in the message (GitHub's runner shows only that) and as a picture.
        let shown = buttons.allElementsBoundByIndex.prefix(40).map { $0.identifier.isEmpty ? $0.label : $0.identifier }.joined(separator: ", ")
        let shot = XCTAttachment(screenshot: screenshot()); shot.name = "could-not-choose"; shot.lifetime = .keepAlways
        XCTContext.runActivity(named: "could not choose") { $0.add(shot) }
        XCTFail("could not choose \(item) from \(menu); buttons on screen: \(shown)", file: file, line: line)
    }
}

extension XCUIApplication {
    /// A tab by its name, or by its place when the tab bar names its buttons by their icons (GitHub's simulator showed "list.bullet", "magnifyingglass", ...).
    func tab(_ name: String, _ index: Int) -> XCUIElement {
        let named = tabBars.buttons[name]
        return named.exists ? named : tabBars.buttons.element(boundBy: index)
    }
}

extension UIImage {
    /// True when the picture has more than one colour in it: a page, not a blank (all white) or black one.
    var showsSomething: Bool {
        guard let cg = cgImage, let data = cg.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else { return false }
        let n = CFDataGetLength(data), step = max(4, (n / 4 / 2000) * 4)
        var seen = Set<UInt32>()
        var i = 0
        while i + 3 < n { seen.insert(UInt32(bytes[i]) << 16 | UInt32(bytes[i + 1]) << 8 | (UInt32(bytes[i + 2]) & 0xF0)); i += step }
        return seen.count > 8
    }
}
