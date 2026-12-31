import SwiftUI
import OptOutKitCore

@MainActor
protocol GuidedPage: AnyObject {
    // Untyped to keep WebKit out of Shared/ (Mac tests crash on Published<WKWebView?>).
    var webView: AnyObject? { get }
    func load(_ url: URL) async
    func currentURL() -> URL?
    func visibleText() async -> String
    func fill(_ values: [FieldValue]) async -> Int
    func scanAndFill(person: Person) async -> Int
    func fillAgain(person: Person) async -> Int
    func blockers() async -> [AssistedBlocker]
    func send(_ values: [FieldValue]) async -> SubmitOutcome
    func close()
}

extension GuidedPage {
    func fillAgain(person: Person) async -> Int { await scanAndFill(person: person) }
    func scanAndFill(person: Person) async -> Int { 0 }
    func use(person: Person) {}
}

@MainActor
protocol GuidedPageMaker { func make() -> GuidedPage }

@MainActor
final class GuidedRunner: ObservableObject {
    enum Ending: Equatable { case finished, cancelled, reported(IssueKind) }

    @Published private(set) var flow: GuidedFlow
    private(set) var status: String? { willSet { if newValue != status { objectWillChange.send() } } }
    @Published private(set) var ending: Ending?
    @Published private(set) var webView: AnyObject?

    let siteName: String
    let finishQuestion = FinishQuestion()
    var asksAboutFollowUp = false
    private var emailStepFlagged = false
    func flagEmailStep() { emailStepFlagged = true; finishQuestion.dismiss() }
    var siteID: String { flow.plan.siteID }

    private func emailAfterSend(_ email: Bool) async -> Bool? {
        if email || emailStepFlagged { return true }
        guard asksAboutFollowUp else { return false }
        if FormRun.finishIsCertain(await page.visibleText()) { return false }
        switch await finishQuestion.ask(site: siteName, pageSaidEmail: false, allowsNotYet: true) {
        case .done: return false
        case .emailFollows, .unsure: return true
        case .notYet: return nil
        }
    }

    private func confirmSubmitted(_ saidEmail: Bool) async {
        guard let email = await emailAfterSend(saidEmail) else {
            forceManual = true; manualBaseline = await page.visibleText()
            status = Loc.t("Finish it in the page. We will notice the confirmation, or tap Next step.")
            return
        }
        onSent(.submitted(awaitingEmail: email))
        status = email ? Loc.t("Sent. Check your email for a link.") : "Sent."
        apply(.formSent(awaitingEmail: email))
    }

    private let page: GuidedPage
    private var fillValues: [FieldValue]
    private let person: Person
    private let onStepCompleted: (Int) -> Void
    var autoSubmit: () -> Bool = { true }
    private var manualBaseline: String?
    private var forceManual = false
    private let onSent: (AutoOptOutResult) -> Void
    private let onIssue: (IssueKind) -> Void
    private let healer: (() async -> URL?)?
    private var triedHealing = false, started = false
    private var openedSteps = Set<Int>()
    private var lastURL: URL?, filledFor: URL?, scannedFor: URL?
    var pollInterval: TimeInterval = 1

    init(plan: GuidedPlan, resumeAt: Int = 0, person: Person, fillValues: [FieldValue] = [], page: GuidedPage,
         onStepCompleted: @escaping (Int) -> Void = { _ in }, onSent: @escaping (AutoOptOutResult) -> Void = { _ in },
         onIssue: @escaping (IssueKind) -> Void = { _ in }, healer: (() async -> URL?)? = nil) {
        var f = GuidedFlow(plan: plan)
        if resumeAt > 0 { f.resume(at: resumeAt) }
        self.flow = f; self.siteName = plan.siteName; self.person = person; self.fillValues = fillValues
        self.page = page; self.onStepCompleted = onStepCompleted; self.onSent = onSent; self.onIssue = onIssue; self.healer = healer
        self.webView = page.webView
        page.use(person: person)
    }

    func next() {
        let before = flow.index
        apply(.nextTapped); status = nil
        if case .pickListing? = flow.plan.steps.indices.contains(before) ? flow.plan.steps[before].action : nil {
            if flow.index == before { status = Loc.t("Open your own listing in the page first, then tap \"This is my listing\".") }
            else if let listing = flow.chosenListing {
                fillValues += flow.plan.listingFields.map { FieldValue(name: $0, type: "url", candidates: [listing.absoluteString], label: "") }
            }
        }
    }
    func back() { apply(.backTapped); status = nil }

    func fillAgain() {
        Task {
            status = Loc.t("Looking for the form…")
            var filled = await page.fillAgain(person: person)
            if filled == 0, !fillValues.isEmpty { filled = await page.fill(fillValues) }
            status = filled > 0 ? Loc.t("Your details are filled in again.") : Loc.t("Could not find the form's fields on this page. Fill it in yourself, then tap Next step.")
        }
    }
    func cancel() { finish(.cancelled) }
    func report(_ kind: IssueKind) {
        if kind == .brokenLink, healer != nil, !triedHealing {
            Task { if await healAndReload() { return }; onIssue(kind); finish(.reported(kind)) }
            return
        }
        onIssue(kind); finish(.reported(kind))
    }

    @discardableResult
    private func healAndReload() async -> Bool {
        triedHealing = true
        status = Loc.t("This link looks broken. Looking for the new page…")
        guard let healer, let url = await healer() else {
            status = Loc.t("The opt-out page has moved and we could not find the new one. You will need to find it yourself on the site; the steps below still apply.")
            return false
        }
        await page.load(url)
        lastURL = page.currentURL(); filledFor = nil
        status = Loc.t("The page had moved. We found the new one and loaded it.")
        apply(.pageLoaded(lastURL))
        return true
    }

