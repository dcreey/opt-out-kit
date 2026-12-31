import UIKit
import WebKit
import OptOutKitCore

struct WebViewFetcher: PageFetcher {
    var maxWait: TimeInterval = 14
    var termsPolicy: TermsPolicy?

    func fetch(_ url: URL) async throws -> FetchedPage {
        guard url.isSecureWebPage else { throw URLError(.unsupportedURL) }
        return try await WebViewSession.run(maxWait: maxWait, terms: termsPolicy, domain: url.host ?? "") { session in
            try await session.load(URLRequest(url: url))
        }
    }

    // WKWebView drops the body on direct POST requests, so load the origin first then submit a real form.
    func post(_ url: URL, body: String) async throws -> FetchedPage {
        guard url.isSecureWebPage, let origin = URL(string: "/", relativeTo: url)?.absoluteURL else { throw URLError(.unsupportedURL) }
        return try await WebViewSession.run(maxWait: maxWait, terms: termsPolicy, domain: url.host ?? "") { session in
            try await session.load(URLRequest(url: origin))
            try await session.submitForm(action: url, body: body)
        }
    }

    func render(html: String, domain: String = "example.test") async throws -> FetchedPage {
        try await WebViewSession.run(maxWait: maxWait, terms: termsPolicy, domain: domain) { session in try await session.loadHTML(html) }
    }
}

@MainActor
final class WebViewSession: NSObject, WKNavigationDelegate, WKUIDelegate {
    let webView: WKWebView
    private var status = 200
    var chosenForm: String?
    private var loadContinuation: CheckedContinuation<Void, Error>?
    private var waitSerial = 0
    var frames: [(info: WKFrameInfo, href: String)] = []
    var activeFrame: WKFrameInfo?
    var pressHeldForEmptyBox = false
    var stateNotOffered: String?
    var beforePress: SubmitEvidence?
    private let reporter = FrameReporter()
    private let activity: (@Sendable () -> Void)? = PageActivity.report
    private let activityReporter = ActivityReporter()
    func touch() { activity?() }
    private(set) var abandoned = false

    func evaluate(_ js: String) async throws -> Any? {
        if abandoned { throw CancellationError() }
        let r = try await webView.evaluateJavaScript(js)
        touch()
        return r
    }

    func evaluate(_ js: String, in frame: WKFrameInfo, contentWorld: WKContentWorld) async throws -> Any? {
        if abandoned { throw CancellationError() }
        let r = try await webView.evaluateJavaScript(js, in: frame, contentWorld: contentWorld)
        touch()
        return r
    }

    func abandon() {
        guard !abandoned else { return }
        abandoned = true
        close()
        webView.configuration.userContentController.removeAllScriptMessageHandlers()
        resume(CancellationError(), force: true)
    }

