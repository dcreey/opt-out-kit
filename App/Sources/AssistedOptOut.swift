import SwiftUI
import MessageUI
import WebKit
import OptOutKitCore

@MainActor
final class WebSearchPage: SearchPage {
    private let session: WebViewSession
    private(set) var webView: WKWebView?
    init(session: WebViewSession) { self.session = session; webView = session.presentable() }
    func currentURL() -> URL? { session.webView.url }
    func close() { session.close() }
}

@MainActor
struct WebAssistedDriver: AssistedDriver {
    var htmlOverride: String?
    private static var reasons: [String: String] = [:]
    private static var foundEmails: [String: [String]] = [:]
    func failureReason(for form: OptOutForm) -> String? { Self.reasons[form.page.absoluteString] }
    func discoveredEmail(for form: OptOutForm, siteDomain: String) -> String? {
        Self.foundEmails[form.page.absoluteString].flatMap { ContactEmailPicker.best($0, pageHost: form.page.host ?? "", siteDomain: siteDomain) }
    }
    var person: Person?
    var advertisingID: String?
    var termsPolicy: TermsPolicy?
    var showsPagesToPerson = false

    static func signature(_ form: LiveForm) -> String { form.fields.filter(\.visible).map { $0.label + "/" + $0.type }.joined(separator: "|") }

    func openSearch(_ url: URL) async -> SearchPage? {
        let session = WebViewSession.make()
        do { try await session.load(URLRequest(url: url)) } catch { session.close(); return nil }
        await session.settlePage(maxWait: 8)
        _ = await session.denyCookies()
        await session.hideConsentOverlays()
        return WebSearchPage(session: session)
    }

    func prepare(_ form: OptOutForm, plan: FillPlan) async -> AssistedPage? { await prepare(form, plan: plan, listingURL: nil) }

    func prepare(_ form: OptOutForm, plan: FillPlan, listingURL: URL?) async -> AssistedPage? {
        Self.reasons[form.page.absoluteString] = nil; Self.foundEmails[form.page.absoluteString] = nil
        guard let session = await open(form.page) else { return nil }
        return await prepareLoaded(session: session, form: form, plan: plan, listingURL: listingURL)
    }

    private func open(_ url: URL) async -> WebViewSession? {
        let session = WebViewSession.make()
        do {
            if let htmlOverride { try await session.loadHTML(htmlOverride) } else { try await session.load(URLRequest(url: url), within: 15) }
        } catch {
            // Keep slow pages that already rendered enough text for the person to use.
            let shown = await session.visibleText().trimmingCharacters(in: .whitespacesAndNewlines)
            guard shown.count >= Self.enoughToShow else { NSLog("OOK load failed %@: %@", url.absoluteString, "\(error)"); session.close(); return nil }
            NSLog("OOK slow page kept %@ (%ld characters showing)", url.absoluteString, shown.count)
        }
        await session.settlePage(maxWait: 10)
        if let why = await Self.unusable(session) {
            NSLog("OOK page unusable %@: %@", url.absoluteString, why); Self.reasons[url.absoluteString] = why; session.close(); return nil
        }
        _ = await session.denyCookies()
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        _ = await session.denyCookies()
        await session.hideConsentOverlays()
        return session
    }

    private static func unusable(_ session: WebViewSession) async -> String? {
        if let refused = await session.accessRefused() { if case .challenged = refused { return nil }; return FormRun.pageRefused }
        return [404, 410].contains(session.httpStatus) ? FormRun.pageGone : nil
    }
    static let enoughToShow = 40

    private static var heldOpen: [(url: String, page: WebAssistedPage)] = []
    private static func keepHeld(_ page: WebAssistedPage, for url: String) {
        heldOpen.removeAll { if $0.url == url { $0.page.session.close(); return true }; return false }
        heldOpen.append((url, page))
        while heldOpen.count > 3 { heldOpen.removeFirst().page.session.close() }
    }
    private static func takeHeld(_ url: String) -> WebAssistedPage? {
        heldOpen.firstIndex(where: { $0.url == url }).map { heldOpen.remove(at: $0).page }
    }

    func prepareHeld(_ form: OptOutForm, plan: FillPlan, fillNothing: Bool) async -> AssistedPage? {
        let key = form.page.absoluteString
        if !fillNothing, let held = Self.takeHeld(key) { await held.session.scrollChallengeIntoView(); return held }
        Self.reasons[key] = nil; Self.foundEmails[key] = nil
        guard let session = await open(form.page) else { return nil }
        if fillNothing { return WebAssistedPage(session: session, plan: FillPlan(values: [], verdict: .ready)) }
        return await prepareLoaded(session: session, form: form, plan: plan, holdWithoutForm: true)
    }

    func prepareLoaded(session: WebViewSession, form: OptOutForm, plan: FillPlan, listingURL: URL? = nil, keepOpenWithoutForm: Bool = false, advanceOnlyWithoutForm: Bool = false, holdWithoutForm: Bool = false) async -> AssistedPage? {
        let page = WebAssistedPage(session: session, plan: plan)
        page.termsPolicy = termsPolicy
        if let person {
            page.reader = FormReader(driver: self, person: person, listingURL: listingURL, advanceOnlyWithoutForm: advanceOnlyWithoutForm)
            let (live, found) = await adoptForm(on: page, session: session, pageURL: form.page, person: person, listingURL: listingURL, advanceOnlyWithoutForm: advanceOnlyWithoutForm)
            if live == nil {
                Self.reasons[form.page.absoluteString] = "noform"
                Self.foundEmails[form.page.absoluteString] = await session.pageEmails()
                NSLog("OOK no form %@: %@", form.page.absoluteString, found.map { "[\($0.fields.filter(\.visible).map(\.label).joined(separator: ",")) | \($0.buttons.joined(separator: ","))]" }.joined(separator: " "))
                if holdWithoutForm { await session.scrollChallengeIntoView(); return page }
                if !keepOpenWithoutForm { if showsPagesToPerson { Self.keepHeld(page, for: form.page.absoluteString) } else { session.close() } }
                return nil
            }
        }
        await page.refill()
        if let token = page.currentFormToken { await session.scrollFormIntoView(token: token) }
        await session.scrollChallengeIntoView()
        return page
    }

