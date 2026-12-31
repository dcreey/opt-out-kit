import Foundation

public enum RunKind: String, Codable, Sendable { case full, repeatSent }

public enum SubmitOutcome: Equatable, Sendable {
    case submitted(awaitingEmail: Bool)
    case filledNotSubmitted
    case challenged(String)
    case rejected(String)
    case failed(String)
    case notListed
}

public protocol FormSubmitter: Sendable {
    func submit(_ form: OptOutForm, plan: FillPlan, dryRun: Bool) async -> SubmitOutcome
    func submitCapturing(_ form: OptOutForm, plan: FillPlan, dryRun: Bool) async -> SubmitEvidence
    func submitCapturing(_ form: OptOutForm, plan: FillPlan, dryRun: Bool, activity: @escaping @Sendable () -> Void) async -> SubmitEvidence
    func submitCapturing(_ form: OptOutForm, plan: FillPlan, dryRun: Bool, activity: @escaping @Sendable () -> Void, giveUp: GiveUpCapture) async -> SubmitEvidence
    var reportsActivity: Bool { get }
}

public final class GiveUpCapture: @unchecked Sendable {
    private let lock = NSLock(); private var evidence: SubmitEvidence?, taker: (@Sendable () async -> SubmitEvidence?)?
    public init() {}
    public func set(_ e: SubmitEvidence) { lock.withLock { if evidence == nil { evidence = e } } }
    public func whenGivingUp(_ take: @escaping @Sendable () async -> SubmitEvidence?) { lock.withLock { taker = take } }
    func takeNow(within seconds: TimeInterval) async {
        guard let take = lock.withLock({ taker }) else { return }
        // Don't use a task group: a stalled page read would block waiting for the loser.
        let once = FirstOnce()
        let got: SubmitEvidence? = await withCheckedContinuation { (c: CheckedContinuation<SubmitEvidence?, Never>) in
            let timer = Task { try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000)); if once.claim() { c.resume(returning: nil) } }
            Task { let e = await take(); if once.claim() { timer.cancel(); c.resume(returning: e) } }
        }
        if let got { set(got) }
    }
    public func wait(upTo seconds: TimeInterval) async -> SubmitEvidence? {
        let start = Date()
        while Date().timeIntervalSince(start) < seconds {
            if let e = current { return e }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return current
    }
    private var current: SubmitEvidence? { lock.withLock { evidence } }
}

public final class FillPlans: @unchecked Sendable {
    public let person: Person
    private let lock = NSLock(); private var plans: [String: FillPlan] = [:]
    public init(person: Person) { self.person = person }
    public func plan(_ entry: DirectoryEntry, _ form: OptOutForm) -> FillPlan {
        let key = entry.id + "|" + form.page.absoluteString + "|" + (form.action?.absoluteString ?? "") + "|\(form.fields.count)"
        if let p = lock.withLock({ plans[key] }) { return p }
        let p = FormFiller.plan(for: form, signals: entry.signals, person: person)
        lock.withLock { plans[key] = p }
        return p
    }
}

final class FirstOnce: @unchecked Sendable {
    private let lock = NSLock(); private var done = false
    var isDone: Bool { lock.withLock { done } }
    func claim() -> Bool { lock.withLock { if done { return false }; done = true; return true } }
}

public struct SubmitEvidence: Sendable {
    public var outcome: SubmitOutcome
    public var screenshot: Data?
    public var pageText: String?
    public init(outcome: SubmitOutcome, screenshot: Data? = nil, pageText: String? = nil) { self.outcome = outcome; self.screenshot = screenshot; self.pageText = pageText }
}

