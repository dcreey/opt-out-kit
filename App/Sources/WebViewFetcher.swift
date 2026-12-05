import UIKit
import WebKit
import OptOutKitCore

/// Reads pages the way a browser does: it loads them in a hidden WKWebView, lets their JavaScript run, waits for the
/// page to stop changing, then returns what a person would see. This reaches sites whose results arrive after a
/// "loading" page, which a plain request cannot read. Each fetch gets its own private session (no cookies kept, none
/// shared), and nothing is shown on screen. A site that shows a human check still shows it; we report that, never solve it.
struct WebViewFetcher: PageFetcher {
    var maxWait: TimeInterval = 14
    /// Decides whether an "I agree to our terms" prompt may be accepted for the person. Nil means never: the prompt is
    /// reported (`Rechecker.termsGateMarker`) and left alone. See `TermsGate` for the rules, and docs/TERMS.md.
    var termsPolicy: TermsPolicy?

    func fetch(_ url: URL) async throws -> FetchedPage {
        guard url.isSecureWebPage else { throw URLError(.unsupportedURL) }
        return try await WebViewSession.run(maxWait: maxWait, terms: termsPolicy, domain: url.host ?? "") { session in
            try await session.load(URLRequest(url: url))
        }
    }

    /// A browser POST: load the site's own origin first (so the form is same-origin, as it would be for a person),
    /// then submit a real HTML form. WKWebView drops the body of a direct POST request, so it cannot be done any other way.
    func post(_ url: URL, body: String) async throws -> FetchedPage {
        guard url.isSecureWebPage, let origin = URL(string: "/", relativeTo: url)?.absoluteURL else { throw URLError(.unsupportedURL) }
        return try await WebViewSession.run(maxWait: maxWait, terms: termsPolicy, domain: url.host ?? "") { session in
            try await session.load(URLRequest(url: origin))
            try await session.submitForm(action: url, body: body)
        }
    }

    /// Test hook: render HTML the test supplies, including any scripts in it.
    func render(html: String, domain: String = "example.test") async throws -> FetchedPage {
        try await WebViewSession.run(maxWait: maxWait, terms: termsPolicy, domain: domain) { session in try await session.loadHTML(html) }
    }
}

@MainActor
final class WebViewSession: NSObject, WKNavigationDelegate, WKUIDelegate {
    let webView: WKWebView
    private var status = 200
    /// The token of the form a live run chose, so the final picture is cropped around it.
    var chosenForm: String?
    private var loadContinuation: CheckedContinuation<Void, Error>?
    private var waitSerial = 0
    /// Frames (pages inside the page) that reported forms or fields, and the one the chosen form lives in, when it is not the page itself.
    var frames: [(info: WKFrameInfo, href: String)] = []
    var activeFrame: WKFrameInfo?
    /// The last press of send was held back because a required box is still empty and the person is on the page (`press-live-submit`, `press-submit`).
    var pressHeldForEmptyBox = false
    /// A menu of states on the page does not list the person's (`custom-menus-pick`): the site takes requests only from the states it lists.
    var stateNotOffered: String?
    /// The page as it was just before send was pressed (its words and a picture), in a background run: kept for a site given up while its answer is still
    /// loading, when the page cannot be read at all.
    var beforePress: SubmitEvidence?
    private let reporter = FrameReporter()
    /// Set only for a background run's site (`PageActivity.report`): told of every sign of life from the page, so a page that goes quiet is given up.
    /// Nil for every screen a person uses (Solve and send, guides), which are left exactly as they were.
    private let activity: (@Sendable () -> Void)? = PageActivity.report
    private let activityReporter = ActivityReporter()
    func touch() { activity?() }
    /// The run gave this site up (it went quiet or ran out of time): the page was stopped and taken out of the window, and every later step fails at once.
    private(set) var abandoned = false
    /// Runs a script on the page. An answer is a sign of life (a page whose scripts never answer is the one that wedges a run).
    func evaluate(_ js: String) async throws -> Any? {
        if abandoned { throw CancellationError() }
        let r = try await webView.evaluateJavaScript(js)
        touch()
        return r
    }
    /// The same, in one frame.
    func evaluate(_ js: String, in frame: WKFrameInfo, contentWorld: WKContentWorld) async throws -> Any? {
        if abandoned { throw CancellationError() }
        let r = try await webView.evaluateJavaScript(js, in: frame, contentWorld: contentWorld)
        touch()
        return r
    }

    /// Ends a background run's page that the run gave up on: it stops loading, leaves the window, and a load still waiting is ended, so the work
    /// behind it winds down instead of keeping a hidden page alive for the rest of the run.
    func abandon() {
        guard !abandoned else { return }
        abandoned = true
        close()
        webView.configuration.userContentController.removeAllScriptMessageHandlers()
        resume(CancellationError(), force: true)
    }

    /// The HTTP status of the last page the web view loaded.
    var httpStatus: Int { status }

    /// For form runs, which drive the session step by step instead of through `run`.
    static func make() -> WebViewSession { WebViewSession() }

    func close() { webView.stopLoading(); webView.removeFromSuperview() }

    /// Hands the web view to a visible screen so a person can use it. It leaves the hidden window it was parked in.
    func presentable() -> WKWebView {
        webView.removeFromSuperview()
        webView.alpha = 1
        webView.accessibilityElementsHidden = false
        (webView as? NoAccessoryWebView)?.parked = false
        return webView
    }