    func adoptForm(on page: WebAssistedPage, session: WebViewSession, pageURL: URL, person: Person, listingURL: URL?, advanceOnlyWithoutForm: Bool) async -> (live: LiveForm?, found: [LiveForm]) {
        if advanceOnlyWithoutForm {
            if LiveFormPicker.pick(await session.discoverFormsDeep(), pageContext: await session.pageContext()) == nil { _ = await session.advanceToRequestForm(loose: true) }
        } else { _ = await session.advanceToRequestForm() }
        if await session.chooseNameTab() { try? await Task.sleep(nanoseconds: 600_000_000) }
        if await session.chooseRightsPicker() { try? await Task.sleep(nanoseconds: 800_000_000) }
        var found = await session.discoverFormsDeep()
        if LiveFormPicker.pick(found, pageContext: await session.pageContext()) == nil,
           await session.chooseCustomMenus(state: USStates.name(for: person.currentAddress?.state ?? "")) > 0 {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            if session.stateNotOffered == nil, await session.advanceToRequestForm() != nil { await session.settlePage(maxWait: 8) }
            found = await session.discoverFormsDeep()
        }
        if LiveFormPicker.pick(found, pageContext: await session.pageContext()) == nil, found.contains(where: { $0.fields.contains { $0.type == "email" && $0.disabled == true } }),
           await session.pressIntroNext() { found = await session.discoverFormsDeep() }
        guard let live = LiveFormPicker.pick(found, pageContext: await session.pageContext()) else { return (nil, found) }
        let liveForm = live.asOptOutForm(page: pageURL)
        var adID = advertisingID
        if adID == nil, AdvertisingID.isAsked(by: liveForm.fields) { adID = await AdvertisingID.current() }
        var livePlan = FormFiller.plan(for: liveForm, signals: nil, person: person, listingURL: listingURL, advertisingID: adID)
        if LiveFormPicker.isChoiceStep(live) || LiveFormPicker.isChoiceOnlyRequest(live) { livePlan = FillPlan(values: [], verdict: .ready) }
        page.noteStep(live)
        page.useLive(form: live.token, plan: livePlan, ownerMayConfirm: person.mayConfirmOwnIdentity(), stateName: USStates.name(for: person.currentAddress?.state ?? ""))
        if case .ready = livePlan.verdict {} else { NSLog("OOK plan needs the person %@: %@", pageURL.absoluteString, "\(livePlan.verdict)") }
        page.remember(person: person, advertisingID: adID, listingURL: listingURL, page: pageURL, signature: Self.signature(live))
        let context = await session.pageContext()
        page.queueMoreForms(found.filter { $0.token != live.token && LiveFormPicker.isDedicatedOptOut($0, pageContext: context) })
        return (live, found)
    }
}

struct FormReader {
    let driver: WebAssistedDriver
    let person: Person
    let listingURL: URL?
    let advanceOnlyWithoutForm: Bool
}

@MainActor
final class WebAssistedPage: AssistedPage {
    let session: WebViewSession
    private var plan: FillPlan
    private var liveForm: String?
    private var ownerMayConfirm = false
    private var stateName: String?
    private var person: Person?
    private var advertisingID: String?
    private var listingURL: URL?
    private var pageURL: URL?
    private var knownSignatures = Set<String>()
    private var shown: WKWebView?
    var termsPolicy: TermsPolicy?
    private var termsTriedFor: URL?
    var maxWait: TimeInterval = 20
    private(set) var lastFill: (filled: Int, unmatchedRequired: [String]) = (0, [])
    private var unresolvedChoices: [String] = []
    private var textBeforeChoices = ""
    private var planVerdict: FillPlan.Verdict = .ready
    var currentFormToken: String? { liveForm }
    private(set) var lastSaid: String?
    private var moreLiveForms: [LiveForm] = []
    var formsRemaining: Int { moreLiveForms.count }
    func queueMoreForms(_ forms: [LiveForm]) { moreLiveForms = forms; for f in forms { knownSignatures.insert(WebAssistedDriver.signature(f)) } }

    func moreForms() async -> Bool {
        guard let person, let pageURL else { return false }
        while !moreLiveForms.isEmpty {
            let next = moreLiveForms.removeFirst()
            let form = next.asOptOutForm(page: pageURL)
            var adID = advertisingID
            if adID == nil, AdvertisingID.isAsked(by: form.fields) { adID = await AdvertisingID.current() }
            let nextPlan = FormFiller.plan(for: form, signals: nil, person: person, listingURL: listingURL, advertisingID: adID)
            guard case .ready = nextPlan.verdict, !nextPlan.values.isEmpty else { continue }
            liveForm = next.token; session.chosenForm = next.token; plan = nextPlan; planVerdict = nextPlan.verdict; advertisingID = adID
            await session.scrollFormIntoView(token: next.token)
            _ = await session.fillLive(plan.values)
            _ = await session.chooseRequestOptions(form: next.token, ownerMayConfirm: ownerMayConfirm)
            _ = await session.chooseCustomMenus(state: stateName)
            return true
        }
        return false
    }