public extension FormSubmitter {
    func submitCapturing(_ form: OptOutForm, plan: FillPlan, dryRun: Bool) async -> SubmitEvidence {
        SubmitEvidence(outcome: await submit(form, plan: plan, dryRun: dryRun))
    }
    func submitCapturing(_ form: OptOutForm, plan: FillPlan, dryRun: Bool, activity: @escaping @Sendable () -> Void) async -> SubmitEvidence {
        await submitCapturing(form, plan: plan, dryRun: dryRun)
    }
    func submitCapturing(_ form: OptOutForm, plan: FillPlan, dryRun: Bool, activity: @escaping @Sendable () -> Void, giveUp: GiveUpCapture) async -> SubmitEvidence {
        await submitCapturing(form, plan: plan, dryRun: dryRun, activity: activity)
    }
    var reportsActivity: Bool { false }
}

final class ActivityClock: @unchecked Sendable {
    private let lock = NSLock(); private var last = Date(); private var sentAt: Date?
    func touch() { lock.withLock { last = Date() } }
    func markSent() { lock.withLock { if sentAt == nil { sentAt = Date() }; last = Date() } }
    var quietFor: TimeInterval { lock.withLock { Date().timeIntervalSince(last) } }
    var sent: Bool { lock.withLock { sentAt != nil } }
}

public enum SiteRun {
    @TaskLocal public static var markSent: (@Sendable () -> Void)?
    @TaskLocal public static var deadline: Date?
    public static let readReserve: TimeInterval = 5
    public static func wait(upTo: TimeInterval, now: Date = Date()) -> TimeInterval {
        guard let deadline else { return upTo }
        return max(0, min(upTo, deadline.timeIntervalSince(now) - readReserve))
    }
}

public struct PlatformHold: Equatable, Sendable {
    public var name: String
    public var until: Date
    public init(name: String, until: Date) { self.name = name; self.until = until }
}

public enum AutoOptOutResult: Equatable, Sendable {
    case submitted(awaitingEmail: Bool)
    case dryRunReady
    case skippedNotListed
    case coveredByPlatform(name: String, until: Date)
    case tooSoon(until: Date)
    case needsData([String])
    case needsYou(String)
    case challenged(String)
    case rejected(String)
    case failed(String)
    case emailed
    case notListed

    public var label: String {
        switch self {
        case .submitted(let email): return email ? L10n.t("Sent; confirm the email they sent you") : L10n.t("Sent")
        case .dryRunReady: return L10n.t("Ready (dry run, nothing sent)")
        case .skippedNotListed: return L10n.t("Skipped: not listed there")
        case .coveredByPlatform(let name, let until):
            if until == .distantFuture { return L10n.f("Covered by %@: its one request handles this site", name) }
            return L10n.f("Covered by %@ until %@", name, L10n.date(until))
        case .tooSoon: return L10n.t("Sent recently")
        case .needsData(let what): return L10n.f("Add your %@ to your profile", what.joined(separator: ", "))
        case .needsYou(let why): return L10n.f("Needs you: %@", why)
        case .challenged(let why): return L10n.f("Stopped: %@", why)
        case .rejected(let why): return L10n.f("The site refused: %@", why)
        case .failed(let why): return why == AutoOptOut.sentUnconfirmed ? L10n.t("Sent; the site did not show a confirmation") : L10n.f("No confirmation: %@", why)
        case .emailed: return L10n.t("Asked by email instead")
        case .notListed: return L10n.t("Not listed: the site found no record of you")
        }
    }

    public var wentOut: Bool {
        if case .submitted = self { return true }
        return self == .failed(AutoOptOut.sentUnconfirmed)
    }
}