    private override init() {
        MainThreadWatch.note("making a page")
        WebKitWarmUp.done()
        let bin = PageActivity.bin
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        // Global Privacy Control: every page the app opens is told, in script too, that this person opts out of sale and sharing.
        config.userContentController.addUserScript(WKUserScript(source: PageScript.source("global-privacy-control"),
                                                                injectionTime: .atDocumentStart, forMainFrameOnly: false))
        // Every frame that has inputs tells the session, so a form inside a frame from another site can be read and filled.
        config.userContentController.add(reporter, contentWorld: .page, name: "ookFrame")
        config.userContentController.addUserScript(WKUserScript(source: PageScript.source("frame-reporter"), injectionTime: .atDocumentEnd, forMainFrameOnly: false))
        // The person's own touches and keys (only real ones, never the page's or the app's scripted events) are noted, so the app can leave the page alone while they type,
        // and tell a confirmation they caused (they pressed a button, a link or Enter) from one the page showed by itself.
        config.userContentController.addUserScript(WKUserScript(source: PageScript.source("touch-tracker"), injectionTime: .atDocumentStart, forMainFrameOnly: false))
        if activity != nil {
            // Signs of life from the page itself: the page changing, and a request it made coming back (at most one a second).
            config.userContentController.add(activityReporter, contentWorld: .page, name: "ookActivity")
            config.userContentController.addUserScript(WKUserScript(source: Self.activityScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        }
        MainThreadWatch.note("making a page: the web view")
        webView = NoAccessoryWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 800), configuration: config)
        MainThreadWatch.note("making a page: after the web view")
        super.init()
        reporter.session = self
        activityReporter.session = self
        webView.navigationDelegate = self
        webView.uiDelegate = self
        bin?.add(self)
        // Some pages only run timers while attached to a window, so park it invisibly in the key window.
        webView.alpha = 0.01
        // Parked, it is no one's to read: VoiceOver would otherwise read a page that cannot be seen, and every accessibility query (a UI test's included)
        // would wait on the page's own process for its tree, which timed out on a busy machine during a run. Shown again in `presentable()`.
        webView.accessibilityElementsHidden = true
        // Nor does it take the keyboard when a page focuses one of its boxes.
        (webView as? NoAccessoryWebView)?.parked = true
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        // Behind everything else in the window, so even a moment of full opacity is covered by the app.
        MainThreadWatch.note("making a page: parking it")
        (scene?.keyWindow ?? scene?.windows.first)?.insertSubview(webView, at: 0)
        MainThreadWatch.note("page made")
    }

    static func run(maxWait: TimeInterval, terms: TermsPolicy? = nil, domain: String = "",
                    _ steps: @MainActor @escaping (WebViewSession) async throws -> Void) async throws -> FetchedPage {
        try await MainActor.run { () -> WebViewSession in WebViewSession() }.execute(maxWait: maxWait, terms: terms, domain: domain, steps)
    }

    private func execute(maxWait: TimeInterval, terms: TermsPolicy?, domain: String,
                         _ steps: (WebViewSession) async throws -> Void) async throws -> FetchedPage {
        defer { webView.stopLoading(); webView.removeFromSuperview() }
        try await steps(self)
        await settle(maxWait: maxWait)
        if await declineConsentBanner() { await settle(maxWait: 6) }

        // An "I agree to our terms" prompt. It is accepted only when the policy says every paragraph on it and on the
        // pages it links to is on the list a person reviewed and approved. In every other case it is left alone and reported.
        var gateLeftAlone = false
        if let gate = await findTermsGate() {
            if let terms,
               case .accept(let paragraphs, let version) = await terms.decide(domain: domain, prompt: gate.prompt, documentLinks: gate.links),
               await clickAgree() {
                await terms.accepted(domain: domain, paragraphs: paragraphs, libraryVersion: version)
                await settle(maxWait: maxWait)
            } else {
                gateLeftAlone = true
            }
        }
        var text = (try? await webView.evaluateJavaScript("document.title + '\\n' + (document.body ? document.body.innerText : '')")) as? String ?? ""
        if gateLeftAlone { text += "\n" + Rechecker.termsGateMarker }
        return FetchedPage(status: status, text: text)
    }

    // MARK: Terms prompts

    /// For a page the person is working on: when the person allowed it and every paragraph of the prompt and its terms pages is on the reviewed list,
    /// presses "I agree" and logs it. Anything else leaves the prompt for them. True when the button was pressed.
    func acceptTermsIfAllowed(policy: TermsPolicy?, domain: String) async -> Bool {
        guard let policy, let gate = await findTermsGate() else { return false }
        let decision = await policy.decide(domain: domain, prompt: gate.prompt, documentLinks: gate.links)
        guard case .accept(let paragraphs, let version) = decision, await clickAgree() else { return false }
        await policy.accepted(domain: domain, paragraphs: paragraphs, libraryVersion: version)
        await settle(maxWait: 8)
        return true
    }

    private static let gatePattern = #"acceptable use policy|by clicking [“"']?i agree|i agree.{0,120}(terms|policy)|accept (the )?terms|you must agree|j'accepte.{0,120}(conditions|politique)|accepter les conditions|acepto.{0,120}(términos|condiciones|política)|aceptar los términos|ich stimme.{0,120}(bedingungen|datenschutz)|nutzungsbedingungen akzeptieren"#

    /// The prompt text (the smallest element that holds the gate wording) and the same-site terms and privacy pages it links
    /// to. Nothing is clicked here.
    private func findTermsGate() async -> (prompt: String, links: [URL])? {
        let js = PageScript.call("find-terms-gate", Self.gatePattern)
        let raw = try? await webView.evaluateJavaScript(js)
        guard let json = raw as? String,
              let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let prompt = object["prompt"] as? String else { return nil }
        let links = ((object["links"] as? [String]) ?? []).compactMap(URL.init(string:))
        return (prompt, links)
    }

