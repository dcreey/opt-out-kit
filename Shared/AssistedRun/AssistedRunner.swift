import Foundation
import Combine
import OptOutKitCore

// MARK: Pages the runner drives

enum AssistedBlocker: Equatable { case terms, check(String), certify(String), choose(String) }

@MainActor
protocol AssistedPage: AnyObject {
    func blockers() async -> [AssistedBlocker]
    func refill() async
    func fillAgain() async
    func send() async -> SubmitOutcome
    func pageText() async -> String
    func adoptNewForm() async -> Bool
    func scrollToOptOut() async -> Bool
    func changed() async -> Bool
    func moreForms() async -> Bool
    func awaitingCode() async -> Bool
    func pressesSinceFill() async -> Int?
    func wholePage() async -> String
    func totalPresses() async -> Int?
    func pageErrors() async -> [String]
    func userIsTyping() async -> Bool
    var formsRemaining: Int { get }
    func close()
    func present()
    func waitUntilShown() async
}

extension AssistedPage { func fillAgain() async { await refill() }; func scrollToOptOut() async -> Bool { false }; func present() {}; func waitUntilShown() async {}; func pageText() async -> String { "" }; func adoptNewForm() async -> Bool { false }; func changed() async -> Bool { false }; func moreForms() async -> Bool { false }; func awaitingCode() async -> Bool { false }; func userIsTyping() async -> Bool { false }; func pressesSinceFill() async -> Int? { nil }; func pageErrors() async -> [String] { [] }; func totalPresses() async -> Int? { nil }; func wholePage() async -> String { "" }; var formsRemaining: Int { 0 } }

@MainActor
protocol AssistedDriver {
    func prepare(_ form: OptOutForm, plan: FillPlan) async -> AssistedPage?
    func prepare(_ form: OptOutForm, plan: FillPlan, listingURL: URL?) async -> AssistedPage?
    func prepareHeld(_ form: OptOutForm, plan: FillPlan, fillNothing: Bool) async -> AssistedPage?
    func openSearch(_ url: URL) async -> SearchPage?
    func failureReason(for form: OptOutForm) -> String?
    func discoveredEmail(for form: OptOutForm, siteDomain: String) -> String?
}

extension AssistedDriver {
    func prepareHeld(_ form: OptOutForm, plan: FillPlan, fillNothing: Bool) async -> AssistedPage? { await prepare(form, plan: plan) }
    func failureReason(for form: OptOutForm) -> String? { nil }
    func discoveredEmail(for form: OptOutForm, siteDomain: String) -> String? { nil }
    func prepare(_ form: OptOutForm, plan: FillPlan, listingURL: URL?) async -> AssistedPage? { await prepare(form, plan: plan) }
    func openSearch(_ url: URL) async -> SearchPage? { nil }
}

@MainActor
protocol SearchPage: AnyObject {
    func currentURL() -> URL?
    func close()
}

// MARK: The queue

@MainActor
final class AssistedRunner: ObservableObject {
    let sentQuestion = SentQuestion()
    struct Item: Identifiable {
        let entry: DirectoryEntry
        let form: OptOutForm
        let plan: FillPlan
        var fallbackForm: OptOutForm?
        var searchURL: URL?
        var emailOnly = false
        var blockWidget: Bool { Self.blockWidgetDomains.contains(entry.domain) }
        static let blockWidgetDomains: Set<String> = ["usatrace.com", "quickpeopletrace.com"]
        var perRecordForm: Bool { Self.perRecordDomains.contains(entry.domain) }
        static let perRecordDomains: Set<String> = ["open-public-records.com"]
        var mode: PageMode { entry.pageMode }
        var noReadableForm: Bool { !entry.hasKnownForm && !emailOnly }
        var handsOff: Bool { blockWidget || perRecordForm || mode != .form }
        var id: String { entry.id }
    }

    enum Phase: Equatable {
        case loading, pacing(Int), noForm, pickingListing
        case waitingForTerms, waitingForCertification, waitingForCheck, waitingForChoice(String)
        case sending, sent(awaitingEmail: Bool), needsMore(String), timedOut, manualSend, reviewing
    }

