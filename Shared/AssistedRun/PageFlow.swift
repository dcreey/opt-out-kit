import Foundation
import OptOutKitCore

enum SendStep: Equatable {
    case sent(awaitingEmail: Bool, moreForms: Bool), nextStep, handToPerson, checkAppeared(String), notConfirmed(SubmitOutcome), dryRun
}

@MainActor
enum PageFlow {
    static let nextStepMarker = "the form moved on to its next step"
    static let rejectedMarker = "rejected the automatic send"

    static func reloadThenRefill(reload: () -> Void, refill: () async -> Void, settle: UInt64 = 3_500_000_000) async {
        reload()
        try? await Task.sleep(nanoseconds: settle)
        await refill()
    }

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

    enum Watched: Equatable { case confirmed(awaitingEmail: Bool), notListed, newFormFilled, nothing }

    static func watch(_ page: AssistedPage, baseline: inout String, autoScrolls: inout Int, force: Bool = false, domChanged: Bool = false, question: SentQuestion? = nil) async -> Watched {
        if await page.userIsTyping() { return .nothing }
        let now = await page.pageText()
        guard !now.isEmpty, now != baseline || force else { return .nothing }
        let added = FormRun.newText(before: baseline, after: now)
        baseline = now
        let read = FormRun.classifyConfirmed(added)
        if read == .notListed { return .notListed }
        if case .submitted(let email) = read {
            if await page.awaitingCode() { return .nothing }
            if let question, await page.pressesSinceFill() == 0 {
                return await question.ask(awaitingEmail: email) ? .confirmed(awaitingEmail: email) : .nothing
            }
            return .confirmed(awaitingEmail: email)
        }
        if await page.adoptNewForm() { return .newFormFilled }
        if domChanged, autoScrolls < 2, FormRun.mentionsOptOutControl(added) { if await page.scrollToOptOut() { autoScrolls += 1 } }
        return .nothing
    }

    struct PressWatch {
        enum Look: Equatable { case wait, pressed, tell(String) }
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