    /// Presses "I agree" inside the same dialog that holds the terms text, so a cookie banner elsewhere on the page is never
    /// touched. Returns true if a button was pressed.
    private func clickAgree() async -> Bool {
        let js = PageScript.call("click-agree", Self.gatePattern)
        return ((try? await webView.evaluateJavaScript(js)) as? Bool) ?? false
    }

    /// Cookie and tracking banners hide the page behind a prompt. We always pick the most private option
    /// ("Reject all", "Decline") and never "Accept". Returns true if a button was clicked.
    private func declineConsentBanner() async -> Bool {
        let js = PageScript.source("decline-consent-banner")
        return ((try? await webView.evaluateJavaScript(js)) as? Bool) ?? false
    }

    // MARK: Loading

    /// `budget`: keep trying for at most this many seconds in all (a dropped or slow first attempt is retried), then give up. Without it, the usual three tries.
    func load(_ request: URLRequest, within budget: TimeInterval? = nil) async throws {
        let deadline = budget.map { Date().addingTimeInterval($0) }
        // Ask for the site in the language the person chose, so a site that has its terms and forms in that language shows them.
        var request = request
        request.setValue("1", forHTTPHeaderField: "Sec-GPC")
        if request.value(forHTTPHeaderField: "Accept-Language") == nil {
            request.setValue("\(Loc.language),en;q=0.5", forHTTPHeaderField: "Accept-Language")
        }
        request.timeoutInterval = deadline.map { max(4, $0.timeIntervalSinceNow) } ?? 45
        // A site that drops the first attempt, or that is slow to answer, is tried again before the page is given up on.
        var attempt = 0
        while true {
            MainThreadWatch.note("loading a page")
            do { try await wait(limit: deadline == nil ? 50 : request.timeoutInterval + 1) { self.webView.load(request) }; MainThreadWatch.note("page loaded"); return }
            catch {
                attempt += 1
                if let deadline {
                    // Within a budget: retry until it runs out, whatever the error was.
                    guard deadline.timeIntervalSinceNow > 2.5 else { throw error }
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    request.timeoutInterval = max(3, deadline.timeIntervalSinceNow)
                } else {
                    guard attempt < 3, Self.isTransient(error) else { throw error }
                    try? await Task.sleep(nanoseconds: UInt64(attempt) * 1_500_000_000)
                }
            }
        }
    }

    /// Errors that say "try again" (timed out, connection lost, could not connect, the load was interrupted), not "this page is gone".
    static func isTransient(_ error: Error) -> Bool {
        let e = error as NSError
        if e.domain == NSURLErrorDomain { return [NSURLErrorTimedOut, NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost, NSURLErrorNotConnectedToInternet, NSURLErrorDNSLookupFailed].contains(e.code) }
        return e.domain == "WebKitErrorDomain" && e.code == 102
    }

    /// Loads HTML the app holds (no network). WebKit now and then fails such a load at once with an internal "InvalidTransition" error (seen on CI's
    /// simulators); the same HTML is loaded once more, since nothing about the page caused it. A cancel or a timeout is not tried again.
    func loadHTML(_ html: String) async throws {
        let base = URL(string: "https://example.invalid/")
        // WebKit sometimes refuses a load that follows another too closely ("InvalidTransition"); it is loaded again, up to twice, a moment apart (a busy CI machine
        // failed `testFillsTheFormWaitsForAPersonToClearTheCheck...` with the one retry this had).
        var attempt = 0
        while true {
            MainThreadWatch.note("loading a page")
            do { try await wait { self.webView.loadHTMLString(html, baseURL: base) }; MainThreadWatch.note("page loaded"); return }
            catch where !(error is CancellationError) && (error as? URLError)?.code != .timedOut && !abandoned && attempt < 2 {
                attempt += 1
                NSLog("OOK loadHTML failed, loading again (%d): %@", attempt, "\(error)")
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }

    func submitForm(action: URL, body: String) async throws {
        let fields = body.split(separator: "&").map { pair -> [String] in
            let p = pair.split(separator: "=", maxSplits: 1).map(String.init)
            return [p.first?.removingPercentEncoding ?? "", (p.count > 1 ? p[1] : "").removingPercentEncoding ?? ""]
        }
        let json = String(data: try JSONSerialization.data(withJSONObject: fields), encoding: .utf8) ?? "[]"
        let js = PageScript.call("submit-form", json: [Self.jsString(action.absoluteString), json])
        SiteRun.markSent?()          // a background run's watchdog now knows the form went to the site (`SiteRun`)
        try await wait { self.webView.evaluateJavaScript(js, completionHandler: nil) }
    }

    private static func jsString(_ s: String) -> String {
        (try? String(data: JSONSerialization.data(withJSONObject: [s]), encoding: .utf8))?.dropFirst().dropLast().description ?? "\"\""
    }

    private func wait(limit: TimeInterval = 50, _ start: () -> Void) async throws {
        if abandoned { throw CancellationError() }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            loadContinuation = c
            waitSerial += 1
            let mine = waitSerial
            start()
            // A load that never reports back (a redirect that was cancelled and not followed) ends as a timeout instead of hanging.
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(limit * 1_000_000_000))
                if self?.waitSerial == mine { self?.resume(URLError(.timedOut), force: true) }
            }
        }
    }

    /// Waits until the visible text stops changing, so "loading..." screens give way to the real results.
    private func settle(maxWait: TimeInterval) async {
        MainThreadWatch.note("waiting for the page to settle")
        let deadline = Date().addingTimeInterval(maxWait)
        var last = -1, stable = 0
        // Looked at every quarter second; settled once loaded and unchanged for `PageSettle.quietFor` (it was two seconds, looked at every half second).
        while Date() < deadline, !abandoned, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: UInt64(PageSettle.pollEvery * 1_000_000_000))
            let probe = (try? await webView.evaluateJavaScript("(document.readyState||'') + '|' + (document.body ? document.body.innerText : '')")) as? String ?? ""
            if PageSettle.quietLook(ready: probe.hasPrefix("complete|"), navigating: webView.isLoading, sameText: probe.count == last, text: probe) { stable += 1 } else { stable = 0 }
            last = probe.count
            if PageSettle.settled(sameFor: stable) { return }
        }
    }

    // MARK: WKUIDelegate

    /// A link that asks for a new window (target="_blank", window.open) opens in this same page: there is no second window to show, and without this the tap does nothing.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if navigationAction.targetFrame == nil || navigationAction.targetFrame?.isMainFrame == false,
           let url = navigationAction.request.url, url.scheme == "http" || url.isSecureWebPage { webView.load(navigationAction.request) }
        return nil
    }

    // MARK: WKNavigationDelegate

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        touch()
        if navigationResponse.isForMainFrame, let http = navigationResponse.response as? HTTPURLResponse { status = http.statusCode }
        return .allow
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { touch(); resume(nil) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { touch(); resume(error) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { touch(); resume(error) }
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { touch() }
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { touch() }
    func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) { touch() }

    /// A navigation that was cancelled because the page moved on to another one (a redirect) is not a failure: the next one reports.
    private func resume(_ error: Error?, force: Bool = false) {
        if let error, !force, (error as NSError).domain == NSURLErrorDomain, (error as NSError).code == NSURLErrorCancelled { return }
        guard let c = loadContinuation else { return }
        loadContinuation = nil
        if let error { c.resume(throwing: error) } else { c.resume() }
    }
}