public struct OptOutAttempt: Codable, Equatable, Sendable {
    public var date: Date
    public var outcome: String
    public var detail: String?
    public var pageSaid: String?
    public var source: String?
    public static let automatic = "auto", byPerson = "person", followUp = "follow-up"
    public init(date: Date, outcome: String, detail: String? = nil, pageSaid: String? = nil, source: String? = nil) {
        self.date = date; self.outcome = outcome; self.detail = detail; self.pageSaid = pageSaid; self.source = source
    }
    public var wasSentByRun: Bool {
        guard wasSubmitted else { return false }
        if let source { return source == Self.automatic }
        return pageSaid != nil
    }
    public var wasSubmitted: Bool { outcome == "submitted" || outcome == "submitted_email" || wasUnconfirmed }
    public var wasUnconfirmed: Bool { outcome == "failed" && detail == AutoOptOut.sentUnconfirmed }
    public var wasEmailed: Bool { outcome == "emailed" }
    public static let notListedOutcome = "not_listed"
    public var wasNotListed: Bool { outcome == Self.notListedOutcome }
}

public struct AutoOptOut: Sendable {
    public static let defaultMinInterval: TimeInterval = 30 * 86_400
    private let submitter: FormSubmitter
    private let minInterval: TimeInterval
    private let spacing: TimeInterval
    private let siteLimit: TimeInterval
    private let idleLimit: TimeInterval
    private let parallel: Int

    public init(submitter: FormSubmitter, minInterval: TimeInterval = AutoOptOut.defaultMinInterval, spacing: TimeInterval = 2, siteLimit: TimeInterval = AutoOptOut.siteLimit,
                idleLimit: TimeInterval = AutoOptOut.idleLimit, parallel: Int = 1) {
        self.submitter = submitter; self.minInterval = minInterval; self.spacing = spacing; self.siteLimit = siteLimit; self.idleLimit = idleLimit
        self.parallel = max(1, parallel)
    }

    public static let appParallel = 1
    public static let idleLimit: TimeInterval = 15
    public static let wentQuiet = "the site stopped answering, so it moved to semi-automatic"

    public static func watched<T: Sendable>(idle: TimeInterval?, cap: TimeInterval,
                                            capture: GiveUpCapture? = nil,
                                            _ work: @escaping @Sendable (_ touch: @escaping @Sendable () -> Void) async -> T) async -> (value: T?, quiet: Bool, sent: Bool) {
        let once = FirstOnce(), clock = ActivityClock(), start = Date()
        RunStep.begin()
        return await withCheckedContinuation { (c: CheckedContinuation<(value: T?, quiet: Bool, sent: Bool), Never>) in
            let worker = Task {
                let value = await SiteRun.$deadline.withValue(start.addingTimeInterval(cap)) {
                    await SiteRun.$markSent.withValue({ clock.markSent() }) { await work({ clock.touch() }) }
                }
                if once.claim() { c.resume(returning: (value, false, clock.sent)) }
            }
            Task {
                while !once.isDone {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    if once.isDone { return }
                    let quiet = idle.map { clock.quietFor >= $0 } ?? false
                    guard quiet || Date().timeIntervalSince(start) >= cap else { continue }
                    if once.claim() {
                        RunStep.freeze()
                        if clock.sent { await capture?.takeNow(within: 6) }
                        worker.cancel()
                        c.resume(returning: (nil, quiet, clock.sent))
                    }
                    return
                }
            }
        }
    }

    static func givenUp(quiet: Bool, sent: Bool) -> SubmitOutcome {
        sent ? .failed(sentUnconfirmed) : .failed(quiet ? wentQuiet : tooSlow)
    }

    public static let sentUnconfirmed = "the form was sent, but the site did not confirm it in time; check it before sending again"
    static func gaveUpBeforeSending(_ result: AutoOptOutResult) -> Bool { result == .failed(wentQuiet) || result == .failed(tooSlow) }

    public static func standIn(_ e: DirectoryEntry) -> DirectoryEntry {
        guard e.optOutForm == nil, let page = e.liveForm?.page.flatMap(URL.init(string:)), e.liveForm?.found == true else { return e }
        var copy = e; copy.optOutForm = OptOutForm(page: page, method: "post", action: nil, fields: [], hops: 1); return copy
    }

    public static let retestMinInterval: TimeInterval = 0
    public static let siteLimit: TimeInterval = 60
    public static let progressEvery: TimeInterval = 62
    public static let tooSlow = "the site took too long to answer, so the run moved on"