    init(session: WebViewSession, plan: FillPlan) { self.session = session; self.plan = plan }

    func useLive(form token: String, plan: FillPlan, ownerMayConfirm: Bool, stateName: String? = nil) { liveForm = token; session.chosenForm = token; planVerdict = plan.verdict; self.plan = plan; self.ownerMayConfirm = ownerMayConfirm; self.stateName = stateName }

    private var stepOnly = false, choiceStep = false
    func noteStep(_ form: LiveForm) { stepOnly = LiveFormPicker.movesToNextStep(form); choiceStep = LiveFormPicker.isChoiceStep(form) || LiveFormPicker.isChoiceOnlyRequest(form) }

    var reader: FormReader?

    func fillAgain() async {
        if let reader {
            _ = await reader.driver.adoptForm(on: self, session: session, pageURL: session.webView.url ?? pageURL ?? URL(string: "about:blank")!, person: reader.person,
                                              listingURL: reader.listingURL, advanceOnlyWithoutForm: reader.advanceOnlyWithoutForm)
        }
        await refill()
    }

    func remember(person: Person, advertisingID: String?, listingURL: URL? = nil, page: URL, signature: String) { self.listingURL = listingURL; self.person = person; self.advertisingID = advertisingID; pageURL = page; knownSignatures = [signature] }

    func adoptNewForm() async -> Bool { await adoptNewForm(force: false) }

    func adoptNewForm(force: Bool) async -> Bool {
        if !force, await session.userIsTyping() { return false }
        guard let person, let pageURL, liveForm != nil else { return false }
        let frameBefore = session.activeFrame
        let forms = await session.discoverForms(waitForFrames: false), context = await session.pageContext()
        let fresh = forms.filter { LiveFormPicker.score($0, pageContext: context) >= 3 && !knownSignatures.contains(WebAssistedDriver.signature($0)) }
            .max { LiveFormPicker.score($0, pageContext: context) < LiveFormPicker.score($1, pageContext: context) }
        guard let new = fresh ?? LiveFormPicker.pick(forms, pageContext: context) else { session.activeFrame = frameBefore; return false }
        let sig = WebAssistedDriver.signature(new)
        if knownSignatures.contains(sig) { liveForm = new.token; return false }
        var livePlan = FormFiller.plan(for: new.asOptOutForm(page: pageURL), signals: nil, person: person, listingURL: listingURL, advertisingID: advertisingID)
        if LiveFormPicker.isChoiceStep(new) || LiveFormPicker.isChoiceOnlyRequest(new) { livePlan = FillPlan(values: [], verdict: .ready) }
        if case .needsYou = livePlan.verdict { session.activeFrame = frameBefore; return false }
        liveForm = new.token; session.chosenForm = new.token; plan = livePlan; planVerdict = livePlan.verdict; knownSignatures.insert(sig); noteStep(new)
        _ = await session.fillLive(plan.values, keepExisting: true)
        _ = await session.chooseRequestOptions(form: new.token, ownerMayConfirm: ownerMayConfirm)
        _ = await session.chooseCustomMenus(state: stateName)
        _ = await session.chooseAutocomplete(state: stateName)
        _ = await session.chooseTileButtons()
        if await session.addAnotherBoxes(form: new.token, emails: person.emails.count, phones: person.phones.count) > 0 { _ = await adoptNewForm(force: force) }
        return true
    }

    var webView: WKWebView? { shown }
    func present() { if shown == nil { shown = session.presentable() } }
    func waitUntilShown() async {
        for _ in 0..<80 where session.webView.window == nil { try? await Task.sleep(nanoseconds: 50_000_000) }
    }

    func blockers() async -> [AssistedBlocker] {
        var out: [AssistedBlocker] = []
        if await session.hasTermsPrompt() {
            let url = session.webView.url
            if termsTriedFor != url, !(await session.userIsTyping()) { termsTriedFor = url; _ = await session.acceptTermsIfAllowed(policy: termsPolicy, domain: url?.host ?? pageURL?.host ?? ""); await refill() }
            if await session.hasTermsPrompt() { out.append(.terms) }
        }
        if let text = await session.pendingCertification() { out.append(.certify(text)) }
        if let why = await session.visibleChallenge() { out.append(.check(why)) }
        if await session.emptyCodeField() { out.append(.check("a code to type")) }
        if await session.codeBoxInUse() { out.append(.check("a code you are typing")) }
        if let liveForm, let what = await session.emptyRequiredChoice(form: liveForm) { out.append(.choose(what)) }
        return out
    }

    var problem: String? {
        switch planVerdict {
        case .ready: break
        case .needsData(let what): return "the form asks for \(what.joined(separator: ", ")), which we do not hold"
        case .needsYou(let why): return why
        }
        if lastFill.filled == 0, !choiceStep { return "the form's fields could not be filled in" }
        if let miss = lastFill.unmatchedRequired.first { return "the form's menu does not offer \(miss.isEmpty ? "your details" : miss), so this form does not apply to you" }
        if let missing = unresolvedChoices.first { return "the form needs a choice we cannot make for you (\(missing))" }
        return nil
    }

    func earlyConfirmation() async -> SubmitOutcome? {
        let now = await session.visibleText()
        guard now != textBeforeChoices, case .submitted(let email) = FormRun.classifyConfirmed(FormRun.newText(before: textBeforeChoices, after: now)) else { return nil }
        return .submitted(awaitingEmail: email)
    }