// MARK: Opt-out forms

/// Fills in a site's real opt-out form from a person's profile and sends it. It stops, and says so, at anything a person
/// must handle: a visible human check, a terms prompt, a form it cannot fill. It never solves a challenge, never ticks a
/// legal acknowledgement, and only reports "sent" when the site shows a success message.
extension WebFormSubmitter {
    /// What the page said after sending, judged only on the lines that were not there before.
    nonisolated static func newLines(before: String, after: String) -> String { FormRun.newText(before: before, after: after) }

    nonisolated static func classifyAfterSending(before: String, after: String) -> SubmitOutcome {
        let added = FormRun.newText(before: before, after: after)
        if added.isEmpty { return .failed("nothing on the page changed after sending") }
        return FormRun.classifyConfirmed(added)
    }
}

struct WebFormSubmitter: FormSubmitter {
    var maxWait: TimeInterval = 20
    /// When set, the form is found on the live page and filled from these details (the stored crawl is only a hint). When nil, the
    /// stored form's plan is followed, which tests use.
    var person: Person?
    /// The phone's advertising ID, when a form asks for it and the person allowed reading it.
    var advertisingID: String?

    func submit(_ form: OptOutForm, plan: FillPlan, dryRun: Bool) async -> SubmitOutcome {
        await FormRun.run(url: form.page, html: nil, plan: plan, dryRun: dryRun, maxWait: maxWait, capture: false).outcome
    }

    /// It reports the page's signs of life, so the run gives up on a page that goes quiet (`AutoOptOut.idleLimit`).
    var reportsActivity: Bool { true }

    /// The same, with every web view made for this site telling `activity` of the page's signs of life.
    /// When the run gives the site up, its work is cancelled and every web view it made is ended at once.
    func submitCapturing(_ form: OptOutForm, plan: FillPlan, dryRun: Bool, activity: @escaping @Sendable () -> Void) async -> SubmitEvidence {
        await submitCapturing(form, plan: plan, dryRun: dryRun, activity: activity, giveUp: GiveUpCapture())
    }

    /// When the run gives the site up after its form was sent, what the page showed (its text and a screenshot) is read before its pages are ended and handed to
    /// `giveUp`: a site that goes quiet after sending ("Processing your request...") then still shows the person what it said.
    func submitCapturing(_ form: OptOutForm, plan: FillPlan, dryRun: Bool, activity: @escaping @Sendable () -> Void, giveUp: GiveUpCapture) async -> SubmitEvidence {
        let bin = await MainActor.run { SessionBin() }
        // Read before the run cancels the work (`AutoOptOut.watched`); the cancel handler below stays as a second chance.
        giveUp.whenGivingUp { await bin.snapshot() }
        let sent = SentFlag(), outer = SiteRun.markSent
        return await withTaskCancellationHandler {
            await PageActivity.$bin.withValue(bin) {
                await SiteRun.$markSent.withValue({ sent.set(); outer?() }) {
                    await PageActivity.$report.withValue(activity) { await submitCapturing(form, plan: plan, dryRun: dryRun) }
                }
            }
        } onCancel: {
            Task { @MainActor in
                if sent.isSet, !dryRun, let seen = await bin.snapshot() { giveUp.set(seen) }
                bin.abandonAll(); NSLog("OptOutRun: gave up a site, its pages were ended")
            }
        }
    }

    /// Fills and sends the form in a hidden web view, then takes a screenshot of whatever the page showed at the end.
    func submitCapturing(_ form: OptOutForm, plan: FillPlan, dryRun: Bool) async -> SubmitEvidence {
        if let person { return await FormRun.runLive(url: form.page, html: nil, person: person, dryRun: dryRun, maxWait: maxWait, capture: !dryRun, advertisingID: advertisingID) }
        return await FormRun.run(url: form.page, html: nil, plan: plan, dryRun: dryRun, maxWait: maxWait, capture: !dryRun)
    }