    public static func within<T: Sendable>(_ seconds: TimeInterval, _ work: @escaping @Sendable () async -> T) async -> T? {
        let once = FirstOnce()
        return await withCheckedContinuation { (c: CheckedContinuation<T?, Never>) in
            let worker = Task { await work() }
            let timer = Task { try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000)); if once.claim() { worker.cancel(); c.resume(returning: nil) } }
            Task { let value = await worker.value; if once.claim() { timer.cancel(); c.resume(returning: value) } }
        }
    }

    public static func precheck(entry: DirectoryEntry, person: Person, progress: Progress, now: Date,
                                minInterval: TimeInterval = defaultMinInterval, hold: PlatformHold? = nil,
                                period: RunPeriod? = nil, plans: FillPlans? = nil) -> (result: AutoOptOutResult?, plan: FillPlan?) {
        guard let form = entry.optOutForm else { return (.needsYou(L10n.t("No opt-out form found for this site yet.")), nil) }
        if let hold, now < hold.until { return (.coveredByPlatform(name: hold.name, until: hold.until), nil) }
        if let issue = progress.activeIssue(for: entry.id, now: now) {
            return (.needsYou(L10n.f("You marked this site as not working (%@).", issue.kind.label.lowercased())), nil)
        }
        if let last = progress.optOutAttempts[entry.id]?.filter(\.wasSubmitted).map(\.date).max() {
            if let period { if period.contains(last) { return (.tooSoon(until: period.end), nil) } }
            else if now.timeIntervalSince(last) < minInterval { return (.tooSoon(until: last.addingTimeInterval(minInterval)), nil) }
        }
        if progress.notListedRecently(entry.id, now: now) { return (.skippedNotListed, nil) }
        if form.fields.isEmpty, entry.liveForm?.found == true { return (nil, FillPlan(values: [], verdict: .ready)) }
        let plan = plans?.plan(entry, form) ?? FormFiller.plan(for: form, signals: entry.signals, person: person)
        switch plan.verdict {
        case .ready: return (nil, plan)
        case .needsData(let what): return (.needsData(what), plan)
        case .needsYou(let why): return (.needsYou(why), plan)
        }
    }

    public static func backgroundAttemptable(_ entry: DirectoryEntry, person: Person, progress: Progress, now: Date = Date(), plans: FillPlans? = nil) -> Bool {
        guard entry.pageMode == .form, entry.onlyFor == nil, !progress.isParked(entry.id, now: now) else { return false }
        if let form = entry.optOutForm {
            if FormFiller.hasTypedCode(form) || FormFiller.needsListing(form) { return false }
            if !form.fields.isEmpty, (plans?.plan(entry, form) ?? FormFiller.plan(for: form, signals: entry.signals, person: person)).verdict != .ready { return false }
        } else if entry.liveForm?.found != true { return false }
        return true
    }

    public static func inRepeatPass(_ entry: DirectoryEntry, progress: Progress) -> Bool {
        guard let last = progress.optOutAttempts[entry.id]?.last else { return false }
        return !last.wasEmailed && !lastAttemptNeedsPerson(last)
    }

    public static func lastAttemptNeedsPerson(_ a: OptOutAttempt) -> Bool {
        let d = (a.detail ?? "").lowercased()
        if isHumanCheck(outcome: a.outcome, detail: a.detail) { return true }
        if ["waiting for a code", "did not accept the code", "a code you are typing"].contains(where: { d.contains($0) }) { return true }
        return personReasons.contains { key in
            [key, L10n.t(key)].contains { t in
                let opening = t.prefix { $0 != "(" && $0 != "%" && $0 != "\"" && $0 != "\u{201C}" && $0 != "\u{00AB}" }.trimmingCharacters(in: .whitespaces).lowercased()
                return opening.count >= 12 && d.hasPrefix(opening)
            }
        }
    }

    public static func isHumanCheck(outcome: String, detail: String?) -> Bool {
        guard outcome == "challenged" else { return false }
        let d = (detail ?? "").lowercased()
        return ["captcha", "cloudflare", "human check", "bot check", "robot", "rejected the automatic send", "a code to type"].contains { d.contains($0) }
    }

    static let personReasons = ["This form asks for something only you can supply (\"%@\").", "This form asks for something we do not have (\"%@\")."]

    public static func backgroundSites(_ kind: RunKind, entries: [DirectoryEntry], person: Person, progress: Progress, now: Date = Date(), plans: FillPlans? = nil) -> [DirectoryEntry] {
        entries.filter { e in
            backgroundAttemptable(e, person: person, progress: progress, now: now, plans: plans) && (kind == .full || inRepeatPass(e, progress: progress))
        }
    }

    public static func notSent(in period: RunPeriod?, _ entries: [DirectoryEntry], progress: Progress) -> [DirectoryEntry] {
        guard let period else { return entries }
        return entries.filter { e in !(progress.optOutAttempts[e.id]?.contains { $0.wasSubmitted && period.contains($0.date) } ?? false) }
    }

    public func run(entries: [DirectoryEntry], person: Person, progress: Progress, now: Date = Date(), dryRun: Bool = false,
                    holds: [String: PlatformHold] = [:], progressCallback: (@Sendable (Int, Int) -> Void)? = nil,
                    evidence: (@Sendable (DirectoryEntry, Data) -> Void)? = nil,
                    period: RunPeriod? = nil,
                    onResult: (@Sendable (DirectoryEntry, AutoOptOutResult, String?) async -> Void)? = nil,
                    shouldStop: (@Sendable () async -> Bool)? = nil) async -> [(DirectoryEntry, AutoOptOutResult)] {
        let targets = entries.map(Self.standIn).filter { $0.optOutForm != nil }
        var out: [(index: Int, entry: DirectoryEntry, result: AutoOptOutResult)] = []
        var sent: [String: (AutoOptOutResult, Data?, String?)] = [:]
        var waiting: [String: [Int]] = [:]
        var retry: [(key: String, indices: [Int], form: OptOutForm, plan: FillPlan)] = []
        var done = 0, total = targets.count
        let submitter = self.submitter, idle = submitter.reportsActivity ? idleLimit : nil, cap = siteLimit, spacing = self.spacing
        func record(_ i: Int, _ result: AutoOptOutResult, shot: Data?, said: String? = nil) async {
            let entry = targets[i]
            out.removeAll { $0.index == i }
            out.append((i, entry, result))
            if let shot, !dryRun { evidence?(entry, shot) }
            await onResult?(entry, result, said)
        }
        func advance() { done += 1; progressCallback?(done, total) }
        let attempt: @Sendable (OptOutForm, FillPlan) async -> SubmitEvidence = { form, plan in
            let capture = GiveUpCapture()
            let watched = await Self.watched(idle: idle, cap: cap, capture: capture) { touch in
                await submitter.submitCapturing(form, plan: plan, dryRun: dryRun, activity: touch, giveUp: capture)
            }
            if let value = watched.value { return value }
            var given = SubmitEvidence(outcome: Self.givenUp(quiet: watched.quiet, sent: watched.sent))
            if watched.sent, !dryRun, let seen = await capture.wait(upTo: 5) { given.screenshot = seen.screenshot; given.pageText = seen.pageText }
            return given
        }
        var plans: [String: (OptOutForm, FillPlan)] = [:]
        await withTaskGroup(of: (Int, String, SubmitEvidence).self) { group in
            var inFlight = 0, launched = 0
            func collect() async {
                guard let (i, key, report) = await group.next() else { return }
                inFlight -= 1
                let result = Self.result(for: report.outcome)
                sent[key] = (result, report.screenshot, report.pageText)
                let sharers = [i] + (waiting.removeValue(forKey: key) ?? [])
                if Self.gaveUpBeforeSending(result), let (form, plan) = plans[key] { retry.append((key, sharers, form, plan)); total += 1 }
                for j in sharers { await record(j, result, shot: report.screenshot, said: report.pageText); advance() }
            }
            for (i, entry) in targets.enumerated() {
                if await shouldStop?() == true { break }
                let pre = Self.precheck(entry: entry, person: person, progress: progress, now: now, minInterval: minInterval, hold: holds[entry.id], period: period)
                if let result = pre.result { await record(i, result, shot: nil); advance(); continue }
                guard let plan = pre.plan, let form = entry.optOutForm else { advance(); continue }
                let key = form.page.absoluteString + "|" + (form.action?.absoluteString ?? "")
                if let again = sent[key] {
                    await record(i, again.0, shot: again.1, said: again.2); advance()
                    if Self.gaveUpBeforeSending(again.0), let r = retry.firstIndex(where: { $0.key == key }) { retry[r].indices.append(i) }
                    continue
                }
                if waiting[key] != nil { waiting[key]!.append(i); continue }
                while inFlight >= parallel { await collect() }
                if await shouldStop?() == true { break }
                let wait = launched >= parallel ? spacing : 0
                waiting[key] = []; plans[key] = (form, plan); inFlight += 1; launched += 1
                group.addTask {
                    if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
                    return (i, key, await attempt(form, plan))
                }
            }
            while inFlight > 0 { await collect() }
        }
        if !retry.isEmpty, await shouldStop?() != true {
            for item in retry {
                if await shouldStop?() == true { break }
                if spacing > 0 { try? await Task.sleep(nanoseconds: UInt64(spacing * 1_000_000_000)) }
                let report = await attempt(item.form, item.plan)
                let result = Self.result(for: report.outcome)
                for j in item.indices { await record(j, result, shot: report.screenshot, said: report.pageText) }
                advance()
            }
        }
        return out.sorted { $0.index < $1.index }.map { ($0.entry, $0.result) }
    }

    public static let noRecordFound = "the site found no record of you"
    public static let firewallCheck = "a Cloudflare check in front of the site"
    public static let rateLimited = "the site said too many requests; wait a few minutes and try it again"

    public static func result(for outcome: SubmitOutcome) -> AutoOptOutResult {
        switch outcome {
        case .submitted(let email): return .submitted(awaitingEmail: email)
        case .filledNotSubmitted: return .dryRunReady
        case .challenged(let why): return .challenged(why)
        case .rejected(let why): return .rejected(why)
        case .failed(let why): return why == rateLimited ? .needsYou(why) : .failed(why)
        case .notListed: return .notListed
        }
    }

    public static func attempt(for result: AutoOptOutResult, now: Date, pageSaid: String? = nil) -> OptOutAttempt? {
        let said = Self.pageSaid(pageSaid)
        switch result {
        case .submitted(let email): return OptOutAttempt(date: now, outcome: email ? "submitted_email" : "submitted", pageSaid: said)
        case .emailed: return OptOutAttempt(date: now, outcome: "submitted", detail: "sent by email instead")
        case .challenged(let why): return OptOutAttempt(date: now, outcome: "challenged", detail: why, pageSaid: said)
        case .rejected(let why): return OptOutAttempt(date: now, outcome: "rejected", detail: why, pageSaid: said)
        case .failed(let why): return OptOutAttempt(date: now, outcome: "failed", detail: why, pageSaid: said)
        case .notListed: return OptOutAttempt(date: now, outcome: OptOutAttempt.notListedOutcome, pageSaid: said)
        default: return nil
        }
    }

    public static let pageSaidLimit = 400

    public static func pageSaid(_ text: String?) -> String? {
        guard let text else { return nil }
        let joined = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: "\n")
        guard !joined.isEmpty else { return nil }
        if joined.count <= pageSaidLimit { return joined }
        var cut = String(joined.prefix(pageSaidLimit))
        if let space = cut.lastIndex(where: { $0 == " " || $0 == "\n" }), cut.distance(from: cut.startIndex, to: space) > pageSaidLimit / 2 { cut = String(cut[..<space]) }
        return cut + "…"
    }
}

