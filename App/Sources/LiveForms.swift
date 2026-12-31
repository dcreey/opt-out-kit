import Foundation
import WebKit
import OptOutKitCore

extension WebViewSession {
    func denyCookies() async -> String? { (try? await evaluate(PageScript.source("deny-cookies"))) as? String }

    func pageMark() async -> String {
        let text = (await evalLive("document.body ? document.body.innerText : ''")) as? String ?? ""
        return (webView.url?.absoluteString ?? "") + "|" + text
    }

    @discardableResult
    func waitForChange(from mark: String, upTo seconds: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline, !abandoned, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 250_000_000)
            if webView.isLoading { return true }
            if await pageMark() != mark { return true }
        }
        return false
    }

    func formsAppearing(upTo seconds: TimeInterval) async -> [LiveForm] {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline, !abandoned, !Task.isCancelled {
            let now = await discoverForms(waitForFrames: false)
            if LiveFormPicker.pick(now, pageContext: await pageContext()) != nil { return now }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        return await discoverForms()
    }

    func evalLive(_ js: String) async -> Any? {
        if let f = activeFrame { return try? await evaluate(js, in: f, contentWorld: .page) }
        return try? await evaluate(js)
    }

    private func evalJSONObject(_ js: String) async -> [String: Any]? {
        guard let raw = (await evalLive(js)) as? String, let data = raw.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private func evalLiveBool(_ script: String) async -> Bool { ((await evalLive(PageScript.source(script))) as? Bool) ?? false }
    private func evalNonEmptyString(_ js: String) async -> String? {
        let out = (await evalLive(js)) as? String
        return (out?.isEmpty ?? true) ? nil : out
    }

    func discoverForms(waitForFrames: Bool = true) async -> [LiveForm] {
        activeFrame = nil
        let main = await discoverFormsIn(), context = await pageContext()
        if LiveFormPicker.pick(main, pageContext: context) != nil { return main }
        var waitsForFrames = false
        if waitForFrames, frames.isEmpty { waitsForFrames = ((try? await evaluate("document.querySelectorAll('iframe').length")) as? Int ?? 0) > 0 }
        let deadline = Date().addingTimeInterval(waitsForFrames ? 2.5 : 0)
        var read = Set<String>()
        func searchFrames(onlyUnread: Bool) async -> [LiveForm]? {
            for frame in frames where !onlyUnread || !read.contains(frame.href) {
                read.insert(frame.href)
                activeFrame = frame.info
                let inside = await discoverFormsIn()
                if LiveFormPicker.pick(inside, pageContext: context) != nil { await scrollFrameIntoView(frame.href); return inside }
            }
            activeFrame = nil
            return nil
        }
        repeat {
            if let found = await searchFrames(onlyUnread: true) { return found }
            if Date() >= deadline || abandoned || Task.isCancelled { break }
            try? await Task.sleep(nanoseconds: 250_000_000)
        } while true
        if waitsForFrames, let found = await searchFrames(onlyUnread: false) { return found }
        activeFrame = nil
        return main
    }

    func scrollFrameIntoView(_ href: String) async { _ = try? await evaluate(PageScript.call("scroll-frame-into-view", href)) }

    func openFoldedForms() async -> [LiveForm]? {
        let count = (try? await evaluate("document.querySelectorAll('details:not([open])').length")) as? Int ?? 0
        guard count > 0 else { return nil }
        for i in 0..<min(count, 6) {
            let js = "(function(i){var ds=[].slice.call(document.querySelectorAll('details')).filter(function(d){return d.querySelector('input,select,textarea');}); var d=ds[i]; if(!d) return false; var s=d.querySelector('summary'); if(!s) return false; if(!d.open){s.scrollIntoView({block:'center'}); s.click();} return true;})(\(i));"
            guard (try? await evaluate(js)) as? Bool == true else { break }
            try? await Task.sleep(nanoseconds: 900_000_000)
            let after = await discoverFormsIn()
            if LiveFormPicker.pick(after, pageContext: await pageContext()) != nil { return after }
        }
        return nil
    }

    func discoverFormsDeep() async -> [LiveForm] {
        var first = await discoverForms()
        if LiveFormPicker.pick(first, pageContext: await pageContext()) != nil { return first }
        if await pageLooksUnbuilt() {
            first = await formsAppearing(upTo: 6)
            if LiveFormPicker.pick(first, pageContext: await pageContext()) != nil { return first }
        }
        if let opened = await openFoldedForms() { return opened }
        let startURL = webView.url, startMark = await pageMark()
        if let clicked = (try? await evaluate(PageScript.source("open-request-links"))) as? String, !clicked.isEmpty {
            try? await Task.sleep(nanoseconds: 300_000_000)
            let after: [LiveForm]
            if webView.isLoading || webView.url != startURL {
                await waitForChange(from: startMark, upTo: 4)
                await settlePage(maxWait: 6)
                after = await discoverForms()
            } else {
                after = await formsAppearing(upTo: 2.5)
            }
            if LiveFormPicker.pick(after, pageContext: await pageContext()) != nil { return after }
        }
        if await advanceToRequestForm(loose: true) != nil {
            let after = await formsAppearing(upTo: 2.5)
            if LiveFormPicker.pick(after, pageContext: await pageContext()) != nil { return after }
        }
        let before = await pageMark()
        guard let went = (try? await evaluate(PageScript.source("open-request-links-follow"))) as? String, !went.isEmpty else { return first }
        await waitForChange(from: before, upTo: 4)
        await settlePage(maxWait: 6)
        let after = await discoverForms()
        if LiveFormPicker.pick(after, pageContext: await pageContext()) != nil { return after }
        return await openFoldedForms() ?? first
    }

    func pageLooksUnbuilt() async -> Bool {
        let js = "(function(){var t=(document.body&&document.body.innerText||'').replace(/\\s+/g,' ').trim(); return /onetrust|trustarc|securiti|saymine|osano|ketch|transcend|datagrail|termly/i.test(location.hostname)||(t.length<300&&/loading|please wait|one moment/i.test(t));})()"
        return ((try? await evaluate(js)) as? Bool) ?? false
    }

    func discoverFormsIn() async -> [LiveForm] {
        guard let json = (await evalLive(PageScript.source("discover-forms"))) as? String, let data = json.data(using: .utf8) else { return [] }
        return (try? JSONDecoder().decode([LiveForm].self, from: data)) ?? []
    }

    func scanAndFill(person: Person, advertisingID: String? = nil) async -> Int {
        await settlePage(maxWait: 6)
        _ = await denyCookies()
        _ = await advanceToRequestForm()
        let forms = await discoverFormsDeep(), context = await pageContext()
        guard let picked = LiveFormPicker.pick(forms, pageContext: context) else { return 0 }
        chosenForm = picked.token
        let page = webView.url ?? URL(string: "https://invalid.example/")!
        let plan = FormFiller.plan(for: picked.asOptOutForm(page: page), signals: nil, person: person, advertisingID: advertisingID)
        var fill = await fillLive(plan.values, keepExisting: true)
        if await addAnotherBoxes(form: picked.token, emails: person.emails.count, phones: person.phones.count) > 0,
           let again = LiveFormPicker.pick(await discoverForms(), pageContext: await pageContext()) {
            chosenForm = again.token
            let grown = FormFiller.plan(for: again.asOptOutForm(page: page), signals: nil, person: person, advertisingID: advertisingID)
            let more = await fillLive(grown.values, keepExisting: true)
            fill = (max(fill.filled, more.filled), more.unmatchedRequired)
        }
        if fill.filled > 0 {
            _ = await chooseRequestOptions(form: picked.token, ownerMayConfirm: person.mayConfirmOwnIdentity())
            _ = await chooseCustomMenus(state: USStates.name(for: person.currentAddress?.state ?? ""))
            _ = await chooseTileButtons()
            await scrollFormIntoView(picked.token)
        }
        return fill.filled
    }

    func advanceToRequestForm(loose: Bool = false) async -> String? {
        var clicked: String?
        for _ in 0..<2 {
            let before = await pageMark()
            guard let t = (await evalLive(PageScript.call("advance-to-request-form", loose))) as? String, !t.isEmpty else { break }
            clicked = t
            await waitForChange(from: before, upTo: 2.5)
            await settlePage(maxWait: 5)
        }
        return clicked
    }

    func pressIntroNext() async -> Bool {
        let before = await pageMark()
        guard (try? await evaluate(PageScript.source("press-intro-next"))) as? Bool == true else { return false }
        await waitForChange(from: before, upTo: 2.5)
        await settlePage(maxWait: 5)
        return true
    }

    func fillLive(_ values: [FieldValue], keepExisting: Bool = false) async -> (filled: Int, unmatchedRequired: [String]) {
        MainThreadWatch.note("filling")
        Self.keepExistingValues = keepExisting
        var result = await fillLiveOnce(values), total = result.filled, pass = 1
        // Country selection may rebuild the State menu asynchronously; run one extra pass if flagged.
        if result.again {
            try? await Task.sleep(nanoseconds: 900_000_000)
            let next = await fillLiveOnce(values); pass += 1; total += next.filled; result = next
        }
        while !result.unmatchedRequired.isEmpty, pass < 25 {
            try? await Task.sleep(nanoseconds: 900_000_000)
            let next = await fillLiveOnce(values)
            pass += 1; total += next.filled
            let progressed = next.unmatchedRequired.count < result.unmatchedRequired.count || next.filled > 0 && next.unmatchedRequired != result.unmatchedRequired
            result = next
            if !progressed { break }
        }
        await tryPhoneFormats()
        await tryDateFormats()
        return (max(total, result.filled), result.unmatchedRequired)
    }

    private static var keepExistingValues = false

    private func fillLiveOnce(_ values: [FieldValue]) async -> (filled: Int, unmatchedRequired: [String], again: Bool) {
        if values.contains(where: { $0.type == FormFiller.confirmIdentityType }) { _ = await tickIdentityBoxes() }
        let payload = values.filter { $0.type != FormFiller.confirmIdentityType }.map { ["name": $0.name, "candidates": $0.candidates, "label": $0.label] as [String: Any] }
        guard let data = try? JSONSerialization.data(withJSONObject: payload), let json = String(data: data, encoding: .utf8),
              let obj = await evalJSONObject(PageScript.call("fill-live", json: [json, Self.keepExistingValues ? "true" : "false"])) else { return (0, [], false) }
        return (obj["filled"] as? Int ?? 0, obj["unmatched"] as? [String] ?? [], obj["again"] as? Bool ?? false)
    }

    func addAnotherBoxes(form token: String, emails: Int, phones: Int) async -> Int {
        let wantE = min(emails, 5), wantP = min(phones, 5)
        guard wantE > 1 || wantP > 1 else { return 0 }
        let js = PageScript.call("add-another-boxes", token, wantE, wantP)
        var presses = 0
        for _ in 0..<8 {
            guard await evalLive(js) as? Bool == true else { break }
            presses += 1
            try? await Task.sleep(for: .milliseconds(600))
        }
        return presses
    }

    private func retryFieldFormats(selector: String, script: String, maxSteps: Int) async {
        guard await evalLive("document.querySelector('\(selector)')!==null") as? Bool == true else { return }
        try? await Task.sleep(for: .milliseconds(250))
        for step in 1...maxSteps {
            guard let obj = await evalJSONObject(PageScript.call(script, step)),
                  (obj["bad"] as? Int ?? 0) > 0, obj["more"] as? Bool == true else { return }
            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    func tryPhoneFormats() async { await retryFieldFormats(selector: "[data-ook-phone]", script: "phone-format-step", maxSteps: 10) }

    func tryDateFormats() async {
        await retryFieldFormats(selector: "[data-ook-dob]", script: "date-format-step", maxSteps: 14)
        _ = await evalLive(PageScript.source("align-date-formats"))
    }

    func scrollFormIntoView(token: String) async { _ = await evalLive(PageScript.call("scroll-form-to-top", token)) }
    func scrollToOptOutControl() async -> Bool { ((try? await evaluate(PageScript.source("scroll-to-opt-out-control"))) as? Bool) ?? false }
    func chooseNameTab() async -> Bool { ((try? await evaluate(PageScript.source("choose-name-tab"))) as? Bool) ?? false }
    func chooseRightsPicker() async -> Bool { ((try? await evaluate(PageScript.source("choose-rights-picker"))) as? Bool) ?? false }

    func pageEmails() async -> [String] {
        guard let json = (await evalLive(PageScript.source("page-emails"))) as? String, let data = json.data(using: .utf8),
              let list = try? JSONSerialization.jsonObject(with: data) as? [String] else { return [] }
        return list
    }

    func chooseTileButtons() async -> Int { (await evalLive(PageScript.source("choose-tile-buttons"))) as? Int ?? 0 }

    func chooseRequestOptions(form token: String, ownerMayConfirm: Bool = false) async -> (chosen: Int, unresolved: [String]) {
        guard let obj = await evalJSONObject(PageScript.call("choose-request-options", token, ownerMayConfirm)) else { return (0, []) }
        return (obj["chosen"] as? Int ?? 0, obj["unresolved"] as? [String] ?? [])
    }

    func emptyRequiredChoice(form token: String) async -> String? { await evalNonEmptyString(PageScript.call("empty-required-choice", token)) }
    func confirmButtonLabel() async -> String? { await evalNonEmptyString(PageScript.source("confirm-button-label")) }

    func chooseAutocomplete(state: String?) async -> Int {
        guard let state, !state.isEmpty else { return 0 }
        let country = await pickFromTypeAhead(kind: "country", name: "United States")
        if country > 0 { try? await Task.sleep(nanoseconds: 600_000_000) }
        return country + (await pickFromTypeAhead(kind: "state", name: state))
    }

    private func pickFromTypeAhead(kind: String, name: String) async -> Int {
        let open = PageScript.call("type-ahead-open", kind, name), pick = PageScript.call("type-ahead-choose", name)
        var chosen = 0
        for _ in 0..<4 {
            guard (await evalLive(open)) as? Bool == true else { break }
            // Poll rapidly: TrustArc dropdowns auto-close within ~500 ms.
            for _ in 0..<33 {
                if (await evalLive(pick)) as? Bool == true { chosen += 1; break }
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
            try? await Task.sleep(nanoseconds: 400_000_000)
        }
        return chosen
    }

    func chooseCustomMenus(state: String? = nil) async -> Int {
        var set = 0
        for _ in 0..<60 {
            guard let label = (await evalLive(PageScript.call("custom-menus-open", state ?? ""))) as? String, !label.isEmpty else { break }
            try? await Task.sleep(nanoseconds: 700_000_000)
            if let t = (await evalLive(PageScript.call("custom-menus-pick", state ?? ""))) as? String, !t.isEmpty {
                if t.hasPrefix("not-offered:") { stateNotOffered = String(t.dropFirst("not-offered:".count)) } else { set += 1 }
            }
            try? await Task.sleep(nanoseconds: 400_000_000)
        }
        return set
    }

    func pressConfirmStep() async -> Bool { await evalLiveBool("press-confirm-step") }

    func pressLiveSubmit(form token: String) async -> Bool {
        let answer = await evalLive(PageScript.call("press-live-submit", token))
        pressHeldForEmptyBox = (answer as? String) == "invalid"
        let pressed = (answer as? Bool) ?? false
        if pressed { SiteRun.markSent?() }
        return pressed
    }

    func pageContext() async -> String {
        ((try? await evaluate("location.pathname + ' ' + document.title + ' ' + (document.body ? document.body.innerText.replace(/\\s+/g,' ').slice(0,300) : '')")) as? String) ?? ""
    }

    func emptyCodeField() async -> Bool { await evalLiveBool("empty-code-field") }
    func codeBoxInUse() async -> Bool { await evalLiveBool("code-box-in-use") }
    func emptyVerificationCodeBox() async -> Bool { await evalLiveBool("empty-verification-code-box") }

    func formState(_ token: String) async -> (visible: Bool, url: String) {
        guard let o = await evalJSONObject(PageScript.call("form-state", token)) else { return (true, "") }
        return (o["v"] as? Bool ?? true, o["u"] as? String ?? "")
    }

    func hideConsentOverlays() async { _ = await evalLive(PageScript.source("hide-consent-overlays")) }
    func scrollFormIntoView(_ token: String) async { _ = await evalLive(PageScript.call("scroll-form-into-view", token)) }
}

extension FormRun {
    @MainActor
    static func runLive(url: URL?, html: String?, person: Person, dryRun: Bool, maxWait: TimeInterval, capture: Bool, advertisingID: String? = nil) async -> SubmitEvidence {
        let session = WebViewSession.make()
        defer { session.close() }
        RunStep.note("loading the page")
        do {
            if let html { try await session.loadHTML(html) }
            else if let url, url.isSecureWebPage { try await session.load(URLRequest(url: url)) }
            else { return SubmitEvidence(outcome: .failed("not a secure page")) }
        } catch { return SubmitEvidence(outcome: .failed("the page would not load")) }
        let said = SaidBox()
        let outcome = await liveSteps(session, page: url ?? URL(string: "https://local.test/")!, person: person, dryRun: dryRun, maxWait: maxWait, advertisingID: advertisingID, said: said)
        #if DEBUG
        if dryRun, capture {
            var snapshot = (html: ((try? await session.evaluate("document.documentElement.outerHTML")) as? String) ?? "", picked: "")
            if let token = session.chosenForm { snapshot.picked = ((try? await session.evaluate(PageScript.call("describe-form", token))) as? String) ?? "" }
            snapshot.picked += "\n" + (url.flatMap { debugForms[$0.absoluteString] } ?? "")
            if let url { debugSnapshots[url.absoluteString] = snapshot }
        }
        #endif
        var pageText: String?
        if !dryRun, let text = said.text { pageText = text.isEmpty ? await session.viewportText() : text }
        RunStep.note("taking the screenshot")
        return SubmitEvidence(outcome: outcome, screenshot: capture ? await session.screenshotJPEG(aroundForm: session.chosenForm) : nil, pageText: pageText)
    }

    static func stateNotOffered(_ state: String) -> String { "the site's form takes requests only from the states it lists, and \(state) is not one of them; email them instead" }
    static let cloudflareCheck = "a Cloudflare check"
    static let moreStepsThanTime = "the form had more steps than the time allowed"
    @MainActor final class SaidBox { var text: String? }

    @MainActor
    private static func liveSteps(_ session: WebViewSession, page: URL, person: Person, dryRun: Bool, maxWait: TimeInterval, advertisingID: String?, said: SaidBox) async -> SubmitOutcome {
        RunStep.note("waiting for the page to settle")
        await session.settlePage(maxWait: 10)
        RunStep.note("answering the cookie prompt")
        if await session.denyCookies() != nil { await session.settlePage(maxWait: 4) }
        if await session.denyCookies() != nil { await session.settlePage(maxWait: 4) }
        await session.hideConsentOverlays()
        if let refused = await session.accessRefused() { return refused }
        if await session.pageLooksMissing() { return .failed(FormRun.pageGone) }
        if await session.hasTermsPrompt() { return .challenged("a terms prompt that you need to accept yourself") }
        let driver = WebAssistedDriver(person: person, advertisingID: advertisingID, termsPolicy: nil)
        let stand = OptOutForm(page: page, method: "post", action: nil, fields: [], hops: 1)
        #if DEBUG
        let found = await session.discoverFormsDeep(), context = await session.pageContext()
        debugForms[page.absoluteString] = found.map { "\($0.token) score=\(LiveFormPicker.score($0, pageContext: context)) text=\($0.text) | buttons=\($0.buttons) fields=\($0.fields.map { "\($0.type):\($0.name):\($0.label):v=\($0.visible)" })" }.joined(separator: "\n")
        #endif
        RunStep.note("finding and filling the form")
        guard let prepared = await driver.prepareLoaded(session: session, form: stand, plan: FillPlan(values: [], verdict: .ready), keepOpenWithoutForm: true) as? WebAssistedPage else {
            if let state = session.stateNotOffered { return .failed(Self.stateNotOffered(state)) }
            if let why = await session.visibleChallenge() { return .challenged(why) }
            return .failed("no opt-out form was found on the page")
        }
        prepared.maxWait = maxWait
        if prepared.problem != nil { await prepared.refill() }
        if let problem = prepared.problem {
            if let why = await session.visibleChallenge(), why != Self.cloudflareCheck { return .challenged(why) }
            return .failed(problem)
        }
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        if !dryRun, let early = await prepared.earlyConfirmation() { return early }
        if dryRun {
            if let token = prepared.currentFormToken { await session.scrollFormIntoView(token: token) }
            #if DEBUG
            var blocked: [String] = []
            if await session.hasTermsPrompt() { blocked.append("terms") }
            if let c = await session.pendingCertification() { blocked.append("certify:" + c.prefix(40)) }
            if let c = await session.visibleChallenge() { blocked.append("check:" + c) }
            debugLastBlockers = blocked; debugLastFormPage = page.absoluteString
            #endif
            return .filledNotSubmitted
        }
        RunStep.note("checking for a human check")
        let checkLimit = SiteRun.wait(upTo: 12)
        var checkWaited: TimeInterval = 0
        while checkWaited < checkLimit, await session.visibleChallenge() == Self.cloudflareCheck {
            try? await Task.sleep(nanoseconds: 1_000_000_000); checkWaited += 1
        }
        for blocker in await prepared.blockers() {
            switch blocker {
            case .terms: return .challenged("a terms prompt that you need to accept yourself")
            case .certify: return .challenged("a certification box that you must tick yourself")
            case .check(let why): return .challenged(why)
            case .choose(let what): return .failed("the form needs a choice we cannot make for you (\(what))")
            }
        }
        var result: SubmitOutcome = .failed("no submit button found")
        var sentAny = false, sentEmail = false, rounds = 0
        while rounds < 6 {
            if rounds > 0, SiteRun.wait(upTo: 10) < 3 {
                result = sentAny ? .submitted(awaitingEmail: sentEmail) : .failed(FormRun.moreStepsThanTime)
                break
            }
            rounds += 1
            await prepared.refill()
            let step = await PageFlow.sendOnce(prepared)
            if let text = prepared.lastSaid, !text.isEmpty || said.text == nil { said.text = text }
            #if DEBUG
            debugLastPageText = await session.visibleText()
            #endif
            switch step {
            case .sent(let email, let more):
                sentAny = true; sentEmail = sentEmail || email
                if more { continue }
                return .submitted(awaitingEmail: sentEmail)
            case .nextStep: continue
            case .handToPerson: return sentAny ? .submitted(awaitingEmail: sentEmail) : .challenged("a reCAPTCHA that rejected the automatic send")
            case .checkAppeared(let why): return sentAny ? .submitted(awaitingEmail: sentEmail) : .challenged(why)
            case .dryRun: return .filledNotSubmitted
            case .notConfirmed(let answer):
                if sentAny { return .submitted(awaitingEmail: sentEmail) }
                result = answer
            }
            break
        }
        await session.scrollFormIntoView(session.chosenForm ?? "")
        return result
    }

    #if DEBUG
    nonisolated(unsafe) static var debugLastPageText = ""
    nonisolated(unsafe) static var debugLastBlockers: [String] = []
    nonisolated(unsafe) static var debugForms: [String: String] = [:]
    nonisolated(unsafe) static var debugSnapshots: [String: (html: String, picked: String)] = [:]
    nonisolated(unsafe) static var debugLastFormPage = ""
    #endif
}