    /// Test hook: run the same steps against HTML the test supplies.
    func submit(html: String, plan: FillPlan, dryRun: Bool) async -> SubmitOutcome {
        await FormRun.run(url: nil, html: html, plan: plan, dryRun: dryRun, maxWait: maxWait, capture: false).outcome
    }

    /// Test hook: fill and send a local page, then return the page title it set, so a test can see what the form received.
    @MainActor
    func submitReturningTitle(html: String, plan: FillPlan) async -> String {
        let session = WebViewSession.make()
        defer { session.close() }
        guard (try? await session.loadHTML(html)) != nil else { return "" }
        await session.settlePage(maxWait: 5)
        _ = await session.fillFields(plan.values)
        let mark = await session.pageMark()
        _ = await session.pressSubmit(for: plan.values)
        await session.settleAfterPress(from: mark, changeWithin: 4, maxWait: 6)
        return await session.pageTitle()
    }
}

extension FormRun {

    @MainActor
    static func run(url: URL?, html: String?, plan: FillPlan, dryRun: Bool, maxWait: TimeInterval, capture: Bool = false) async -> SubmitEvidence {
        let session = WebViewSession.make()
        defer { session.close() }
        do {
            if let html { try await session.loadHTML(html) }
            else if let url, url.isSecureWebPage { try await session.load(URLRequest(url: url)) }
            else { return SubmitEvidence(outcome: .failed("not a secure page")) }
        } catch { return SubmitEvidence(outcome: .failed("the page would not load")) }
        let outcome = await steps(session, plan: plan, dryRun: dryRun, maxWait: maxWait)
        // What the page shows at the end: the confirmation, or whatever stopped the form.
        return SubmitEvidence(outcome: outcome, screenshot: capture ? await session.screenshotJPEG() : nil)
    }

    @MainActor
    private static func steps(_ session: WebViewSession, plan: FillPlan, dryRun: Bool, maxWait: TimeInterval) async -> SubmitOutcome {
        await session.settlePage(maxWait: 10)
        _ = await session.declineBanner()

        if let refused = await session.accessRefused() { return refused }
        if await session.pageLooksMissing() { return .failed(FormRun.pageGone) }
        if await session.hasTermsPrompt() { return .challenged("a terms prompt that you need to accept yourself") }
        if let why = await session.visibleChallenge() { return .challenged(why) }

        let filled = await session.fillFields(plan.values)
        if filled == 0 { return .failed("the form's fields were not on the page") }
        if dryRun { return .filledNotSubmitted }
        if await session.pendingCertification() != nil { return .challenged("a certification box that you must tick yourself") }

        let before = await session.visibleText()
        let mark = await session.pageMark()
        guard await session.pressSubmit(for: plan.values) else { return .failed("no submit button found") }
        await session.settleAfterPress(from: mark, changeWithin: SiteRun.wait(upTo: 6), maxWait: maxWait)
        if let why = await session.visibleChallenge() { return .challenged(why) }
        // Only what appeared after sending counts: a page that already said "request received" somewhere (hidden templates, footers,
        // policy text) is not a confirmation.
        return WebFormSubmitter.classifyAfterSending(before: before, after: await session.visibleText())
    }
}

extension WebViewSession {
    func settlePage(maxWait: TimeInterval) async { await settle(maxWait: maxWait) }

    /// After a press of send: first the page's answer must start (the page changes or a load begins; a slow phone or site can take seconds), at most
    /// `changeWithin`; then the page settles. Every press of send waits this way (`FormRun.steps`, `WebAssistedPage.send`), never a bare settle: right after a
    /// press the old page is still loaded and unchanged, and a settle alone called it done before the answer arrived.
    func settleAfterPress(from mark: String, changeWithin: TimeInterval, maxWait: TimeInterval) async {
        _ = await waitForChange(from: mark, upTo: changeWithin)
        await settle(maxWait: maxWait)
    }