    @Published private(set) var index = 0
    // Manual objectWillChange avoids blinking open menus when polling assigns the same phase.
    private(set) var phase: Phase = .loading { willSet { if newValue != phase { objectWillChange.send() } } didSet { if phase != oldValue { phaseChanged?(phase) } } }
    var phaseChanged: ((Phase) -> Void)?
    private(set) var certification: String?

    nonisolated static func certificationNote(_ text: String?) -> String? {
        guard let text, text.range(of: "perjur|under oath|\\bsworn\\b|\\bswear\\b|penalt(y|ies)", options: [.regularExpression, .caseInsensitive]) != nil else { return nil }
        return Loc.t("The legal wording only means your details must be true. They are your own details, so ticking it puts you at no risk.")
    }
    @Published private(set) var page: AssistedPage?
    @Published private(set) var finished = false
    @Published private(set) var results: [String: AutoOptOutResult] = [:]
    let finishQuestion = FinishQuestion()
    var asksAboutFollowUp = false
    private var followUpAsked = false, emailStepFlagged = false
    func flagEmailStep() {
        emailStepFlagged = true; followUpAsked = true; finishQuestion.dismiss()
        if let item = current, case .submitted(false)? = results[item.id] { correct(item, to: .submitted(awaitingEmail: true)) }
    }
    @Published private(set) var notice: String?
    private var markedDone: AutoOptOutResult?
    @Published private(set) var emailOffer: DirectoryEntry?
    private var emailContinuation: CheckedContinuation<Void, Never>?
    private var reportedNotWorking = false, rescans = 0
    @Published private(set) var searchPage: SearchPage?
    @Published var previousNote: String?
    @Published private(set) var celebrate = 0
    @Published private(set) var pageForms = (current: 1, total: 1)
    @Published private(set) var emailFoundOnPage = false
    var noFormEntry: DirectoryEntry? { emailOffer ?? current?.entry }
    @Published private(set) var skippedCount = 0
    static let unloadable = "the page would not load, so it was skipped"
    static let noForm = "the site has no online opt-out form we can fill, and we have no email address for it, so it was skipped"
    static let heldForPerson = "waiting for you to finish in the page"
    @Published private(set) var sentAwaitingEmail = 0
    private var heldFallback = Set<Int>()
    private enum ListingChoice { case none, mine, notListed }
    private var listingChoice = ListingChoice.none
    var pressQuiet: TimeInterval = 10, watchInterval: TimeInterval = 12

    let items: [Item]
    private let driver: AssistedDriver
    private let onResult: (DirectoryEntry, AutoOptOutResult) -> Void
    private var preparing: [Int: Task<AssistedPage?, Never>] = [:]
    private var loadedPages = Set<Int>()
    private var skipFlag = false, emailedFlag = false, recordedEarly = false, goBack = false
    @Published private(set) var awaitingNext = false
    private var frontier = 0, autoScrolls = 0
    @Published private(set) var revisiting = false
    private var nextContinuation: CheckedContinuation<Void, Never>?
    var waitLimit: TimeInterval = 180, pollInterval: TimeInterval = 1, pauseAfterSent: TimeInterval = 1.8
    var autoSubmit: () -> Bool = { true }

    init(items: [Item], driver: AssistedDriver, onResult: @escaping (DirectoryEntry, AutoOptOutResult) -> Void) {
        self.items = items; self.driver = driver; self.onResult = onResult
    }

    var current: Item? { items.indices.contains(index) ? items[index] : nil }
    var sentCount: Int { results.values.filter { if case .submitted = $0 { return true } else { return false } }.count }

    func markDone() async {
        if awaitingNext { resumeNext(); return }
        let text = await page?.pageText() ?? ""
        if FormRun.finishIsCertain(text) || !asksAboutFollowUp && !FormRun.mentionsEmailFollowUp(text) { finishMarked(email: false); return }
        let site = current?.entry.domain ?? ""
        followUpAsked = true
        switch await finishQuestion.ask(site: site, pageSaidEmail: FormRun.mentionsEmailFollowUp(text), allowsNotYet: true) {
        case .done: finishMarked(email: false)
        case .emailFollows, .unsure: finishMarked(email: true)
        case .notYet: break
        }
    }