    func refill() async {
        defer { Task { await notePresses() } }
        if liveForm != nil { _ = await adoptNewForm(force: true) }
        guard let liveForm else { _ = await session.fillFields(plan.values); return }
        textBeforeChoices = await session.visibleText()
        lastFill = await session.fillLive(plan.values)
        let options = await session.chooseRequestOptions(form: liveForm, ownerMayConfirm: ownerMayConfirm)
        unresolvedChoices = options.unresolved
        _ = await session.chooseCustomMenus(state: stateName)
        let typedAhead = await session.chooseAutocomplete(state: stateName)
        _ = await session.chooseTileButtons()
        if options.chosen > 0 || typedAhead > 0 || lastFill.filled > 0 {
            if options.chosen == 0 && typedAhead == 0 { try? await Task.sleep(nanoseconds: 400_000_000) }
            _ = await adoptNewForm(force: true)
        }
        if let person, await session.addAnotherBoxes(form: liveForm, emails: person.emails.count, phones: person.phones.count) > 0 { _ = await adoptNewForm(force: true) }
    }

    func send() async -> SubmitOutcome {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-assisted-no-send") { return .filledNotSubmitted }
        #endif
        if let early = await earlyConfirmation() { return early }
        let before = await session.visibleText(), stepBefore = await formSignature(), markBefore = await session.pageMark()
        var stateBefore: (visible: Bool, url: String)?
        if let liveForm { stateBefore = await session.formState(liveForm) }
        if PageActivity.bin != nil {
            RunStep.note("picturing the form before sending")
            session.beforePress = SubmitEvidence(outcome: .failed(AutoOptOut.sentUnconfirmed), screenshot: await session.screenshotJPEG(aroundForm: liveForm), pageText: before)
        }
        RunStep.note("pressing send")
        let pressed = if let liveForm { await session.pressLiveSubmit(form: liveForm) } else { await session.pressSubmit(for: plan.values) }
        guard pressed else { return .failed(session.pressHeldForEmptyBox ? "a required box is still empty" : "no submit button found") }
        RunStep.note("waiting for the answer after sending")
        await session.settleAfterPress(from: markBefore, changeWithin: SiteRun.wait(upTo: 6), maxWait: SiteRun.wait(upTo: maxWait))
        RunStep.note("reading the answer")
        if await session.pressConfirmStep() { await session.settlePage(maxWait: SiteRun.wait(upTo: maxWait)) }
        let after = await session.visibleText()
        lastSaid = FormRun.newText(before: before, after: after)
        if let why = await session.visibleChallenge() { return .challenged(why) }
        let outcome = WebFormSubmitter.classifyAfterSending(before: before, after: after)
        switch outcome {
        case .submitted, .notListed, .challenged: return outcome
        default: break
        }
        if stepOnly { return .challenged(PageFlow.nextStepMarker) }
        if case .failed = outcome, let liveForm, let was = stateBefore {
            let now = await session.formState(liveForm), newText = FormRun.newText(before: before, after: after)
            let errorSeen = FormRun.classify(newText) != .failed("no success message was shown") || FormRun.rejectsCode(newText) || FormRun.asksForCode(newText)
            let movedOn = !now.visible || (!now.url.isEmpty && now.url != was.url)
            if movedOn, !errorSeen, FormRun.saysStillWorking(newText) { return .failed(AutoOptOut.sentUnconfirmed) }
            if FormRun.sentButUnanswered(newText) { return .failed(AutoOptOut.sentUnconfirmed) }
            if movedOn, !errorSeen { return .submitted(awaitingEmail: false) }
        }
        if let stepBefore, let stepNow = await formSignature(), stepNow != stepBefore, !stepNow.isEmpty { return .challenged(PageFlow.nextStepMarker) }
        return outcome
    }

    private func formSignature() async -> String? {
        guard let liveForm else { return nil }
        return (await session.discoverForms(waitForFrames: false)).first { $0.token == liveForm }.map { WebAssistedDriver.signature($0) }
    }

    func pageText() async -> String { await session.viewportText() }
    func changed() async -> Bool { await session.pageChanged() }
    func awaitingCode() async -> Bool { await session.emptyVerificationCodeBox() }
    func scrollToOptOut() async -> Bool { if await session.userIsTyping() { return false }; return await session.scrollToOptOutControl() }
    func userIsTyping() async -> Bool { await session.userIsTyping() }
    func pageErrors() async -> [String] { await session.pageErrors() }
    func totalPresses() async -> Int? { await session.userPresses() }
    func wholePage() async -> String { (session.webView.url?.absoluteString ?? "") + "\n" + (await session.visibleText()) }
    private var pressBase: Int?
    func notePresses() async { pressBase = await session.userPresses() }
    func pressesSinceFill() async -> Int? {
        guard let base = pressBase, let now = await session.userPresses() else { return nil }
        return max(0, now - base)
    }
    func close() { session.close() }
}

// MARK: Screen

struct WebViewHost: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