    var httpStatus: Int { status }
    static func make() -> WebViewSession { WebViewSession() }
    func close() { webView.stopLoading(); webView.removeFromSuperview() }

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
        let ucc = config.userContentController
        ucc.addUserScript(WKUserScript(source: PageScript.source("global-privacy-control"), injectionTime: .atDocumentStart, forMainFrameOnly: false))
        ucc.add(reporter, contentWorld: .page, name: "ookFrame")
        ucc.addUserScript(WKUserScript(source: PageScript.source("frame-reporter"), injectionTime: .atDocumentEnd, forMainFrameOnly: false))
        ucc.addUserScript(WKUserScript(source: PageScript.source("touch-tracker"), injectionTime: .atDocumentStart, forMainFrameOnly: false))
        if activity != nil {
            ucc.add(activityReporter, contentWorld: .page, name: "ookActivity")
            ucc.addUserScript(WKUserScript(source: Self.activityScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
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
        // Park invisibly behind the key window so page timers run without blocking accessibility or stealing focus.
        webView.alpha = 0.01
        webView.accessibilityElementsHidden = true
        (webView as? NoAccessoryWebView)?.parked = true
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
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
        defer { close() }
        try await steps(self)
        await settlePage(maxWait: maxWait)
        if await declineBanner() { await settlePage(maxWait: 6) }
        var gateLeftAlone = false
        if let gate = await findTermsGate() {
            if !(await acceptTerms(gate, policy: terms, domain: domain, settleWait: maxWait)) { gateLeftAlone = true }
        }
        var text = (try? await webView.evaluateJavaScript("document.title + '\\n' + (document.body ? document.body.innerText : '')")) as? String ?? ""
        if gateLeftAlone { text += "\n" + Rechecker.termsGateMarker }
        return FetchedPage(status: status, text: text)
    }

    // MARK: Terms prompts

    func acceptTermsIfAllowed(policy: TermsPolicy?, domain: String) async -> Bool {
        guard let gate = await findTermsGate() else { return false }
        return await acceptTerms(gate, policy: policy, domain: domain, settleWait: 8)
    }

    private func acceptTerms(_ gate: (prompt: String, links: [URL]), policy: TermsPolicy?, domain: String, settleWait: TimeInterval) async -> Bool {
        guard let policy,
              case .accept(let paragraphs, let version) = await policy.decide(domain: domain, prompt: gate.prompt, documentLinks: gate.links),
              await clickAgree() else { return false }
        await policy.accepted(domain: domain, paragraphs: paragraphs, libraryVersion: version)
        await settlePage(maxWait: settleWait)
        return true
    }

    private static let gatePattern = #"acceptable use policy|by clicking [“"']?i agree|i agree.{0,120}(terms|policy)|accept (the )?terms|you must agree|j'accepte.{0,120}(conditions|politique)|accepter les conditions|acepto.{0,120}(términos|condiciones|política)|aceptar los términos|ich stimme.{0,120}(bedingungen|datenschutz)|nutzungsbedingungen akzeptieren"#

    private func findTermsGate() async -> (prompt: String, links: [URL])? {
        let raw = try? await webView.evaluateJavaScript(PageScript.call("find-terms-gate", Self.gatePattern))
        guard let json = raw as? String, let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let prompt = object["prompt"] as? String else { return nil }
        return (prompt, ((object["links"] as? [String]) ?? []).compactMap(URL.init(string:)))
    }

    private func clickAgree() async -> Bool {
        ((try? await webView.evaluateJavaScript(PageScript.call("click-agree", Self.gatePattern))) as? Bool) ?? false
    }

    func declineBanner() async -> Bool {
        ((try? await webView.evaluateJavaScript(PageScript.source("decline-consent-banner"))) as? Bool) ?? false
    }

    // MARK: Loading

    func load(_ request: URLRequest, within budget: TimeInterval? = nil) async throws {
        let deadline = budget.map { Date().addingTimeInterval($0) }
        var request = request
        request.setValue("1", forHTTPHeaderField: "Sec-GPC")
        if request.value(forHTTPHeaderField: "Accept-Language") == nil { request.setValue("\(Loc.language),en;q=0.5", forHTTPHeaderField: "Accept-Language") }
        request.timeoutInterval = deadline.map { max(4, $0.timeIntervalSinceNow) } ?? 45
        var attempt = 0
        while true {
            MainThreadWatch.note("loading a page")
            do { try await wait(limit: deadline == nil ? 50 : request.timeoutInterval + 1) { self.webView.load(request) }; MainThreadWatch.note("page loaded"); return }
            catch {
                attempt += 1
                if let deadline {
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

    static func isTransient(_ error: Error) -> Bool {
        let e = error as NSError
        if e.domain == NSURLErrorDomain { return [NSURLErrorTimedOut, NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost, NSURLErrorNotConnectedToInternet, NSURLErrorDNSLookupFailed].contains(e.code) }
        return e.domain == "WebKitErrorDomain" && e.code == 102
    }

    func loadHTML(_ html: String) async throws {
        let base = URL(string: "https://example.invalid/")
        // Retry transient WebKit InvalidTransition errors on back-to-back HTML loads.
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
        SiteRun.markSent?()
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
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(limit * 1_000_000_000))
                if self?.waitSerial == mine { self?.resume(URLError(.timedOut), force: true) }
            }
        }
    }

    func settlePage(maxWait: TimeInterval) async {
        MainThreadWatch.note("waiting for the page to settle")
        let deadline = Date().addingTimeInterval(maxWait)
        var last = -1, stable = 0
        while Date() < deadline, !abandoned, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: UInt64(PageSettle.pollEvery * 1_000_000_000))
            let probe = (try? await webView.evaluateJavaScript("(document.readyState||'') + '|' + (document.body ? document.body.innerText : '')")) as? String ?? ""
            if PageSettle.quietLook(ready: probe.hasPrefix("complete|"), navigating: webView.isLoading, sameText: probe.count == last, text: probe) { stable += 1 } else { stable = 0 }
            last = probe.count
            if PageSettle.settled(sameFor: stable) { return }
        }
    }

    // MARK: WKUIDelegate & WKNavigationDelegate

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if navigationAction.targetFrame == nil || navigationAction.targetFrame?.isMainFrame == false,
           let url = navigationAction.request.url, url.scheme == "http" || url.isSecureWebPage { webView.load(navigationAction.request) }
        return nil
    }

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