    private func askAboutFollowUp(_ item: Item, _ outcome: AutoOptOutResult) async -> AutoOptOutResult? {
        guard asksAboutFollowUp, !followUpAsked, !revisiting, case .submitted(false) = outcome else { return nil }
        followUpAsked = true
        let text = await page?.pageText() ?? ""
        if FormRun.finishIsCertain(text) { return nil }
        var answer = await finishQuestion.ask(site: item.entry.domain, pageSaidEmail: false, allowsNotYet: true)
        while answer == .notYet, !skipFlag {
            awaitingNext = true
            await withCheckedContinuation { nextContinuation = $0 }
            awaitingNext = false
            if skipFlag { break }
            answer = await finishQuestion.ask(site: item.entry.domain, pageSaidEmail: false, allowsNotYet: true)
        }
        return answer == .done ? nil : .submitted(awaitingEmail: true)
    }

    private func correct(_ item: Item, to result: AutoOptOutResult) {
        results[item.id] = result; sentAwaitingEmail += 1; onResult(item.entry, result)
    }
    private func finishMarked(email: Bool) {
        markedDone = .submitted(awaitingEmail: email); phase = .sent(awaitingEmail: email); resumeNext()
    }

    private func watch(_ page: AssistedPage, baseline: inout String, force: Bool = false, domChanged: Bool = false) async -> AutoOptOutResult? {
        var scrolls = autoScrolls
        let seen = await PageFlow.watch(page, baseline: &baseline, autoScrolls: &scrolls, force: force, domChanged: domChanged, question: sentQuestion)
        autoScrolls = scrolls
        switch seen {
        case .confirmed(let email): return .submitted(awaitingEmail: email)
        case .notListed: return .notListed
        case .newFormFilled: notice = Loc.t("A new form appeared and we filled it in. Check it."); return nil
        case .nothing: return nil
        }
    }

    func confirmListing() {
        guard let url = searchPage?.currentURL(), let search = current?.searchURL, GuidedFlow.isListing(url, searchedAt: search) else {
            notice = Loc.t("Tap your profile in the results first, so the page below is your own, then tap \"This is me\"."); return
        }
        notice = nil; listingChoice = .mine; resumeNext()
    }
    func notListed() { listingChoice = .notListed; resumeNext() }

    private func chooseListing(_ item: Item, search: URL) async -> (URL?, AutoOptOutResult?) {
        phase = .pickingListing; listingChoice = .none
        guard let sp = await driver.openSearch(search) else { return (nil, .failed("the search page would not load")) }
        searchPage = sp
        defer { sp.close(); searchPage = nil }
        while true {
            if skipFlag { return (nil, .needsYou("skipped")) }
            switch listingChoice {
            case .mine: if let u = sp.currentURL() { return (u, nil) }
            case .notListed: return (nil, .skippedNotListed)
            case .none: break
            }
            listingChoice = .none
            await withCheckedContinuation { nextContinuation = $0 }
        }
    }

    func finishByEmail() { emailedFlag = true; skip() }
    var canGoBack: Bool { index > 0 && !finished && !goingBack }
    @Published private(set) var goingBack = false

    private func dismissEmailOffer() {
        guard emailOffer != nil else { return }
        emailOffer = nil; emailContinuation?.resume(); emailContinuation = nil
    }

    func back() {
        guard canGoBack else { return }
        goBack = true; skipFlag = true; finishQuestion.dismiss()
        goingBack = true; index -= 1; phase = .loading
        resumeNext(); dismissEmailOffer()
    }

    func skip(reported: Bool = false) {
        sentQuestion.dismiss(); finishQuestion.dismiss()
        reportedNotWorking = reported; skipFlag = true; resumeNext(); dismissEmailOffer()
    }

    func answerEmailOffer(sent: Bool) {
        if !sent, phase == .noForm { return }
        if sent, let entry = emailOffer {
            celebrate += 1; results[entry.id] = .emailed; previousNote = nil
            onResult(entry, .emailed)
        }
        emailOffer = nil; emailContinuation?.resume(); emailContinuation = nil
    }

    // MARK: Spacing sends to one company's sites

    private static func family(_ item: Item) -> String? {
        item.form.fields.compactMap { f in f.name.firstIndex(of: "[").map { String(f.name[..<$0]) } }.first
    }
    private var lastSend: [String: Date] = [:]
    var familyGap: TimeInterval = 45
    private func noteSend(_ item: Item) { if let k = Self.family(item) { lastSend[k] = Date() } }
    private func paceIfNeeded(_ item: Item) async {
        guard let k = Self.family(item), let last = lastSend[k] else { return }
        var wait = familyGap - Date().timeIntervalSince(last)
        while wait > 0, !skipFlag, markedDone == nil {
            phase = .pacing(Int(wait.rounded(.up)))
            try? await Task.sleep(nanoseconds: UInt64(min(1, wait) * 1_000_000_000))
            wait = familyGap - Date().timeIntervalSince(last)
        }
    }