struct AssistedOptOutView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @StateObject var runner: AssistedRunner
    @State private var showSent = false
    @Preference("guide.collapsed") private var guideCollapsed = false
    @State private var showSkipped = false
    @StateObject private var handoff: EmailHandoff
    @StateObject private var browserHandoff = BrowserHandoff()
    private var pageWebView: WKWebView? { (runner.page as? WebAssistedPage)?.webView }
    private var searchWebView: WKWebView? { (runner.searchPage as? WebSearchPage)?.webView }
    init(runner: AssistedRunner) { _runner = StateObject(wrappedValue: runner); _handoff = StateObject(wrappedValue: EmailHandoff(runner: runner)) }
    @State private var explainAdID: (batch: EmailBatch, name: String)?
    @State private var explainEmail = false
    @State private var intro = false
    @State private var typingAddressFor: DirectoryEntry?
    @State private var typedAddress = ""

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) { if runner.finished { summary } else { working } }
                .navigationBarHidden(!runner.finished)
                .navigationTitle("Solve and send")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
        }
        .sentQuestionAlert(runner.sentQuestion)
        .finishQuestionAlert(runner.finishQuestion)
        .task {
            intro = !model.guidedIntroSeen
            while intro { try? await Task.sleep(nanoseconds: 200_000_000) }
            await runner.run()
        }
        .guidedIntro($intro) { model.markGuidedIntroSeen(); intro = false }
        .overlay { if showSent { SentCheck().transition(.opacity) } else if showSkipped { SkippedMark().transition(.opacity) } }
        .onChange(of: runner.sentAwaitingEmail) { _, _ in
            guard model.shouldExplainEmailLinks else { return }
            model.markEmailLinksExplained()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.9) { explainEmail = true }
        }
        .sheet(isPresented: $explainEmail) { EmailCheckExplainer(openTab: nil) { explainEmail = false } }
        .confirmationDialog(Loc.t("This site did not go through"), isPresented: Binding(get: { runner.emailOffer != nil && !handoff.active && runner.phase != .noForm }, set: { _ in }), titleVisibility: .visible) {
            Button("Write the email") { if let e = runner.emailOffer { emailInstead(e) } }.accessibilityIdentifier("assisted-offer-email")
            Button("Mark as done") { runner.answerEmailOffer(sent: true) }.accessibilityIdentifier("assisted-offer-mark-done")
            Button("Not now", role: .cancel) { runner.answerEmailOffer(sent: false) }
        } message: { Text("We have an email address for this site. Send your opt-out by email instead, and we mark it done. If you already did, tap Mark as done.") }
        .onAppear { handoff.markEmailed = { model.markEmailed($0) }; runner.autoSubmit = { model.autoSubmit }; runner.asksAboutFollowUp = true }
        .browserHandoffAlert(browserHandoff) {
            if runner.emailOffer != nil { runner.answerEmailOffer(sent: true) } else { Task { await runner.markDone() } }
        }
        .alert("Email an address I found", isPresented: Binding(get: { typingAddressFor != nil }, set: { if !$0 { typingAddressFor = nil } })) {
            TextField(String("privacy@example.com"), text: $typedAddress)
                .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.emailAddress).accessibilityIdentifier("assisted-typed-address")
            Button("Write the email") {
                if let entry = typingAddressFor, let batch = EmailBatch.typed(typedAddress, for: entry) { send(batch, name: entry.name) }
                typingAddressFor = nil
            }.accessibilityIdentifier("assisted-typed-address-go")
            Button("Cancel", role: .cancel) { typingAddressFor = nil }
        } message: { Text("Type the address the site gives for privacy requests. We write the same message and open it in your mail app for you to send.") }
        .alert("Did you send it?", isPresented: Binding(get: { handoff.confirming != nil }, set: { _ in })) {
            Button("Yes, I sent it") { handoff.answer(sent: true) }
            Button("No", role: .cancel) { handoff.answer(sent: false) }
        } message: { Text("Other mail apps do not tell us whether you sent the message. Say yes only if you did.") }
        .sheet(isPresented: Binding(get: { explainAdID != nil }, set: { if !$0 { explainAdID = nil } })) {
            if let a = explainAdID {
                AdIDExplainer(siteName: a.name, onContinue: { explainAdID = nil; Task { await model.loadAdID(for: a.batch); openEmail(a.batch) } },
                              onSkip: { explainAdID = nil; model.skipAdID(); openEmail(a.batch) })
            }
        }
        .sheet(item: $handoff.composing) { batch in
            MailComposer(to: model.recipients(for: batch).to, bcc: model.recipients(for: batch).bcc, subject: batch.subject, body: model.emailBody(for: batch), from: model.formEmail) { result in
                handoff.composeFinished(batch, sent: result == .sent)
            }
        }
        .onChange(of: runner.notice) { _, notice in if notice != nil, guideCollapsed { withAnimation { guideCollapsed = false } } }
        .onChange(of: runner.skippedCount) { _, _ in flash($showSkipped, duration: 1.4) }
        .onChange(of: runner.celebrate) { _, _ in flash($showSent, duration: 1.6) }
    }

    private func flash(_ flag: Binding<Bool>, duration: Double) {
        withAnimation(.easeOut(duration: 0.2)) { flag.wrappedValue = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { withAnimation(.easeIn(duration: 0.3)) { flag.wrappedValue = false } }
    }

    private func emailInstead(_ entry: DirectoryEntry) {
        guard let batch = EmailBatch.single(entries: [entry]).first else { return }
        send(batch, name: entry.name)
    }

    private func send(_ batch: EmailBatch, name: String) {
        if model.needsAdIDExplained(for: batch) { explainAdID = (batch, name); return }
        Task { await model.loadAdID(for: batch); openEmail(batch) }
    }

    private func openEmail(_ batch: EmailBatch) {
        handoff.open(batch, composesInApp: model.composesInApp, url: model.composeURL(for: batch, app: model.mailApp)) { UIApplication.shared.open($0) }
    }

    private var working: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                GuideSurface(topInset: geo.safeAreaInsets.top, collapsed: $guideCollapsed) {
                    HStack(spacing: 10) {
                        Menu {
                            PageMenu.items(web: pageWebView ?? searchWebView, idPrefix: "assisted", details: model.pageDetails, browser: browserHandoff, anotherEmailStep: { runner.flagEmailStep(); if let item = runner.current { model.addFollowUpStep(item.entry.id) } }) { await runner.page?.fillAgain() }
                            if let entry = runner.current?.entry, entry.contactEmail != nil {
                                Button { emailInstead(entry) } label: { Label("Send an email instead", systemImage: "envelope") }.accessibilityIdentifier("assisted-email-instead")
                            }
                            if let entry = runner.current?.entry {
                                Button { typedAddress = ""; typingAddressFor = entry } label: { Label("Email an address I found", systemImage: "envelope.badge") }
                                    .accessibilityIdentifier("assisted-email-address")
                            }
                            if runner.canGoBack {
                                Button { runner.back() } label: { Label("Previous site", systemImage: "backward") }.accessibilityIdentifier("assisted-back")
                            }
                            Button {
                                if let item = runner.current, !runner.revisiting { model.skipSite(item.entry.id) }
                                runner.skip()
                            } label: { Label("Skip this site", systemImage: "forward") }.accessibilityIdentifier("assisted-skip")
                            if let item = runner.current, model.skipCount(item.entry.id) >= 1 {
                                Button(role: .destructive) {
                                    model.skipSite(item.entry.id, forever: true); runner.skip()
                                } label: { Label("Skip this site forever", systemImage: "forward.end") }.accessibilityIdentifier("assisted-skip-forever")
                            }
                            Menu {
                                ForEach(IssueKind.allCases, id: \.self) { kind in
                                    Button(kind.label) {
                                        if let item = runner.current { model.reportIssue(kind, site: item.entry.id) }
                                        runner.skip(reported: true)
                                    }
                                }
                            } label: { Label("Not working", systemImage: "exclamationmark.bubble") }
                            Button(role: .destructive) { dismiss() } label: { Label("Stop", systemImage: "xmark.circle") }
                        } label: { Image(systemName: "ellipsis.circle").font(.title2) }
                            .accessibilityLabel(Loc.t("More")).accessibilityIdentifier("assisted-more")
                        GuideCollapseButton(collapsed: $guideCollapsed)
                        if guideCollapsed {
                            Text(runner.current?.entry.domain ?? "").font(.subheadline.bold()).foregroundStyle(.white).lineLimit(1).minimumScaleFactor(0.6).layoutPriority(-1).accessibilityIdentifier("assisted-site")
                            Text("\(runner.index + 1)/\(runner.items.count)").font(.caption.bold()).foregroundStyle(.white.opacity(0.6)).fixedSize()
                        } else {
                            Text("Site \(runner.index + 1) of \(runner.items.count)").font(.caption.bold()).foregroundStyle(.white.opacity(0.7))
                        }
                        Spacer()
                        if case .pickingListing = runner.phase {
                            Button("Not listed") { runner.notListed() }.font(.callout).lineLimit(1).minimumScaleFactor(0.7).accessibilityIdentifier("assisted-not-listed")
                            Button("This is me") { runner.confirmListing() }.buttonStyle(GuidePrimaryStyle()).accessibilityIdentifier("assisted-my-profile")
                        } else {
                            if guideCollapsed, let entry = runner.current?.entry, entry.contactEmail != nil, !runner.finished, runner.phase != .noForm, runner.phase != .loading {
                                Button { emailInstead(entry) } label: { Image(systemName: "envelope") }
                                    .buttonStyle(GuideSecondaryStyle())
                                    .accessibilityLabel(Loc.t("Send an email instead")).accessibilityIdentifier("assisted-email-icon")
                            }
                            if canMarkDone || runner.emailOffer != nil { Button("Mark as done") { if runner.emailOffer != nil { runner.answerEmailOffer(sent: true) } else { Task { await runner.markDone() } } }.buttonStyle(GuideSecondaryStyle()).accessibilityIdentifier("assisted-mark-done") }
                            if runner.awaitingNext || runner.phase == .reviewing || runner.phase == .manualSend || { if case .needsMore = runner.phase { return true } else { return false } }() { Button("Next site") { runner.next() }.buttonStyle(GuidePrimaryStyle()).accessibilityIdentifier("assisted-next") }
                        }
                    }
                    if !guideCollapsed {
                        ProgressView(value: Double(runner.index), total: Double(max(runner.items.count, 1))).tint(Color.exnayGold)
                        Text(runner.current?.entry.domain ?? "").font(.subheadline.bold()).foregroundStyle(.white).accessibilityIdentifier("assisted-site")
                        VStack(alignment: .leading, spacing: 6) {
                            Label(instruction, systemImage: icon).font(.caption).foregroundStyle(tint).fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("assisted-instruction")
                            if let previous = runner.previousNote {
                                HStack(alignment: .top) {
                                    Label(previous, systemImage: "arrow.uturn.backward.circle").font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                                        .accessibilityIdentifier("assisted-previous")
                                    Spacer(minLength: 0)
                                    Button { runner.previousNote = nil } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }.accessibilityLabel(Loc.t("Dismiss"))
                                }
                            }
                            if runner.pageForms.total > 1 {
                                Label(Loc.f("This page has %lld opt-out forms. We send each one: form %lld of %lld.", runner.pageForms.total, runner.pageForms.current, runner.pageForms.total), systemImage: "square.stack.3d.up")
                                    .font(.caption).foregroundStyle(Color.exnayGold).accessibilityIdentifier("assisted-page-forms")
                            }
                            if let notice = runner.notice { Label(notice, systemImage: "info.circle").font(.caption).foregroundStyle(Color.exnayGold).accessibilityIdentifier("assisted-notice") }
                            HStack(spacing: 12) {
                                if let entry = runner.current?.entry, entry.contactEmail != nil, !runner.finished, runner.phase != .noForm, runner.phase != .loading {
                                    Button { emailInstead(entry) } label: { Label("Send an email instead", systemImage: "envelope") }
                                        .buttonStyle(GuidePillStyle(filled: false)).accessibilityIdentifier("assisted-email-shortcut")
                                }
                                AutoSubmitToggle()
                            }
                            .padding(.top, 6)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                GuideBoundary()
                Group {
                    if runner.goingBack { LoadingMark(title: Loc.t("Loading the form…")).frame(maxWidth: .infinity, maxHeight: .infinity) }
                    else if let web = searchWebView { WebViewHost(webView: web).id("search\(runner.index)") }
                    else if let web = pageWebView { WebViewHost(webView: web).id(runner.index) }
                    else if runner.phase == .noForm, let entry = runner.noFormEntry { noFormCard(entry) }
                    else { LoadingMark(title: Loc.t("Loading the form…")).frame(maxWidth: .infinity, maxHeight: .infinity) }
                }
                .frame(maxHeight: .infinity)
            }
            .ignoresSafeArea(edges: .top)
        }
    }

    private func noFormCard(_ entry: DirectoryEntry) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "envelope.badge").font(.system(size: 44)).foregroundStyle(Color.exnayGold)
            Text("No form exists for \(entry.domain)").font(.title3.bold()).foregroundStyle(.white).multilineTextAlignment(.center)
            Text("This site takes opt-outs by email. We write the message with the details it needs; you read it and send it.").font(.callout).foregroundStyle(.white.opacity(0.75)).multilineTextAlignment(.center)
            if let mail = entry.contactEmail { Text(mail).font(.footnote.monospaced()).foregroundStyle(.white.opacity(0.6)) }
            if runner.emailFoundOnPage { Text("We found this address on the site's own page. Check it before you send.").font(.caption).foregroundStyle(Color.exnayGold).multilineTextAlignment(.center).accessibilityIdentifier("assisted-email-found") }
            Button { emailInstead(entry) } label: { Label("Write the email", systemImage: "envelope").frame(maxWidth: .infinity) }
                .buttonStyle(.borderedProminent).controlSize(.large).accessibilityIdentifier("assisted-write-email")
            HStack {
                Button("Mark as done") { runner.answerEmailOffer(sent: true) }.buttonStyle(.bordered).accessibilityIdentifier("assisted-nf-mark-done")
                Button("Skip this site") { model.skipSite(entry.id); runner.skip() }.buttonStyle(.bordered).accessibilityIdentifier("assisted-nf-skip")
            }
        }
        .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.black)
    }

    private var canMarkDone: Bool {
        switch runner.phase {
        case .waitingForTerms, .waitingForCertification, .waitingForCheck, .waitingForChoice, .needsMore, .timedOut, .reviewing, .manualSend: return true
        case .sent: return runner.awaitingNext
        default: return false
        }
    }

    private var summary: some View {
        VStack(spacing: 0) {
            List {
                let sent = runner.results.values.filter { if case .submitted = $0 { return true } else { return false } }.count
                Section {
                    Text("Sent \(sent) of \(runner.items.count).").font(.headline).accessibilityIdentifier("assisted-summary")
                    Text("Some sites email you a link to confirm. That click is yours.").font(.footnote).foregroundStyle(.secondary)
                }
                Section("Each site") {
                    ForEach(runner.items) { item in
                        VStack(alignment: .leading) {
                            Text(item.entry.domain)
                            Text(runner.results[item.id]?.label ?? Loc.t("Not reached")).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            Button { dismiss() } label: { Text("Done").frame(maxWidth: .infinity) }
                .buttonStyle(.borderedProminent).controlSize(.large).padding().accessibilityIdentifier("assisted-finish")
        }
    }

    private var instruction: String {
        if let item = runner.current, !runner.finished {
            switch runner.phase {
            case .loading, .pacing, .sending, .sent, .noForm, .timedOut: break
            default:
                if item.perRecordForm { return Loc.t("This site has no removal form of its own: each record has one. Tap Find my record, open each record that is you, scroll to Request Removal of This Record, add your name and email, and submit it. Then tap Mark as done.") }
                if item.blockWidget { return Loc.t("This site hides your listing; there is no form to send. Pass the human check, search for yourself in the page, and tap Block Profile next to each result that is you. When it says blocked we move on; if it does not, tap Mark as done.") }
            }
        }
        switch runner.phase {
        case .loading: return Loc.t("Loading the form and filling in your details…")
        case .pickingListing: return Loc.t("We searched this site for you. Tap your own profile in the results. If you are not in them, tap \"Not listed\". When you are on your profile, tap \"This is me\" and we do the rest.")
        case .waitingForTerms: return Loc.t("Your details are filled in. This site asks you to accept its terms: read them and accept yourself, then solve the check. We will send it after.")
        case .waitingForCertification:
            let base = Loc.t("Your details are filled in. This form asks you to tick a confirmation yourself: read it, tick it if it is true, and solve any check. We will send it after.")
            return AssistedRunner.certificationNote(runner.certification).map { base + " " + $0 } ?? base
        case .waitingForCheck: return model.autoSubmit ? Loc.t("Your details are filled in. Solve the check below and we will send it.")
                                                        : Loc.t("Your details are filled in. Solve the check below, then press the page's own button yourself.")
        case .waitingForChoice(let what): return what.isEmpty ? Loc.t("Your details are filled in. Pick the option the form asks for below, then we will send it.") : Loc.f("Your details are filled in. Pick \"%@\" in the form below, then we will send it.", what)
        case .sending: return "Sending…"
        case .sent(let email): return email ? Loc.t("Sent. Check your email for a link to confirm.") : Loc.t("Sent.")
        case .needsMore(let why) where why == AssistedRunner.heldForPerson:
            return Loc.t("We could not find a form to fill in on this page, so nothing was sent. If it asks you to do something, do it here and tap Mark as done; otherwise tap Next site.")
        case .needsMore(let why) where why == AutoOptOut.noRecordFound:
            return Loc.t("The site searched for you and found no record, so there is nothing to opt out of here. It counts as done, and we will look again next month. Tap Next site.")
        case .needsMore(let why): return why == AutoOptOut.rateLimited
            ? Loc.t("The site said \"too many requests\". It limits how fast it takes them, and this company runs several of these sites. Wait a few minutes and try it again later; tap Next site to carry on.")
            : Loc.f("We pressed Send on this page but saw no confirmation (%@). If it needs one more step, do it here, then tap Next site.", why)
        case .timedOut: return Loc.t("Timed out waiting for the check.")
        case .manualSend: return Loc.t("Your details are filled in. Check them, solve any check, then press the page's own button yourself. We will notice the confirmation, or tap Mark as done.")
        case .reviewing: return Loc.t("You are back on this site. Look at it or do something else here, like another form. It keeps its result unless you finish it now. Tap Next site when you are done.")
        case .noForm: return Loc.t("No online form exists for this site. Send an email instead: tap Write the email.")
        case .pacing(let n): return Loc.f("This company runs several of these sites and limits how fast it takes requests. Sending in %lld seconds so it is not turned away.", n)
        }
    }

    private var icon: String {
        switch runner.phase {
        case .sent: return "checkmark.circle.fill"
        case .pickingListing, .waitingForTerms, .waitingForCertification, .waitingForCheck, .waitingForChoice, .manualSend: return "hand.point.up.left"
        case .needsMore, .timedOut: return "exclamationmark.triangle"
        case .reviewing: return "arrow.uturn.backward.circle"
        case .noForm: return "envelope"
        case .pacing: return "timer"
        default: return "hourglass"
        }
    }

    private var tint: Color {
        switch runner.phase {
        case .sent: return .green
        case .pickingListing, .waitingForTerms, .waitingForCertification, .waitingForCheck, .waitingForChoice, .needsMore, .timedOut, .noForm: return .orange
        default: return .white.opacity(0.7)
        }
    }
}

private struct OverlayBadge<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        VStack(spacing: 10) { content }
            .padding(36).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 28)).shadow(radius: 20)
    }
}