    /// A picture of the page as it is now, as a compressed JPEG. The web view is kept at phone size, so the picture reads like a
    /// phone screen.
    func screenshotJPEG(quality: CGFloat = 0.6, aroundForm token: String? = nil) async -> Data? {
        MainThreadWatch.note("screenshot")
        defer { MainThreadWatch.note("after screenshot") }
        // iOS does not draw a web view while the app is off the screen, so a picture asked for then never comes back. A background run waited for it until
        // the site went quiet and gave the site up, before pressing send or after its answer had been read: 163 of a run's 204 sites in the export of
        // 2026-11-24, every one while the app was away. Off the screen there is no picture; the page's words are still kept.
        guard UIApplication.shared.applicationState == .active else { RunStep.note("no picture: the app is off the screen"); return nil }
        if webView.frame.isEmpty { webView.frame = CGRect(x: 0, y: 0, width: 390, height: 800) }
        // The web view is kept almost invisible in a hidden window; a snapshot would inherit that and come out nearly transparent.
        let previousAlpha = webView.alpha
        webView.alpha = 1
        defer { webView.alpha = previousAlpha }
        // Capture the whole page (up to a limit), so the result a site shows below the form is in the picture.
        let pageHeight = ((try? await webView.evaluateJavaScript("Math.max(document.body.scrollHeight, document.documentElement.scrollHeight)")) as? Double) ?? 800
        let originalFrame = webView.frame
        // A snapshot taller than about 8000 pixels comes out blank, so a long page is cropped to a window around the form.
        let capHeight: CGFloat = 2400
        let fullHeight = min(max(800, CGFloat(pageHeight)), 6000)
        // Resized and made opaque only while off the screen, so the person never sees the page flash up behind the app.
        webView.frame = CGRect(x: -10_000, y: 0, width: originalFrame.width, height: fullHeight)
        defer { webView.frame = originalFrame }
        try? await Task.sleep(nanoseconds: 400_000_000)
        var top: CGFloat = 0
        if let token, let y = (try? await webView.evaluateJavaScript(PageScript.call("form-top", token))) as? Double {
            top = max(0, CGFloat(y) - 200)
        }
        let config = WKSnapshotConfiguration()
        config.rect = CGRect(x: 0, y: min(top, max(0, fullHeight - 800)), width: webView.bounds.width, height: min(capHeight, fullHeight - min(top, max(0, fullHeight - 800))))
        let taken: UIImage?
        do { taken = try await webView.takeSnapshot(configuration: config) } catch { NSLog("OptOutRun: snapshot failed: \(error) frame=\(webView.frame) bounds=\(webView.bounds) rect=\(config.rect)"); taken = nil }
        guard let image = taken else { return nil }
        // A page without its own background snapshots with transparency, which a JPEG shows as black: paint it on white first. Done off the main thread, at 2x:
        // a long page at the screen's 3x is some 8 million pixels, and painting and encoding it on the main thread froze the app for every site of a run.
        return await Task.detached(priority: .utility) { () -> Data? in
            let format = UIGraphicsImageRendererFormat(); format.scale = min(2, image.scale); format.opaque = true
            let flat = UIGraphicsImageRenderer(size: image.size, format: format).image { ctx in
                UIColor.white.setFill(); ctx.fill(CGRect(origin: .zero, size: image.size))
                image.draw(at: .zero)
            }
            return flat.jpegData(compressionQuality: quality)
        }.value
    }

    /// True when the page just loaded is an error page, which means the recorded link has moved or died.
    /// The site answered 401, 403 or 451. A firewall's waiting page ("Just a moment...") is given up to 10 seconds to pass by itself, as a page whose check
    /// passes does; one still there is a human check, the person's to clear. Otherwise the site refused the connection: blocked, not gone (the link is right).
    /// Nil when the page is there to work on.
    func accessRefused() async -> SubmitOutcome? {
        guard LinkRules.refusesAccess(status: httpStatus) else { return nil }
        var waited: TimeInterval = 0
        let limit = SiteRun.wait(upTo: 10)
        while LinkRules.refusesAccess(status: httpStatus), LinkRules.isChallengePage(await visibleText()), waited < limit {
            try? await Task.sleep(nanoseconds: 500_000_000); waited += 0.5
        }
        guard LinkRules.refusesAccess(status: httpStatus) else { await settlePage(maxWait: 6); return nil }       // it passed: the page itself has loaded
        // The waiting page is named as what it is (`visible-challenge` reads its "Verifying you are human" as a bare "a human check").
        if LinkRules.isChallengePage(await visibleText()) { return .challenged(AutoOptOut.firewallCheck) }
        if let why = await visibleChallenge() { return .challenged(why) }
        return .failed(FormRun.pageRefused)
    }

    func pageLooksMissing() async -> Bool {
        let text = await visibleText()
        return LinkRules.isErrorPage(PageSnapshot(url: webView.url ?? URL(string: "https://invalid.example")!, status: httpStatus,
                                                  title: String(text.prefix(120)), text: text))
    }
    func declineBanner() async -> Bool { await declineConsentBanner() }
    func hasTermsPrompt() async -> Bool { await findTermsGate() != nil }

    /// Brings the human check into view so the person does not have to hunt for it.
    func scrollChallengeIntoView() async {
        let js = PageScript.source("scroll-challenge-into-view")
        _ = try? await webView.evaluateJavaScript(js)
    }

    func pageTitle() async -> String { (try? await webView.evaluateJavaScript("document.title")) as? String ?? "" }

    /// True when the page changed on screen since the last call and has been still for a moment (a window opened, the next step appeared, a message showed).
    /// A watcher inside the page (a MutationObserver) records changes at no cost while nothing happens; the app asks for the flag every second or so.
    /// A page that has just loaded, or has no watcher yet, counts as changed. Marks the app puts on the form (`data-ook`) are not changes.
    /// True while the person has the cursor in a box on the page and has touched or typed in the last 45 seconds: nothing may be clicked, scrolled or filled then.
    func userIsTyping() async -> Bool {
        let js = PageScript.source("user-is-typing")
        return (try? await webView.evaluateJavaScript(js)) as? Bool ?? false
    }

    /// How many times the person pressed a button, link or Enter on the page (this page load), or nil if it cannot be read.
    func userPresses() async -> Int? { (try? await webView.evaluateJavaScript("window.__ookPress||0")) as? Int }

    /// The error messages the page shows anywhere, the form's frame included (`page-errors`).
    func pageErrors() async -> [String] {
        let js = PageScript.source("page-errors")
        var found: [String] = []
        for frame in [nil] + (activeFrame.map { [$0] } ?? []) {
            let raw = (frame == nil ? try? await webView.evaluateJavaScript(js) : try? await webView.evaluateJavaScript(js, in: frame, contentWorld: .page)) as? String
            found += (raw?.data(using: .utf8)).flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
        }
        return Array(found.prefix(3))
    }

    func pageChanged() async -> Bool {
        let js = PageScript.source("page-changed")
        var changed = (try? await webView.evaluateJavaScript(js)) as? Bool ?? false
        if let f = activeFrame, (try? await webView.evaluateJavaScript(js, in: f, contentWorld: .page)) as? Bool == true { changed = true }
        return changed
    }