    private func waitForEmail(_ item: Item) async {
        phase = .noForm; page = nil; emailOffer = item.entry
        await withCheckedContinuation { emailContinuation = $0 }
        emailOffer = nil
        if skipFlag { record(item, .needsYou("skipped")) }
    }

    private func offerEmailIfNeeded(_ item: Item, _ result: AutoOptOutResult) async {
        if !goBack, !revisiting, offersEmail(result, item.entry) {
            emailOffer = item.entry
            await withCheckedContinuation { emailContinuation = $0 }
        }
        reportedNotWorking = false
    }

    private func offersEmail(_ result: AutoOptOutResult, _ entry: DirectoryEntry) -> Bool {
        guard entry.contactEmail != nil else { return false }
        switch result {
        case .failed, .rejected, .challenged: return true
        case .needsYou(let why): return why != "skipped" || reportedNotWorking
        default: return false
        }
    }
    func next() { resumeNext() }
    private func resumeNext() { sentQuestion.dismiss(); nextContinuation?.resume(); nextContinuation = nil }

    private func prepare(_ i: Int) {
        guard items.indices.contains(i), preparing[i] == nil, items[i].searchURL == nil else { return }
        let item = items[i]
        preparing[i] = Task {
            defer { loadedPages.insert(i) }
            if item.noReadableForm || item.mode == .showsOnly { return await driver.prepareHeld(item.form, plan: item.plan, fillNothing: item.mode == .showsOnly) }
            if let page = await driver.prepare(item.form, plan: item.plan) { return page }
            return await item.fallbackForm.asyncMap { await driver.prepare($0, plan: item.plan) }
        }
    }

    func run() async {
        var i = 0
        while items.indices.contains(i) {
            revisiting = i < frontier
            if !revisiting { frontier = i }
            await process(i)
            if goBack { goBack = false; forget(i); forget(i - 1); i -= 1 } else { i += 1 }
        }
        finished = true
    }

    private func forget(_ i: Int) { preparing[i] = nil; loadedPages.remove(i) }