struct SkippedMark: View {
    @State private var moved = false
    var body: some View {
        OverlayBadge {
            ZStack {
                Circle().fill(Color.orange)
                Image(systemName: "forward.fill").font(.system(size: 56, weight: .bold)).foregroundStyle(.white)
                    .offset(x: moved ? 6 : -30).opacity(moved ? 1 : 0.2)
            }.frame(width: 120, height: 120).scaleEffect(moved ? 1 : 0.4)
            Text("Skipped").font(.title.bold()).foregroundStyle(.orange)
        }
        .onAppear { withAnimation(.spring(response: 0.5, dampingFraction: 0.6)) { moved = true } }
        .accessibilityElement(children: .ignore).accessibilityLabel(Loc.t("Skipped")).accessibilityIdentifier("assisted-skipped-mark")
        .allowsHitTesting(false)
    }
}

struct LoadingMark: View {
    let title: String
    var cancel: (() -> Void)? = nil
    @State private var turning = false
    @State private var tooLong = false
    @State private var grown = false
    var body: some View {
        OverlayBadge {
            ZStack {
                Circle().fill(Color.exnayGold)
                Image(systemName: "arrow.triangle.2.circlepath").font(.system(size: 56, weight: .bold)).foregroundStyle(.white)
                    .rotationEffect(.degrees(turning ? 360 : 0))
            }.frame(width: 120, height: 120).scaleEffect(grown ? 1 : 0.4)
            Text(title).font(.title3.bold()).foregroundStyle(Color.exnayGold)
            if let cancel, tooLong { Button("Cancel", role: .cancel, action: cancel).buttonStyle(.bordered).padding(.top, 4).accessibilityIdentifier("loading-cancel") }
        }
        .onAppear {
            withAnimation(.spring(response: 0.45, dampingFraction: 0.6)) { grown = true }
            withAnimation(.linear(duration: 1.2).repeatForever(autoreverses: false)) { turning = true }
        }
        .task { try? await Task.sleep(nanoseconds: 6_000_000_000); withAnimation { tooLong = true } }
        .accessibilityElement(children: cancel == nil ? .ignore : .contain).accessibilityLabel(title).accessibilityIdentifier("loading-mark")
        .allowsHitTesting(cancel != nil)
    }
}

struct SentCheck: View {
    @State private var grown = false
    var body: some View {
        OverlayBadge {
            ZStack {
                Circle().fill(Color.green)
                Image(systemName: "checkmark").font(.system(size: 64, weight: .bold)).foregroundStyle(.white)
            }.frame(width: 120, height: 120).scaleEffect(grown ? 1 : 0.3)
            Text("Sent").font(.title.bold()).foregroundStyle(.green)
        }
        .onAppear { withAnimation(.spring(response: 0.45, dampingFraction: 0.55)) { grown = true } }
        .accessibilityElement(children: .ignore).accessibilityLabel(Loc.t("Sent")).accessibilityIdentifier("assisted-sent-check")
        .allowsHitTesting(false)
    }
}