public extension Progress {
    mutating func recordOptOutAttempt(_ attempt: OptOutAttempt, site: String) {
        optOutAttempts[site, default: []].append(attempt)
        if attempt.wasNotListed { recordSiteCheck(.removed, site: site, source: .automatic, on: attempt.date) }
    }
}

public struct AutoSettings: Codable, Equatable, Sendable {
    public var decidedAt: Date?
    public var scanEnabled = false, optOutEnabled = false
    public var lastScan: Date?, lastOptOut: Date?
    public var lastAttempted: Int?, lastSent: Int?, lastNeedYou: Int?
    public var optOutResumePending: Bool?
    public var pausedAt: Date?, pauseReason: String?
    public var stoppedByPerson: Bool?
    public var periodAnchor: Date?
    public var periodTargets: [String: [String]]?
    public var lastFullRun: Date?
    public var passStarted: Date?, passKind: RunKind?, passEverySite: Bool?
    public var runStarted: Date?, thisRunStarted: Date?

    public static let scanEvery: TimeInterval = 86_400
    public static let optOutEvery: TimeInterval = 91 * 86_400
    public static let fullEvery: TimeInterval = 2 * optOutEvery

    public init() {}

    public func scanDue(now: Date) -> Bool { scanEnabled && (lastScan.map { now.timeIntervalSince($0) >= Self.scanEvery } ?? true) }