    private func process(_ i: Int) async {
        heldFallback.remove(i); index = i; phase = .loading; skipFlag = false; emailedFlag = false; recordedEarly = false; awaitingNext = false; emailFoundOnPage = false; autoScrolls = 0; page = nil; markedDone = nil; followUpAsked = false; emailStepFlagged = false; notice = nil; listingChoice = .none
        if revisiting { notice = Loc.t("You came back to this site. Nothing is sent unless you do it yourself.") }
        if items[i].emailOnly { goingBack = false; await waitForEmail(items[i]); return }
        if let search = items[i].searchURL {
            goingBack = false
            let (listing, early) = await chooseListing(items[i], search: search)
            if let early { record(items[i], early); await offerEmailIfNeeded(items[i], early); return }
            phase = .loading
            preparing[i] = Task { defer { loadedPages.insert(i) }; return await driver.prepare(items[i].form, plan: items[i].plan, listingURL: listing) }
        } else { prepare(i) }
        while !loadedPages.contains(i), !skipFlag { try? await Task.sleep(nanoseconds: UInt64(min(pollInterval, 0.1) * 1_000_000_000)) }
        if !loadedPages.contains(i), skipFlag {
            let loading = preparing[i]
            Task { await loading?.value?.close() }
            record(items[i], .needsYou("skipped"))
            await offerEmailIfNeeded(items[i], .needsYou("skipped"))
            return
        }
        var firstTry = await preparing[i]?.value
        if firstTry == nil, driver.failureReason(for: items[i].form) == "noform", items[i].entry.contactEmail == nil, driver.discoveredEmail(for: items[i].form, siteDomain: items[i].entry.domain) == nil,
           let held = await driver.prepareHeld(items[i].form, plan: items[i].plan, fillNothing: items[i].mode == .showsOnly) {
            firstTry = held; heldFallback.insert(i)
        }
        guard let ready = firstTry else {
            goingBack = false
            let noForm = driver.failureReason(for: items[i].form) == "noform"
            if noForm, items[i].entry.contactEmail != nil { await waitForEmail(items[i]); return }
            if noForm, let found = driver.discoveredEmail(for: items[i].form, siteDomain: items[i].entry.domain) {
                var entry = items[i].entry; entry.contactEmail = found
                emailFoundOnPage = true
                await waitForEmail(AssistedRunner.Item(entry: entry, form: items[i].form, plan: items[i].plan)); return
            }
            let refusedOrGone = driver.failureReason(for: items[i].form).flatMap { [FormRun.pageRefused, FormRun.pageGone].contains($0) ? $0 : nil }
            let why = noForm ? Self.noForm : refusedOrGone ?? Self.unloadable
            record(items[i], .needsYou(why))
            await offerEmailIfNeeded(items[i], .needsYou(why))
            return
        }
        ready.present() // Must move out of hidden window before SwiftUI mounts it.
        page = ready; goingBack = false
        await ready.waitUntilShown()
        pageForms = (1, 1 + ready.formsRemaining)
        prepare(i + 1)

        var outcome: AutoOptOutResult?
        var sentForms = 0, sentEmail = false, forceManual = false, attempts = 0
        var baseline = await ready.pageText()
        while outcome == nil, attempts < 3 {
            attempts += 1
            var waited: TimeInterval = 0, sinceWatch: TimeInterval = 0
            while true {
                if skipFlag { outcome = .needsYou("skipped"); break }
                if let done = markedDone { outcome = done; break }
                let blockers = revisiting || forceManual ? [] : await ready.blockers()
                if blockers.isEmpty { break }
                if blockers.contains(.terms) { phase = .waitingForTerms }
                else if let said = blockers.compactMap({ if case .certify(let s) = $0 { return s } else { return nil } }).first { certification = said; phase = .waitingForCertification }
                else if let pick = blockers.compactMap({ if case .choose(let what) = $0 { return what } else { return nil } }).first { phase = .waitingForChoice(pick) }
                else { phase = .waitingForCheck }
                try? await Task.sleep(nanoseconds: UInt64(pollInterval * 1_000_000_000))
                waited += pollInterval; sinceWatch += pollInterval
                let moved = await ready.changed()
                if moved { rescans = 3 }
                let force = rescans > 0; if force { rescans -= 1 }
                if moved || force || sinceWatch >= watchInterval {
                    sinceWatch = 0
                    if let hit = await watch(ready, baseline: &baseline, force: force, domChanged: moved) {
                        outcome = hit
                        if case .submitted(let email) = hit {
                            phase = .sent(awaitingEmail: email)
                        } else if hit == .notListed {
                            phase = .needsMore(AutoOptOut.noRecordFound)
                        } else { break }
                        if !autoSubmit() {
                            holdAfterDetected(items[i], hit)
                            await withCheckedContinuation { nextContinuation = $0 }
                            awaitingNext = false
                        }
                        break
                    }
                }
                if waited > waitLimit { phase = .timedOut; outcome = .needsYou("timed out waiting for the check"); break }
            }
            if outcome != nil { break }
            if !revisiting { await paceIfNeeded(items[i]) }
            if skipFlag { outcome = .needsYou("skipped"); break }
            if let done = markedDone { outcome = done; break }
            phase = .sending
            await ready.refill()
            if !revisiting { noteSend(items[i]) }
            let manual = !revisiting && !items[i].handsOff && !heldFallback.contains(i) && (!autoSubmit() || forceManual)
            let step: SendStep = items[i].handsOff || heldFallback.contains(i) || revisiting || manual ? .notConfirmed(.failed(Self.heldForPerson)) : await PageFlow.sendOnce(ready)
            switch step {
            case .sent(let email, let more):
                sentForms += 1; sentEmail = sentEmail || email
                if more { pageForms.current += 1; phase = .loading; attempts = 0; continue }
                phase = .sent(awaitingEmail: sentEmail); outcome = .submitted(awaitingEmail: sentEmail)
            case .handToPerson:
                forceManual = true; notice = Loc.t("The site's human check did not accept an automatic send. Press its Submit button yourself.")
                continue
            case .nextStep, .checkAppeared: continue
            case .notConfirmed(let answer):
                let why: String = { switch answer { case .rejected(let w), .failed(let w), .challenged(let w): return w; case .notListed: return AutoOptOut.noRecordFound; default: return "no confirmation" } }()
                phase = revisiting ? .reviewing : manual ? .manualSend : .needsMore(why)
                outcome = sentForms > 0 ? .submitted(awaitingEmail: sentEmail) : why == AutoOptOut.rateLimited || manual ? .needsYou(manual ? "you sent it yourself and we saw no confirmation" : why) : .failed(why)
                if answer == .notListed, sentForms == 0 { outcome = .notListed }
                var watched = await ready.pageText()
                let pressTotal = await ready.totalPresses() ?? 0
                var press = PageFlow.PressWatch(presses: pressTotal - (await ready.pressesSinceFill() ?? 0))
                let watcher = Task { @MainActor [weak self] in
                    var idle: TimeInterval = 0
                    while !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: UInt64((self?.pollInterval ?? 1) * 1_000_000_000))
                        guard !Task.isCancelled, let self else { return }
                        idle += self.pollInterval
                        switch await press.look(ready, after: self.pollInterval, quiet: self.pressQuiet) {
                        case .pressed: self.notice = nil
                        case .tell(let words): self.notice = words
                        case .wait: break
                        }
                        let moved = await ready.changed()
                        if moved { self.rescans = 3 }
                        let force = self.rescans > 0; if force { self.rescans -= 1 }
                        guard moved || force || idle >= self.watchInterval else { continue }
                        idle = 0
                        if let hit = await self.watch(ready, baseline: &watched, force: force, domChanged: moved) {
                            self.markedDone = hit
                            if case .submitted(let email) = hit { self.phase = .sent(awaitingEmail: email) }
                            else if hit == .notListed { self.phase = .needsMore(AutoOptOut.noRecordFound) }
                            else { self.resumeNext(); return }
                            if self.autoSubmit() { self.resumeNext() } else { self.holdAfterDetected(self.items[i], hit) }
                            return
                        }
                    }
                }
                await withCheckedContinuation { nextContinuation = $0 }
                watcher.cancel(); awaitingNext = false
                if let done = markedDone { outcome = done }
            case .dryRun: outcome = .dryRunReady
            }
        }
        var final = outcome ?? .challenged("the check came back")
        if emailedFlag { if case .submitted = final {} else { final = .needsYou("skipped") } }
        if recordedEarly {
            if let asked = await askAboutFollowUp(items[i], final) { final = asked; correct(items[i], to: asked) }
        } else {
            if let asked = await askAboutFollowUp(items[i], final) { final = asked }
            record(items[i], final)
            await offerEmailIfNeeded(items[i], final)
            if case .submitted? = outcome { try? await Task.sleep(nanoseconds: UInt64(pauseAfterSent * 1_000_000_000)) }
        }
        ready.close(); page = nil
    }

    private func holdAfterDetected(_ item: Item, _ hit: AutoOptOutResult) {
        record(item, hit); recordedEarly = true; awaitingNext = true
    }

    private func record(_ item: Item, _ result: AutoOptOutResult) {
        var result = result
        if goBack { return }
        if revisiting { switch result { case .submitted, .emailed: break; default: return } }
        if emailedFlag, case .needsYou("skipped") = result { result = .emailed; celebrate += 1; emailedFlag = false }
        if emailStepFlagged, case .submitted(false) = result { result = .submitted(awaitingEmail: true) }
        results[item.id] = result
        switch result {
        case .submitted(let email): celebrate += 1; previousNote = nil; if email { sentAwaitingEmail += 1 }
        case .failed(let why), .rejected(let why), .challenged(let why):
            previousNote = Loc.f("%@ was not sent: %@.", item.entry.domain, why)
        case .needsYou(let why) where why != "skipped": previousNote = Loc.f("%@ was not sent: %@.", item.entry.domain, why); if why == Self.unloadable || why == Self.noForm { skippedCount += 1 }
        default: previousNote = nil
        }
        if case .needsYou("skipped") = result { skippedCount += 1 }
        onResult(item.entry, result)
    }
}

private extension Optional {
    func asyncMap<T>(_ f: (Wrapped) async -> T?) async -> T? {
        guard let self else { return nil }
        return await f(self)
    }
}