    /// The text currently on screen (what is inside the viewport), from the page and from the frame the form is in. Cheap enough to read every few seconds.
    func viewportText() async -> String {
        let js = PageScript.source("viewport-text")
        let page = (try? await webView.evaluateJavaScript(js)) as? String ?? ""
        guard let f = activeFrame else { return page }
        let inside = (try? await webView.evaluateJavaScript(js, in: f, contentWorld: .page)) as? String ?? ""
        return inside.isEmpty ? page : page + "\n" + inside
    }

    func visibleText() async -> String {
        let page = (try? await webView.evaluateJavaScript("document.title + '\\n' + (document.body ? document.body.innerText : '')")) as? String ?? ""
        // The answer a site gives after sending often appears inside the frame the form was in.
        guard let f = activeFrame else { return page }
        let inside = (try? await webView.evaluateJavaScript("document.body ? document.body.innerText : ''", in: f, contentWorld: .page)) as? String ?? ""
        return inside.isEmpty ? page : page + "\n" + inside
    }

    /// A human check a person has to act on, as opposed to an invisible one that passes by itself. Never solved here.
    func visibleChallenge() async -> String? {
        let js = PageScript.source("visible-challenge")
        return (try? await webView.evaluateJavaScript(js)) as? String
    }

    /// The text of an unticked checkbox that asks the person to certify, authorize or acknowledge something. Only they can tick it:
    /// a certification made for someone by software is not theirs. Nil when there is none.
    func pendingCertification() async -> String? {
        let js = PageScript.source("pending-certification")
        return (try? await webView.evaluateJavaScript(js)) as? String
    }

    /// Ticks unticked boxes that only say "I confirm that I am the person associated with this email": a plain statement about the
    /// account owner, who allowed it. Legal certifications, agent statements and terms are left alone (same rule as
    /// `FormFiller.isSelfIdentityBox`). Returns how many were ticked.
    func tickIdentityBoxes() async -> Int {
        let js = PageScript.source("tick-identity-boxes")
        return ((try? await webView.evaluateJavaScript(js)) as? Int) ?? 0
    }

    /// Puts each value into its field, matching a dropdown's options by code or name. Returns how many fields were filled.
    func fillFields(_ allValues: [FieldValue]) async -> Int {
        if allValues.contains(where: { $0.type == FormFiller.confirmIdentityType }) { _ = await tickIdentityBoxes() }
        let values = allValues.filter { $0.type != FormFiller.confirmIdentityType }
        let payload = values.map { ["name": $0.name, "candidates": $0.candidates] as [String: Any] }
        guard let data = try? JSONSerialization.data(withJSONObject: payload), let json = String(data: data, encoding: .utf8) else { return 0 }
        let js = PageScript.call("fill-fields", json: [json])
        return ((try? await webView.evaluateJavaScript(js)) as? Int) ?? 0
    }

    /// Presses the form's own submit button (never one that says agree or accept), or submits the form directly.
    func pressSubmit(for values: [FieldValue]) async -> Bool {
        let first = values.first?.name ?? ""
        let js = PageScript.call("press-submit", first)
        let answer = try? await webView.evaluateJavaScript(js)
        pressHeldForEmptyBox = (answer as? String) == "invalid"
        let pressed = (answer as? Bool) ?? false
        if pressed { SiteRun.markSent?() }          // a background run's watchdog now knows the form went to the site (`SiteRun`)
        return pressed
    }

}

// MARK: Reading a page's links and forms, for finding a moved opt-out page

/// Describes a page from its live DOM, so pages built by JavaScript can be read too. Used by the link finder to heal moved links.
struct WebPageInspector: PageInspector {
    var maxWait: TimeInterval = 8

    func snapshot(_ url: URL) async -> PageSnapshot? {
        guard url.isSecureWebPage else { return nil }
        return await WebInspection.run(url: url, html: nil, maxWait: maxWait)
    }

    /// Test hook: describe HTML the test supplies.
    func snapshot(html: String, url: URL) async -> PageSnapshot? {
        await WebInspection.run(url: url, html: html, maxWait: maxWait)
    }
}

@MainActor
private enum WebInspection {
    static func run(url: URL, html: String?, maxWait: TimeInterval) async -> PageSnapshot? {
        let session = WebViewSession.make()
        defer { session.close() }
        do {
            if let html { try await session.loadHTML(html) } else { try await session.load(URLRequest(url: url)) }
        } catch { return nil }
        await session.settlePage(maxWait: maxWait)
        _ = await session.declineBanner()
        return await session.describePage(fallbackURL: url)
    }
}

extension WebViewSession {
    /// The title, visible text, links and forms of the current page.
    func describePage(fallbackURL: URL) async -> PageSnapshot? {
        let js = PageScript.source("describe-page")
        guard let json = (try? await webView.evaluateJavaScript(js)) as? String, let data = json.data(using: .utf8),
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let links = (o["links"] as? [[String: Any]] ?? []).compactMap { l -> LinkSnapshot? in
            guard let h = (l["href"] as? String).flatMap(URL.init(string:)) else { return nil }
            return LinkSnapshot(href: h, text: l["text"] as? String ?? "")
        }
        let forms = (o["forms"] as? [[String: Any]] ?? []).map { f -> FormSnapshot in
            let fields = (f["fields"] as? [[String: Any]] ?? []).map { FormField(type: $0["type"] as? String ?? "text", name: $0["name"] as? String ?? "", label: $0["label"] as? String ?? "") }
            return FormSnapshot(action: (f["action"] as? String).flatMap(URL.init(string:)), method: f["method"] as? String ?? "get",
                                fields: fields, hasSubmit: f["hasSubmit"] as? Bool ?? false)
        }
        return PageSnapshot(url: (o["url"] as? String).flatMap(URL.init(string:)) ?? fallbackURL, status: httpStatus,
                            title: o["title"] as? String ?? "", text: o["text"] as? String ?? "", links: links, forms: forms)
    }
}