    private func resume(_ error: Error?, force: Bool = false) {
        if let error, !force, (error as NSError).domain == NSURLErrorDomain, (error as NSError).code == NSURLErrorCancelled { return }
        guard let c = loadContinuation else { return }
        loadContinuation = nil
        if let error { c.resume(throwing: error) } else { c.resume() }
    }

    static let activityScript = PageScript.source("activity")
    func noteFrameFromReporter(_ info: WKFrameInfo, href: String) { frames.removeAll { $0.href == href }; frames.append((info, href)) }
}

// MARK: Opt-out forms

struct WebFormSubmitter: FormSubmitter {
    var maxWait: TimeInterval = 20
    var person: Person?
    var advertisingID: String?

    nonisolated static func classifyAfterSending(before: String, after: String) -> SubmitOutcome {
        let added = FormRun.newText(before: before, after: after)
        return added.isEmpty ? .failed("nothing on the page changed after sending") : FormRun.classifyConfirmed(added)
    }

    func submit(_ form: OptOutForm, plan: FillPlan, dryRun: Bool) async -> SubmitOutcome {
        await FormRun.run(url: form.page, html: nil, plan: plan, dryRun: dryRun, maxWait: maxWait, capture: false).outcome
    }

    var reportsActivity: Bool { true }

    func submitCapturing(_ form: OptOutForm, plan: FillPlan, dryRun: Bool, activity: @escaping @Sendable () -> Void) async -> SubmitEvidence {
        await submitCapturing(form, plan: plan, dryRun: dryRun, activity: activity, giveUp: GiveUpCapture())
    }

    func submitCapturing(_ form: OptOutForm, plan: FillPlan, dryRun: Bool, activity: @escaping @Sendable () -> Void, giveUp: GiveUpCapture) async -> SubmitEvidence {
        let bin = await MainActor.run { SessionBin() }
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

    func submitCapturing(_ form: OptOutForm, plan: FillPlan, dryRun: Bool) async -> SubmitEvidence {
        if let person { return await FormRun.runLive(url: form.page, html: nil, person: person, dryRun: dryRun, maxWait: maxWait, capture: !dryRun, advertisingID: advertisingID) }
        return await FormRun.run(url: form.page, html: nil, plan: plan, dryRun: dryRun, maxWait: maxWait, capture: !dryRun)
    }

    func submit(html: String, plan: FillPlan, dryRun: Bool) async -> SubmitOutcome {
        await FormRun.run(url: nil, html: html, plan: plan, dryRun: dryRun, maxWait: maxWait, capture: false).outcome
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
        let before = await session.visibleText(), mark = await session.pageMark()
        guard await session.pressSubmit(for: plan.values) else { return .failed("no submit button found") }
        await session.settleAfterPress(from: mark, changeWithin: SiteRun.wait(upTo: 6), maxWait: maxWait)
        if let why = await session.visibleChallenge() { return .challenged(why) }
        return WebFormSubmitter.classifyAfterSending(before: before, after: await session.visibleText())
    }
}

extension WebViewSession {
    func settleAfterPress(from mark: String, changeWithin: TimeInterval, maxWait: TimeInterval) async {
        _ = await waitForChange(from: mark, upTo: changeWithin)
        await settlePage(maxWait: maxWait)
    }