    public func startsByItself(now: Date) -> Bool {
        optOutEnabled && stoppedByPerson != true && optOutResumePending != true && optOutDue(now: now)
    }

    public var resumable: Bool { stoppedByPerson != true && optOutResumePending == true }

    public func optOutDue(now: Date) -> Bool {
        guard optOutEnabled else { return false }
        guard let last = lastOptOut else { return true }
        if let periodAnchor { return last < RunPeriod.containing(now, anchor: periodAnchor).start }
        return now.timeIntervalSince(last) >= Self.optOutEvery
    }
    public mutating func addPeriodTargets(_ ids: [String], person: String) {
        var all = periodTargets?[person] ?? []
        for id in ids where !all.contains(id) { all.append(id) }
        var map = periodTargets ?? [:]; map[person] = all; periodTargets = map
    }
    public func periodTargetIDs(person: String) -> [String] { periodTargets?[person] ?? [] }
    public func nextOptOutDate(now: Date = Date()) -> Date? {
        guard let periodAnchor else { return lastOptOut?.addingTimeInterval(Self.optOutEvery) }
        return RunPeriod.containing(now, anchor: periodAnchor).end
    }
    public func nextRunKind(now: Date = Date()) -> RunKind {
        if let passKind, passStarted != nil { return passKind }
        guard let lastFullRun else { return .full }
        return now >= lastFullRun.addingTimeInterval(Self.fullEvery - 3 * 86_400) ? .full : .repeatSent
    }
    public var firstPassPending: Bool { optOutEnabled && lastOptOut == nil }

    public mutating func startFullRetest(now: Date = Date()) {
        if passStarted != nil, passKind == .full { passEverySite = true; return }
        passStarted = now; passKind = .full; optOutResumePending = true; passEverySite = true; runStarted = now; thisRunStarted = now
    }
    public var hasDecided: Bool { decidedAt != nil }

    public mutating func turnOnBoth(now: Date = Date()) { decidedAt = now; scanEnabled = false; optOutEnabled = true }
    public mutating func declineForNow(now: Date = Date()) { decidedAt = now; scanEnabled = false; optOutEnabled = false }
}
