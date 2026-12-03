import Foundation
import OptOutKitCore

/// What one press of a page's send button turned out to be. Every flow (Solve and send, Email links, the monthly run, the guide) reads a send the same way,
/// through `PageFlow.sendOnce`, and only differs in what it does next: wait for the person, give up on this site, or go on to another site.
enum SendStep: Equatable {
    /// This form went through. `moreForms`: another opt-out form on the same page is now filled in and ready.
    case sent(awaitingEmail: Bool, moreForms: Bool)
    /// The form moved on to its next step (Next, then Submit): fill it and press again.
    case nextStep
    /// The page's human check refuses a scripted press (a score-based reCAPTCHA): only the person's own press can get past it.
    case handToPerson
    /// A check or a prompt came up after pressing: the person clears it and the send is tried again.
    case checkAppeared(String)
    /// Pressed, and the page did not say it went through (an error, or no confirmation wording).
    case notConfirmed(SubmitOutcome)
    /// A dry run: filled, nothing sent.
    case dryRun
}

@MainActor
enum PageFlow {
    static let nextStepMarker = "the form moved on to its next step"
    static let rejectedMarker = "rejected the automatic send"

    /// "Refresh the page" in every flow: a form that fails and asks for a refresh is reloaded, then the person's details are put back once the page has settled.
    static func reloadThenRefill(reload: () -> Void, refill: () async -> Void, settle: UInt64 = 3_500_000_000) async {
        reload()
        try? await Task.sleep(nanoseconds: settle)
        await refill()
    }

    /// Presses send on the page's current form and says what that was.
    static func sendOnce(_ page: AssistedPage) async -> SendStep {
        switch await page.send() {
        case .submitted(let email): return .sent(awaitingEmail: email, moreForms: await page.moreForms())
        case .challenged(let why):
            if why == nextStepMarker { return .nextStep }
            if why.contains(rejectedMarker) { return .handToPerson }
            return .checkAppeared(why)
        case .filledNotSubmitted: return .dryRun
        case let other: return .notConfirmed(other)
        }
    }

    /// What reading the page found since the last look.
    /// `notListed`: the site's search, which the person ran by pressing the page's own button (after ticking its human check), found no record of them.
    enum Watched: Equatable { case confirmed(awaitingEmail: Bool), notListed, newFormFilled, nothing }

    /// Reads what is on screen. A confirmation the person caused (they pressed the page's own button) is the result. Otherwise the screen changed: a new privacy form
    /// may have appeared (a window opened, the next step), which is filled in; or an opt-out button came into view, which is scrolled to (at most twice per site, and
    /// never for the person's own scrolling).
    static func watch(_ page: AssistedPage, baseline: inout String, autoScrolls: inout Int, force: Bool = false, domChanged: Bool = false, question: SentQuestion? = nil) async -> Watched {
        // The person has the cursor in a box: no reading that could fill, click or scroll. The change is looked at once they are done, since the baseline is not moved.
        if await page.userIsTyping() { return .nothing }
        let now = await page.pageText()
        // A form that opens with an animation may still be collapsed on the first look, so after a change the page is read again a few times even when the text is the same.
        guard !now.isEmpty, now != baseline || force else { return .nothing }
        let added = FormRun.newText(before: baseline, after: now)
        baseline = now
        let read = FormRun.classifyConfirmed(added)
        // "No data was found, try other criteria": nothing to opt out of. Only a search shows it, so it follows a press (the person's own, often after a human check).
        if read == .notListed { return .notListed }
        if case .submitted(let email) = read {
            // A verification code still to type is the next step of the form, not the end of it.
            if await page.awaitingCode() { return .nothing }
            // Nothing the person pressed since the fill: the site may have shown this by itself, so they are asked rather than assumed to have sent it.
            if let question, await page.pressesSinceFill() == 0 {
                return await question.ask(awaitingEmail: email) ? .confirmed(awaitingEmail: email) : .nothing
            }
            return .confirmed(awaitingEmail: email)
        }
        if await page.adoptNewForm() { return .newFormFilled }
        if domChanged, autoScrolls < 2, FormRun.mentionsOptOutControl(added) { if await page.scrollToOptOut() { autoScrolls += 1 } }
        return .nothing
    }

    /// Watches the person's presses on the page's own button. `quiet` seconds after one with no confirmation (a confirmation ends the watch first), the page is
    /// read for an error message anywhere on it, which the screen shows (a form often names the refused box beside it, far above the button); with none, and the
    /// screen unchanged, the screen says nothing happened (2026-12-03: MissionWired's HubSpot form did nothing at all on the person's press, as when a VPN or
    /// content blocker stops the form's own request).
    struct PressWatch {
        enum Look: Equatable { case wait, pressed, tell(String) }
        /// The page's press total last seen (`AssistedPage.totalPresses`).
        var presses: Int
        private var since: TimeInterval?
        private var textAtPress = ""
        init(presses: Int) { self.presses = presses }

        mutating func look(_ page: AssistedPage, after step: TimeInterval, quiet: TimeInterval) async -> Look {
            if let n = await page.totalPresses(), n > presses {
                presses = n; since = 0; textAtPress = await page.wholePage(); return .pressed
            }
            guard let s = since else { return .wait }
            since = s + step
            guard s + step >= quiet else { return .wait }
            since = nil
            if let error = await page.pageErrors().first {
                return .tell(Loc.f("The page says: \"%@\". Fix that in the page (it may be further up) and press its button again.", error))
            }
            guard await page.wholePage() == textAtPress else { return .wait }
            return .tell(Loc.t("Nothing happened when you pressed the page's button. A VPN or content blocker can stop a site's form: try again with it off, write the email instead, or tap Mark as done if you are sure it went."))
        }
    }
}