    func screenshotJPEG(quality: CGFloat = 0.6, aroundForm token: String? = nil) async -> Data? {
        MainThreadWatch.note("screenshot")
        defer { MainThreadWatch.note("after screenshot") }
        // WKWebView snapshots hang when the app is backgrounded.
        guard UIApplication.shared.applicationState == .active else { RunStep.note("no picture: the app is off the screen"); return nil }
        if webView.frame.isEmpty { webView.frame = CGRect(x: 0, y: 0, width: 390, height: 800) }
        let previousAlpha = webView.alpha, originalFrame = webView.frame
        webView.alpha = 1
        defer { webView.alpha = previousAlpha; webView.frame = originalFrame }
        let pageHeight = ((try? await webView.evaluateJavaScript("Math.max(document.body.scrollHeight, document.documentElement.scrollHeight)")) as? Double) ?? 800
        let capHeight: CGFloat = 2400, fullHeight = min(max(800, CGFloat(pageHeight)), 6000)
        // Move off-screen while temporarily opaque so the hidden view never flashes behind the app.
        webView.frame = CGRect(x: -10_000, y: 0, width: originalFrame.width, height: fullHeight)
        try? await Task.sleep(nanoseconds: 400_000_000)
        var top: CGFloat = 0
        if let token, let y = (try? await webView.evaluateJavaScript(PageScript.call("form-top", token))) as? Double { top = max(0, CGFloat(y) - 200) }
        let y = min(top, max(0, fullHeight - 800))
        let config = WKSnapshotConfiguration()
        config.rect = CGRect(x: 0, y: y, width: webView.bounds.width, height: min(capHeight, fullHeight - y))
        let taken: UIImage?
        do { taken = try await webView.takeSnapshot(configuration: config) } catch { NSLog("OptOutRun: snapshot failed: \(error) frame=\(webView.frame) bounds=\(webView.bounds) rect=\(config.rect)"); taken = nil }
        guard let image = taken else { return nil }
        // Flatten onto white off the main thread so transparent pages don't encode black in JPEG.
        return await Task.detached(priority: .utility) { () -> Data? in
            let format = UIGraphicsImageRendererFormat(); format.scale = min(2, image.scale); format.opaque = true
            let flat = UIGraphicsImageRenderer(size: image.size, format: format).image { ctx in
                UIColor.white.setFill(); ctx.fill(CGRect(origin: .zero, size: image.size))
                image.draw(at: .zero)
            }
            return flat.jpegData(compressionQuality: quality)
        }.value
    }

    func accessRefused() async -> SubmitOutcome? {
        guard LinkRules.refusesAccess(status: httpStatus) else { return nil }
        var waited: TimeInterval = 0
        let limit = SiteRun.wait(upTo: 10)
        while LinkRules.refusesAccess(status: httpStatus), LinkRules.isChallengePage(await visibleText()), waited < limit {
            try? await Task.sleep(nanoseconds: 500_000_000); waited += 0.5
        }
        guard LinkRules.refusesAccess(status: httpStatus) else { await settlePage(maxWait: 6); return nil }
        if LinkRules.isChallengePage(await visibleText()) { return .challenged(AutoOptOut.firewallCheck) }
        if let why = await visibleChallenge() { return .challenged(why) }
        return .failed(FormRun.pageRefused)
    }

    func pageLooksMissing() async -> Bool {
        let text = await visibleText()
        return LinkRules.isErrorPage(PageSnapshot(url: webView.url ?? URL(string: "https://invalid.example")!, status: httpStatus,
                                                  title: String(text.prefix(120)), text: text))
    }
    func hasTermsPrompt() async -> Bool { await findTermsGate() != nil }
    func scrollChallengeIntoView() async { _ = try? await webView.evaluateJavaScript(PageScript.source("scroll-challenge-into-view")) }
    func pageTitle() async -> String { (try? await webView.evaluateJavaScript("document.title")) as? String ?? "" }
    func userIsTyping() async -> Bool { (try? await webView.evaluateJavaScript(PageScript.source("user-is-typing"))) as? Bool ?? false }
    func userPresses() async -> Int? { (try? await webView.evaluateJavaScript("window.__ookPress||0")) as? Int }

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

    func viewportText() async -> String {
        let js = PageScript.source("viewport-text")
        let page = (try? await webView.evaluateJavaScript(js)) as? String ?? ""
        guard let f = activeFrame else { return page }
        let inside = (try? await webView.evaluateJavaScript(js, in: f, contentWorld: .page)) as? String ?? ""
        return inside.isEmpty ? page : page + "\n" + inside
    }

    func visibleText() async -> String {
        let page = (try? await webView.evaluateJavaScript("document.title + '\\n' + (document.body ? document.body.innerText : '')")) as? String ?? ""
        guard let f = activeFrame else { return page }
        let inside = (try? await webView.evaluateJavaScript("document.body ? document.body.innerText : ''", in: f, contentWorld: .page)) as? String ?? ""
        return inside.isEmpty ? page : page + "\n" + inside
    }