    private func looksBroken() async -> Bool {
        let text = await page.visibleText()
        return LinkRules.isErrorPage(PageSnapshot(url: page.currentURL() ?? URL(string: "https://invalid.example")!, status: nil, title: String(text.prefix(120)), text: text))
    }

    func copyCurrent() {
        guard case .copy(let field)? = flow.current?.action else { return }
        guard let value = person.value(for: field) else {
            status = Loc.f("Your %@ is not on your profile yet. Add it later, or tap Next step.", Describe.field(field).lowercased())
            return
        }
        AppPlatformHolder.current.copyToClipboard(value, forSeconds: 60)
        status = Loc.t("Copied. Paste it into the form. It clears in a minute.")
        apply(.copied)
    }

    func run() async {
        guard !started else { return }
        started = true
        if case .openPage(let url)? = flow.current?.action, let stepID = flow.current?.id { await page.load(url); openedSteps.insert(stepID) }
        else if case .pickListing(let search)? = flow.current?.action { await page.load(search) }
        else if let url = firstURL { await page.load(url) }
        webView = page.webView; lastURL = page.currentURL()
        if healer != nil, await looksBroken() { _ = await healAndReload() } else { apply(.pageLoaded(lastURL)) }
        if case .pickListing? = flow.current?.action { apply(.searchLanded(page.currentURL())) }
        while ending == nil, !flow.isFinished {
            try? await Task.sleep(nanoseconds: UInt64(pollInterval * 1_000_000_000))
            guard ending == nil else { break }
            await tick()
        }
        if flow.isFinished, ending == nil { finish(.finished) }
    }

    private var firstURL: URL? { flow.plan.steps.lazy.compactMap { if case .openPage(let u) = $0.action { u } else { nil } }.first }

    private func tick() async {
        let url = page.currentURL()
        if url != lastURL { lastURL = url; filledFor = nil; apply(.url(url)) }
        guard let step = flow.current else { return }
        apply(.text(await page.visibleText()))
        guard flow.current?.id == step.id else { return }

        switch step.action {
        case .openPage(let target):
            if !openedSteps.contains(step.id) {
                openedSteps.insert(step.id)
                if page.currentURL()?.absoluteString != target.absoluteString { await page.load(target); lastURL = page.currentURL(); filledFor = nil; apply(.pageLoaded(lastURL)) }
            }
        case .autofill:
            if fillValues.isEmpty {
                if scannedFor != url {
                    scannedFor = url; status = Loc.t("Looking for the opt-out form…")
                    if await page.scanAndFill(person: person) > 0 { filledFor = url; status = Loc.t("Your details are filled in. Check them, solve any check and submit it."); apply(.formFilled) }
                    else { status = Loc.t("Could not find the form's fields on this page. Fill it in yourself, then tap Next step.") }
                }
            } else if filledFor != url {
                if await page.fill(fillValues) > 0 { filledFor = url; status = Loc.t("Your details are filled in."); apply(.formFilled) }
                else { status = Loc.t("Could not find the form's fields on this page. Fill it in yourself, then tap Next step.") }
            }
        case .clearBlockers:
            if filledFor != url { _ = await page.fill(fillValues); filledFor = url }
            let blockers = await page.blockers()
            if blockers.isEmpty { apply(.blockersCleared) } else { status = describe(blockers) }
        case .send where !autoSubmit() || forceManual:
            let now = await page.visibleText()
            guard let base = manualBaseline else { manualBaseline = now; status = Loc.t("Your details are filled in. Press the page's own button yourself; we will notice the confirmation, or tap Next step."); break }
            if case .submitted(let said) = FormRun.classifyConfirmed(FormRun.newText(before: base, after: now)) { await confirmSubmitted(said) }
        case .send:
            _ = await page.fill(fillValues)
            switch await page.send(fillValues) {
            case .submitted(let said): await confirmSubmitted(said)
            case .challenged(let why) where why.contains(PageFlow.rejectedMarker):
                forceManual = true; manualBaseline = nil
                status = Loc.t("The site's human check did not accept an automatic send. Press its Submit button yourself.")
            case .challenged(let why): status = Loc.f("The site wants another check: %@. Solve it and we will send again.", why)
            case .rejected(let why), .failed(let why):
                status = Loc.f("We could not confirm it was sent (%@). Finish it yourself in the page, then tap Next step.", why)
            case .filledNotSubmitted: break
            case .notListed: status = Loc.t("The site found no record of you, so there is nothing to opt out of here. Tap Next step.")
            }
        default: break
        }
    }

    private func describe(_ blockers: [AssistedBlocker]) -> String {
        if blockers.contains(.terms) { return Loc.t("Read and accept this site's terms yourself, then solve the check.") }
        if blockers.contains(where: { if case .certify = $0 { return true } else { return false } }) { return Loc.t("Tick the confirmation box yourself if it is true, then solve the check.") }
        return Loc.t("Solve the check in the page. We will send it after.")
    }

    private func apply(_ event: GuidedEvent) {
        let before = flow.current?.id
        if let done = flow.apply(event) {
            onStepCompleted(done)
            if flow.autoCompleted.contains(done) { status = Loc.f("Step %@ done: we saw you finish it.", done + 1) }
        }
        if flow.isFinished, ending == nil, before != nil { finish(.finished) }
    }

    func finishedInBrowser() { finish(.finished) }

    private func finish(_ e: Ending) {
        guard ending == nil else { return }
        ending = e; page.close()
    }
}