/// Which background-run site the web views made now belong to, so they report the page's signs of life to that run's watchdog.
enum PageActivity {
    @TaskLocal static var report: (@Sendable () -> Void)?
    /// The web views made for that site, so they can be ended when the run gives the site up.
    @TaskLocal static var bin: SessionBin?
}

/// Whether a background-run site's form has been sent (set from the work, read when the site is given up).
final class SentFlag: @unchecked Sendable {
    private let lock = NSLock(); private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}

/// The web views one background-run site made. When the run gives the site up (its work is cancelled), they are all ended (`WebViewSession.abandon`).
@MainActor
final class SessionBin {
    private var sessions: [WeakSession] = []
    private(set) var ended = false
    func add(_ s: WebViewSession) {
        if ended { s.abandon(); return }
        sessions.append(WeakSession(s))
    }
    /// What the site's latest page shows now: its text and a screenshot (for a site given up after its form was sent).
    func snapshot() async -> SubmitEvidence? {
        guard let session = sessions.last?.value else { return nil }
        // Read now, for at most 4 seconds: a page whose answer is still loading may not answer until the load ends. Then the page as it was just before send was
        // pressed is what the person sees (a site that never answered its form's post kept no screenshot at all).
        let done = Once()
        let live: SubmitEvidence? = await withCheckedContinuation { (c: CheckedContinuation<SubmitEvidence?, Never>) in
            Task { @MainActor in
                let text = await session.viewportText()
                let shot = await session.screenshotJPEG(aroundForm: session.chosenForm)
                if done.claim() { c.resume(returning: shot == nil && text.isEmpty ? nil : SubmitEvidence(outcome: .failed(AutoOptOut.sentUnconfirmed), screenshot: shot, pageText: text)) }
            }
            Task { try? await Task.sleep(nanoseconds: 4_000_000_000); if done.claim() { c.resume(returning: nil) } }
        }
        return live ?? session.beforePress
    }
    private final class Once: @unchecked Sendable {
        private let lock = NSLock(); private var taken = false
        func claim() -> Bool { lock.lock(); defer { lock.unlock() }; if taken { return false }; taken = true; return true }
    }
    func abandonAll() {
        ended = true
        for s in sessions { s.value?.abandon() }
        sessions = []
    }
    private struct WeakSession { weak var value: WebViewSession?; init(_ v: WebViewSession) { value = v } }
}

extension WebViewSession {
    /// Posts (at most once a second) when the page changes or a request it made comes back. Added only for a background run's site.
    static let activityScript = PageScript.source("activity")
}

/// Hands the page's signs of life to its session.
private final class ActivityReporter: NSObject, WKScriptMessageHandler {
    weak var session: WebViewSession?
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        Task { @MainActor in self.session?.touch() }
    }
}

/// Receives the report each frame with inputs sends, and hands its frame handle to the session.
private final class FrameReporter: NSObject, WKScriptMessageHandler {
    weak var session: WebViewSession?
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard !message.frameInfo.isMainFrame, let body = message.body as? [String: Any], let href = body["href"] as? String else { return }
        let info = message.frameInfo
        Task { @MainActor in self.session?.noteFrameFromReporter(info, href: href) }
    }
}

extension WebViewSession {
    @MainActor func noteFrameFromReporter(_ info: WKFrameInfo, href: String) { frames.removeAll { $0.href == href }; frames.append((info, href)) }
}

/// A web view that shows no bar of its own above the keyboard (the system's previous / next / done controls for the page's boxes): the one keyboard-down button
/// (`Keyboard.swift`) is the only control there, over a page as over every other screen.
final class NoAccessoryWebView: WKWebView {
    override var inputAccessoryView: UIView? { nil }

    /// Parked out of sight (a run working in the background): a box the page focuses, by `autofocus`, its own script or a page script, must not take the
    /// keyboard, nor take it from a box the person is typing in elsewhere in the app. The page's own focus still moves, so filling is unchanged. WebKit's
    /// content view asks the web view to become first responder, so refusing here covers both. Cleared in `WebViewSession.presentable()`.
    var parked = false {
        didSet { if parked, isFirstResponder || subviews.contains(where: { $0.isFirstResponder }) { endEditing(true) } }
    }
    override var canBecomeFirstResponder: Bool { parked ? false : super.canBecomeFirstResponder }
    override func becomeFirstResponder() -> Bool { parked ? false : super.becomeFirstResponder() }
}


/// Starts WebKit while the app opens, so the first page of a run does not. The first web view an app makes loads WebKit and starts its helper processes on
/// the main thread: on GitHub's simulator that held the screen for about 2 seconds as a run made its first page (2026-12-04 and 05,
/// `testTheScreenKeepsAnsweringWhileARunWorks`), while the person may be scrolling. One blank web view, with nothing stored and no network, is made a
/// moment after launch and kept until the first real page is made (or a minute), so WebKit is already up when a run needs it.
@MainActor enum WebKitWarmUp {
    private static var view: WKWebView?
    private static var started = false

    static func start() {
        guard !started else { return }
        started = true
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let blank = WKWebView(frame: CGRect(x: 0, y: 0, width: 10, height: 10), configuration: config)
        blank.loadHTMLString("<html></html>", baseURL: nil)
        view = blank
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { done() }
    }

    /// A real page was made (or the minute is up): the blank one is let go.
    static func done() { view = nil; started = true }          // a run that made its page first needs no warm-up
}