    func visibleChallenge() async -> String? { (try? await webView.evaluateJavaScript(PageScript.source("visible-challenge"))) as? String }
    func pendingCertification() async -> String? { (try? await webView.evaluateJavaScript(PageScript.source("pending-certification"))) as? String }
    func tickIdentityBoxes() async -> Int { ((try? await webView.evaluateJavaScript(PageScript.source("tick-identity-boxes"))) as? Int) ?? 0 }

    func fillFields(_ allValues: [FieldValue]) async -> Int {
        if allValues.contains(where: { $0.type == FormFiller.confirmIdentityType }) { _ = await tickIdentityBoxes() }
        let payload = allValues.filter { $0.type != FormFiller.confirmIdentityType }.map { ["name": $0.name, "candidates": $0.candidates] as [String: Any] }
        guard let data = try? JSONSerialization.data(withJSONObject: payload), let json = String(data: data, encoding: .utf8) else { return 0 }
        return ((try? await webView.evaluateJavaScript(PageScript.call("fill-fields", json: [json]))) as? Int) ?? 0
    }

    func pressSubmit(for values: [FieldValue]) async -> Bool {
        let answer = try? await webView.evaluateJavaScript(PageScript.call("press-submit", values.first?.name ?? ""))
        pressHeldForEmptyBox = (answer as? String) == "invalid"
        let pressed = (answer as? Bool) ?? false
        if pressed { SiteRun.markSent?() }
        return pressed
    }

    func describePage(fallbackURL: URL) async -> PageSnapshot? {
        guard let json = (try? await webView.evaluateJavaScript(PageScript.source("describe-page"))) as? String, let data = json.data(using: .utf8),
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let links = (o["links"] as? [[String: Any]] ?? []).compactMap { l -> LinkSnapshot? in
            (l["href"] as? String).flatMap(URL.init(string:)).map { LinkSnapshot(href: $0, text: l["text"] as? String ?? "") }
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

struct WebPageInspector: PageInspector {
    var maxWait: TimeInterval = 8

    func snapshot(_ url: URL) async -> PageSnapshot? {
        guard url.isSecureWebPage else { return nil }
        return await WebInspection.run(url: url, html: nil, maxWait: maxWait)
    }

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

enum PageActivity {
    @TaskLocal static var report: (@Sendable () -> Void)?
    @TaskLocal static var bin: SessionBin?
}

final class SentFlag: @unchecked Sendable {
    private let lock = NSLock(); private var value = false
    func set() { lock.withLock { value = true } }
    var isSet: Bool { lock.withLock { value } }
}

@MainActor
final class SessionBin {
    private var sessions: [WeakSession] = []
    private(set) var ended = false
    func add(_ s: WebViewSession) {
        if ended { s.abandon(); return }
        sessions.append(WeakSession(s))
    }
    func snapshot() async -> SubmitEvidence? {
        guard let session = sessions.last?.value else { return nil }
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
        func claim() -> Bool { lock.withLock { if taken { return false }; taken = true; return true } }
    }
    func abandonAll() {
        ended = true
        for s in sessions { s.value?.abandon() }
        sessions = []
    }
    private struct WeakSession { weak var value: WebViewSession?; init(_ v: WebViewSession) { value = v } }
}

private final class ActivityReporter: NSObject, WKScriptMessageHandler {
    weak var session: WebViewSession?
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        Task { @MainActor in self.session?.touch() }
    }
}

private final class FrameReporter: NSObject, WKScriptMessageHandler {
    weak var session: WebViewSession?
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard !message.frameInfo.isMainFrame, let body = message.body as? [String: Any], let href = body["href"] as? String else { return }
        let info = message.frameInfo
        Task { @MainActor in self.session?.noteFrameFromReporter(info, href: href) }
    }
}

final class NoAccessoryWebView: WKWebView {
    override var inputAccessoryView: UIView? { nil }
    // Refuse first-responder while parked in background so hidden forms never steal the keyboard.
    var parked = false {
        didSet { if parked, isFirstResponder || subviews.contains(where: { $0.isFirstResponder }) { endEditing(true) } }
    }
    override var canBecomeFirstResponder: Bool { parked ? false : super.canBecomeFirstResponder }
    override func becomeFirstResponder() -> Bool { parked ? false : super.becomeFirstResponder() }
}

// Pre-warm WebKit off the critical path so the first background run doesn't stall the UI.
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

    static func done() { view = nil; started = true }
}
