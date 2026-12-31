import Foundation
import SwiftUI
import OptOutKitCore

enum Features { static let otherProfiles = false }

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var brokers: [Broker] = [] { didSet { planCache = nil } }
    @Published private(set) var directory: [DirectoryEntry] = [] { didSet { planCache = nil; sites = SiteIndex(directory) } }
    private(set) var sites = SiteIndex([])
    private let catalogURL: URL?
    private var lastSearch: (text: String, ids: [String])?

    func siteSearch(_ text: String) -> [String] {
        if let last = lastSearch, last.text == text { return last.ids }
        let ids = catalogURL.flatMap { try? Catalog.search(text, in: $0) } ?? []
        lastSearch = (text, ids)
        return ids
    }
    @Published private(set) var platforms: [Platform] = [] { didSet { planCache = nil } }
    @Published private(set) var jurisdictions: [Jurisdiction] = []
    @Published private(set) var registrySummary: RegistrySummary?
    @Published private(set) var termsLibrary: TermsLibrary?
    @Published private(set) var household = Household() {
        // Defer plan rebuilds until an opt-out run ends; email/settings changes never affect the plan.
        didSet {
            if oldValue.people != household.people { planCache = nil }
            else if oldValue.progress != household.progress, autoBusy != "optout" { planCache = nil }
        }
    }
    @Published private(set) var selectedID: UUID { didSet { planCache = nil } }
    @Published private var regionTick = 0 { didSet { planCache = nil } }
    @Published var loadError: String?
    @Published private(set) var storageProblem: String?
    @Published private(set) var storageCanErase = false
    private var loadWaitsForUnlock = false
    private var saveWaitsForUnlock = false
    private var unlockObserver: NSObjectProtocol?

    @Published private(set) var pending: Pending = .nothing
    @Published private(set) var isChecking = false
    @Published private(set) var optOutRun: [UUID: [AutoOptOutRow]] = [:]
    @Published private(set) var autoBusy: String? {
        didSet { platform.setKeepScreenAwake(autoBusy != nil) }
    }
    private(set) var autoStopRequested = false
    private(set) var personStopRequested = false
    private var runCutOff = false
    var shouldStopRun: Bool { autoStopRequested || personStopRequested }
    private var backgroundTask = 0
    private var continuedRun: ContinuedRunning?
    private var continuedGranted: Bool { continuedRun?.isGranted ?? false }
    @Published private(set) var autoProgress: (done: Int, total: Int)?
    @Published private(set) var autoCarriedOn = false
    @Published var runReport: RunReport?
    @Published var askToResume = false
    @Published var vpnWarning = false
    static let vpnWarningOffKey = "vpn.warning.off"
    private var openedBefore = false
    private(set) var runLog = RunLog()
    private var leftScreenAt: Date?
    @Published private(set) var exposure: [UUID: [ScanResult]] = [:]
    @Published private(set) var scanProgress: (done: Int, total: Int)?

    private let store: HouseholdStore
    let platform: AppPlatform
    let evidence: EvidenceStore
    private let defaults: Preferences
    private let catalog: [Announcement]
    private static let seenKey = "announcement.lastSeen", languageKey = "appLanguage"
    static let languages: [(code: String, name: String)] = [("en", "English"), ("fr", "Français"), ("es", "Español"), ("de", "Deutsch")]
    @Published private(set) var language = "en"
    var locale: Locale { Locale(identifier: language) }

    func setLanguage(_ code: String) {
        guard Self.languages.contains(where: { $0.code == code }) else { return }
        language = code
        L10n.language = code; Loc.language = code
        planCache = nil
        defaults.set(code, forKey: Self.languageKey)
    }

    private static func initialLanguage(_ defaults: Preferences) -> String {
        if let saved = defaults.string(forKey: languageKey), languages.contains(where: { $0.code == saved }) { return saved }
        for preferred in Locale.preferredLanguages {
            let base = String(preferred.split(separator: "-").first ?? "")
            if languages.contains(where: { $0.code == base }) { return base }
        }
        return "en"
    }

    var progress: OptOutKitCore.Progress { household.progress(for: selectedID) }
    var people: [Person] { household.people }
    var selectedPerson: Person? { household.people.first { $0.id == selectedID } }

    nonisolated static func defaultStore() -> HouseholdStore {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return HouseholdStore(url: dir.appendingPathComponent("exnay.sqlite"), keys: AppPlatformHolder.current.defaultKeys(),
                              legacy: UserDatabase.LegacyFiles(household: dir.appendingPathComponent("household.sealed"), evidence: dir.appendingPathComponent("household.evidence"),
                                                               draft: dir.appendingPathComponent("profile-draft.sealed")))
    }

    init(store: HouseholdStore = AppModel.defaultStore(),
         catalogURL: URL? = AppCatalog.url,
         contents: Catalog.Contents? = nil,
         defaults: Preferences? = nil,
         catalog: [Announcement] = AnnouncementCatalog.all,
         platform: AppPlatform = AppPlatformHolder.current) {
        self.platform = platform
        self.store = store
        self.catalogURL = catalogURL
        let defaults: Preferences = defaults ?? {
            let stored = StoredPreferences(database: store.database)
            stored.importLegacy(from: .standard, domain: Bundle.main.bundleIdentifier)
            return stored
        }()
        AppPreferences.current = defaults
        self.evidence = EvidenceStore(database: store.database, keys: store.keyProvider)
        self.defaults = defaults
        self.catalog = catalog
        let args = ProcessInfo.processInfo.arguments
        if args.contains("-uitest-reset") {
            defaults.removeObject(forKey: Self.languageKey)
            for id in CoachGuide.allIDs { defaults.set(!args.contains("-uitest-coach"), forKey: "coach.\(id)") }
            for k in ["emaillinks.explained", "followup.explained"] { defaults.set(!args.contains("-uitest-explainers"), forKey: k) }
            if args.contains("-uitest-auto-send-off") { defaults.set(false, forKey: Self.autoSubmitKey) } else { defaults.removeObject(forKey: Self.autoSubmitKey) }
        }
        let initial = Self.initialLanguage(defaults)
        language = initial; L10n.language = initial; Loc.language = initial
        if args.contains("-uitest-reset") {
            try? store.erase()
            evidence.removeEverything()
            RunLogStore(database: store.database, keys: store.keyProvider).clear()
            if args.contains("-uitest-onboarding") { defaults.removeObject(forKey: Self.seenKey) }
            else { defaults.set(Announcements.newestID(catalog), forKey: Self.seenKey) }
        }
        pending = Announcements.pending(lastSeen: defaults.object(forKey: Self.seenKey) as? Int, catalog: catalog)
        var loaded = Household()
        var problem: String?
        do {
            if let saved = try store.load() { loaded = saved }
        } catch where StorageError.isLocked(error) {
            problem = Loc.t("Unlock your phone to open your saved profiles.")
            loadWaitsForUnlock = true
        } catch {
            problem = Loc.f("Your saved profiles could not be opened on this device (%@). They are untouched.", error)
            storageCanErase = true
        }
        if loaded.people.isEmpty { loaded.add(Person(displayName: "Me", relationship: .me)) }
        household = loaded
        selectedID = loaded.people[0].id
        storageProblem = problem
        unlockObserver = platform.protectedDataAvailableName.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.protectedDataAvailable() }
            }
        }
        do {
            if let contents {
                directory = contents.sites.filter { $0.excluded == nil }; brokers = contents.brokers; platforms = contents.platforms
                jurisdictions = contents.jurisdictions; registrySummary = contents.registrySummary; termsLibrary = contents.termsLibrary
            } else {
                guard let catalogURL else { throw CocoaError(.fileNoSuchFile) }
                try Catalog.use(catalogURL)
                let c = try Catalog.contents(of: catalogURL)
                directory = c.sites; brokers = c.brokers; platforms = c.platforms; jurisdictions = c.jurisdictions
                registrySummary = c.registrySummary; termsLibrary = c.termsLibrary
            }
        } catch {
            loadError = Loc.f("Could not load the broker registry: %@", error)
        }
        #if DEBUG
        if let i = args.firstIndex(of: "-uitest-sites"), args.indices.contains(i + 1), let n = Int(args[i + 1]) {
            directory = SiteSample.pick(directory, count: n)
        }
        if args.contains("-reset-daily") { for k in ["daily.themes", "daily.day", "daily.batches", "summary.day", "followup.explained", "emaillinks.explained"] { defaults.removeObject(forKey: k) } }
        if args.contains("-uitest-seed-profile"), var me = household.people.first(where: { $0.relationship == .me }) {
            me.names = [NameEntry(kind: .legal, name: "Pat Example")]
            me.addresses = [Address(street: "1 Main St", city: "Springfield", state: "IL", zip: "62701")]
            me.birthdate = "1985-03-14"
            household.update(me)
            household.setContactEmail("pat@example.com")
            household.updateAuto { $0.decidedAt = Date() }
        }
        if let i = args.firstIndex(of: "-uitest-seed-challenged"), args.indices.contains(i + 1) {
            let wanted = Set(args[i + 1].split(separator: ",").map(String.init))
            for e in directory where wanted.contains(e.domain) {
                household.mutateProgress(for: selectedID) {
                    $0.recordOptOutAttempt(OptOutAttempt(date: Date().addingTimeInterval(-3_600), outcome: "challenged", detail: "a Cloudflare check", source: OptOutAttempt.automatic), site: e.id)
                }
            }
        }
        if args.contains("-uitest-seed-history") {
            let running = args.firstIndex(of: "-only-domains").flatMap { args.indices.contains($0 + 1) ? Set(args[$0 + 1].split(separator: ",").map(String.init)) : nil } ?? []
            seedHistoryForTesting(skipping: { running.contains($0.domain) })
        }
        if args.contains("-uitest-seed-multi"), var me = household.people.first(where: { $0.relationship == .me }) {
            me.names += [NameEntry(kind: .previousLegal, name: "Patricia Example"), NameEntry(kind: .nickname, name: "Patty")]
            me.addresses += [Address(street: "22 Oak Ave", city: "Portland", state: "OR", zip: "97201"), Address(street: "9 Pine Rd", city: "Austin", state: "TX", zip: "78701")]
            me.emails = ["pat.work@example.com", "pat.old@example.org"]
            me.phones = ["7735550101", "7735550102"]
            household.update(me)
        }
        if args.contains("-uitest-seed-family"), let me = household.people.first(where: { $0.relationship == .me }) {
            var mom = me
            mom.id = UUID(); mom.displayName = "Mom"; mom.relationship = .parent
            household.add(mom); selectedID = mom.id
        }
        if args.contains("-uitest-approve-terms") { household.approveTerms(libraryVersion: termsLibrary?.version ?? 0) }
        if args.contains("-uitest-approved-old-terms") { household.approveTerms(libraryVersion: (termsLibrary?.version ?? 0) - 1) }
        if args.contains("-uitest-auto-on") { household.updateAuto { $0.turnOnBoth(now: Date()) } }
        #endif
    }

    #if DEBUG
    private nonisolated static func exportFile(_ name: String, write: (URL) throws -> Void) {
        guard ProcessInfo.processInfo.arguments.contains("-export-evidence"),
              let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let dir = docs.appendingPathComponent("evidence-export")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? write(dir.appendingPathComponent(name))
    }
    nonisolated static func exportForReview(_ domain: String, _ jpeg: Data) { exportFile(domain + ".jpg") { try jpeg.write(to: $0) } }
    nonisolated static func exportResults(_ rows: [(String, String)]) {
        exportFile("results.tsv") { try rows.map { "\($0.0)\t\($0.1)" }.joined(separator: "\n").write(to: $0, atomically: true, encoding: .utf8) }
    }
    func runDemoOptOut() async {
        guard let me = people.first(where: { $0.relationship == .me }) else { return }
        if ProcessInfo.processInfo.arguments.contains("-continued-demo") { await runAutoOptOut(for: me); return }
        await runAutoOptOut(for: me, submitter: platform.makeDemoSubmitter())
    }
    #else
    nonisolated static func exportForReview(_ domain: String, _ jpeg: Data) {}
    nonisolated static func exportResults(_ rows: [(String, String)]) {}
    #endif

    func complete(_ broker: Broker, step: Int) {
        let wasDone = progress.isDone(broker.id)
        household.mutateProgress(for: selectedID) { $0.complete(broker, step: step) }
        save()
        if !wasDone, progress.isDone(broker.id), broker.recheck != nil,
           !ProcessInfo.processInfo.arguments.contains("-uitest-reset") {
            platform.requestNotificationPermission()
        }
    }

    // MARK: Platforms

    private func eligiblePlatforms(for person: Person) -> [Platform] {
        platforms.filter { $0.live && $0.eligible(person, ownerState: household.ownerState) }
    }

    var platformQueue: [Broker] { selectedPerson.map { eligiblePlatforms(for: $0).map(walkthrough) } ?? [] }

    func walkthrough(_ platform: Platform) -> Broker {
        var b = platform.walkthrough
        b.covers = platform.coveredDomains
        return b
    }

    func platform(forWalkthrough id: String) -> Platform? { platforms.first { $0.id == id } }
    var ownerState: String? { household.ownerState }
    func setOwnerState(_ code: String?) { household.setOwnerState(code); save() }

    var ownerStateCode: String? {
        if let me = household.people.first(where: { $0.relationship == .me }), let state = me.currentAddress?.state,
           let name = USStates.name(for: state), let code = USStates.code(for: name) { return code }
        return household.ownerState
    }

    var showsCaliforniaDrop: Bool { ownerCountry == "US" && ownerStateCode == "CA" }
    func jurisdiction(code: String) -> Jurisdiction? { jurisdictions.first { $0.id == "us-" + code.lowercased() } }
    func jurisdiction(id: String) -> Jurisdiction? { jurisdictions.first { $0.id == id } }

    // MARK: Where the owner lives

    var ownerCountry: String? {
        if let chosen = household.ownerCountry { return chosen }
        let region = Locale.current.region?.identifier
        return region.flatMap { r in r == "US" || jurisdictions.contains { $0.kind == "country" && $0.code == r } ? r : nil }
    }

    var placeChosenExplicitly: Bool { household.ownerCountry != nil && (household.ownerCountry != "US" || household.ownerState != nil) }
    func setOwnerCountry(_ code: String?) { household.setOwnerCountry(code); save() }

    private var countryOptionsCache: (language: String, items: [(code: String, name: String)])?
    var countryOptions: [(code: String, name: String)] {
        if let c = countryOptionsCache, c.language == language { return c.items }
        var items = jurisdictions.filter { $0.kind == "country" }.map { (code: $0.code, name: $0.displayName) }
        items.append((code: "US", name: Locale(identifier: language).localizedString(forRegionCode: "US") ?? "United States"))
        let sorted = items.sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
        countryOptionsCache = (language, sorted)
        return sorted
    }

    var ownerJurisdiction: Jurisdiction? {
        switch ownerCountry {
        case "US": return ownerStateCode.flatMap { jurisdiction(code: $0) }
        case .some(let c) where c != "OTHER": return jurisdictions.first { $0.kind == "country" && $0.code == c }
        default: return nil
        }
    }

    func statements(for jurisdiction: Jurisdiction) -> [JurisdictionStatement] {
        jurisdiction.statements(summary: registrySummary, platforms: platforms, others: jurisdictions)
    }

    func platformCover(for entry: DirectoryEntry) -> (platform: Platform, coverage: Platform.Coverage, until: Date?)? {
        guard let person = selectedPerson else { return nil }
        for p in eligiblePlatforms(for: person) {
            if let c = p.covers(domain: entry.domain) {
                return (p, c, household.progress(for: person.id).doneAt[p.id].map(p.holdUntil))
            }
        }
        return nil
    }

    struct PlatformGroup: Identifiable {
        let platform: Platform
        let brokers: [Broker]
        let entries: [DirectoryEntry]
        var id: String { platform.id }
        var count: Int { brokers.count + entries.count }
    }

    func isHandledByPlatform(_ entry: DirectoryEntry) -> Bool { platformCover(for: entry) != nil }
    func isHandledByPlatform(_ broker: Broker) -> Bool { Directory.entry(for: broker, in: directory).map(isHandledByPlatform) ?? false }
    var totalSites: Int { Set(plan.flatMap { $0.tasks.flatMap(\.domains) }).count + closedSites.count + lockedSites.count }
    var lockedSites: [DirectoryEntry] { OptOutPlan.locked(plan, entries: directory) }
    var entryByDomain: [String: DirectoryEntry] { sites.byDomain }
    var closedSites: [DirectoryEntry] { directory.filter { $0.closed != nil }.sorted { $0.domain < $1.domain } }

    // MARK: First-visit guides

    func shouldCoach(_ id: String) -> Bool { !defaults.bool(forKey: "coach.\(id)") }
    func didCoach(_ id: String) { defaults.set(true, forKey: "coach.\(id)") }
    func resetCoaching() { for id in CoachGuide.allIDs { defaults.removeObject(forKey: "coach.\(id)") } }

    // MARK: The plan

    var localStates: Set<String> {
        var out = Set<String>()
        if let code = ownerStateCode { out.insert(code) }
        for a in selectedPerson?.addresses ?? [] { if let c = USStates.code(for: a.state) ?? (a.state.count == 2 ? a.state.uppercased() : nil) { out.insert(c) } }
        return out
    }

    var countryHasRegistries: Bool { (ownerCountry ?? "US") == "US" }
    var queue: [QueueBand] { builtPlan().queue }

    private var planCache: (plan: [PlanStep], queue: [QueueBand])?
    #if DEBUG
    private(set) var planBuilds = 0
    private(set) var semiQueueBuilds = 0
    #endif

    private func builtPlan() -> (plan: [PlanStep], queue: [QueueBand]) {
        if let planCache { return planCache }
        #if DEBUG
        planBuilds += 1
        #endif
        let plan = buildPlan(for: selectedPerson)
        let built = (plan, OptOutPlan.queue(plan, local: localStates, countryHasRegistries: countryHasRegistries))
        planCache = built
        semiQueueCache = nil
        return built
    }

    private var semiQueueCache: [String]?
    var semiQueue: [String] {
        let steps = plan
        if let semiQueueCache { return semiQueueCache }
        #if DEBUG
        semiQueueBuilds += 1
        #endif
        let q = OptOutPlan.verifyQueue(steps, entries: directory)
        semiQueueCache = q
        return q
    }

    // MARK: Regions

    private func otherRegionsKey(_ id: UUID) -> String { "regions.other.\(id.uuidString)" }
    func includesOtherRegions(for id: UUID? = nil) -> Bool { _ = regionTick; return defaults.bool(forKey: otherRegionsKey(id ?? selectedID)) }
    func setIncludeOtherRegions(_ on: Bool) { defaults.set(on, forKey: otherRegionsKey(selectedID)); regionTick += 1 }
    var regionSplit: (inRegion: [DirectoryEntry], elsewhere: [DirectoryEntry]) { Regions.partition(directory, country: ownerCountry) }

    private func scopedDirectory(for person: Person?) -> [DirectoryEntry] {
        let split = regionSplit
        return split.elsewhere.isEmpty || (person.map { includesOtherRegions(for: $0.id) } ?? false) ? directory : split.inRegion
    }

    var offerOtherRegions: Bool {
        !includesOtherRegions() && !regionSplit.elsewhere.isEmpty && remainingKinds.isEmpty && activitySummary.sites > 0
    }

    func buildPlan(for person: Person?) -> [PlanStep] {
        let eligible = person.map(eligiblePlatforms) ?? []
        let attempts = person.map { household.progress(for: $0.id).optOutAttempts } ?? [:]
        let confirming = person?.mayConfirmOwnIdentity() ?? false
        var verdicts: [String: MethodVerdict] = [:]
        return OptOutPlan.build(entries: scopedDirectory(for: person).filter { $0.closed == nil && $0.onlyFor == nil }, brokers: brokers, platforms: eligible,
                                classifyEntry: { e in
                                    if let v = verdicts[e.id] { return v }
                                    let last = attempts[e.id]?.last?.outcome
                                    let v = OptOutMethods.classify(resolved(e), confirmingIdentity: confirming, challengedBefore: last == "challenged",
                                                                   failedBefore: last == "failed" || last == "rejected")
                                    verdicts[e.id] = v; return v
                                }, classifyBroker: { OptOutMethods.classify($0, in: directory) })
    }

    var fullPassSize: Int {
        let sample = Person(displayName: "Sample", relationship: .me, names: [NameEntry(kind: .legal, name: "Pat Example")],
                            addresses: [Address(street: "1 Main St", city: "Springfield", state: "IL", zip: "62701")], emails: ["pat@example.com"], phones: ["555-0100"],
                            birthdate: "1980-01-01", confirmsOwnIdentity: true)
        return AutoOptOut.backgroundSites(.full, entries: directory.map(resolved), person: sample, progress: Progress()).count
    }

    func backgroundDomains(for original: Person, kind: RunKind, person: Person? = nil, now: Date = Date()) -> Set<String> {
        let p = person ?? formPerson(original)
        let plans = person == nil ? fillPlans(for: original) : nil
        return Set(AutoOptOut.backgroundSites(kind, entries: directory.map(resolved), person: p, progress: household.progress(for: original.id), now: now, plans: plans).map(\.domain))
    }

    private var plansMemo: FillPlans?
    func fillPlans(for original: Person) -> FillPlans {
        let p = formPerson(original)
        if let m = plansMemo, m.person == p { return m }
        let m = FillPlans(person: p); plansMemo = m; return m
    }

    func automaticDomains(for person: Person) -> Set<String> {
        let steps = person.id == selectedID ? plan : buildPlan(for: person)
        return Set(steps.flatMap(\.tasks).filter { $0.kind == .automatic }.flatMap(\.domains))
    }

    var plan: [PlanStep] { builtPlan().plan }

    func isDone(_ task: PlanTask) -> Bool {
        switch task.kind {
        case .platform(let id): return progress.isDone(id)
        case .flow(let id): return brokers.first { $0.id == id }.map { household.summary(for: $0).isFinished } ?? false
        case .site(let id): return sites[id: id]?.isHandled(progress) ?? (progress.optOutAttempts[id]?.contains(where: \.wasSubmitted) ?? false)
        case .verify:
            let ids = Set(sites.entries(domains: task.domains).map(\.id))
            return !ids.isEmpty && ids.allSatisfy { progress.optOutAttempts[$0]?.contains(where: \.wasSubmitted) ?? false }
        case .emails:
            let ids = Set(sites.entries(domains: task.domains).map(\.id))
            return !ids.isEmpty && ids.allSatisfy { wasEmailed($0) }
        case .automatic:
            if let tally = currentPeriodTally, tally.total > 0 { return tally.complete }
            return !task.domains.isEmpty && task.domains.allSatisfy { d in sites[domain: d].map(\.id).map { progress.optOutAttempts[$0]?.contains(where: \.wasSubmitted) ?? false } ?? true }
        }
    }

    var queueBrokers: [Broker] { brokers.filter { !isHandledByPlatform($0) } }
    var workSites: [DirectoryEntry] { unguidedSites.filter { !isHandledByPlatform($0) } }

    var platformGroups: [PlatformGroup] {
        guard let person = selectedPerson else { return [] }
        var claimed = Set<String>()
        return eligiblePlatforms(for: person).compactMap { p in
            let entries = unguidedSites.filter { !claimed.contains($0.domain) && p.covers(domain: $0.domain) != nil }
            let flows = brokers.filter { b in
                guard let e = Directory.entry(for: b, in: directory) else { return false }
                return !claimed.contains(e.domain) && p.covers(domain: e.domain) != nil
            }
            claimed.formUnion(entries.map(\.domain))
            claimed.formUnion(flows.compactMap { Directory.entry(for: $0, in: directory)?.domain })
            return entries.isEmpty && flows.isEmpty ? nil : PlatformGroup(platform: p, brokers: flows, entries: entries)
        }
    }

    func method(for broker: Broker) -> OptOutMethod { OptOutMethods.classify(broker, in: directory).method }

    func holds(for person: Person, now: Date = Date()) -> [String: PlatformHold] {
        var out: [String: PlatformHold] = [:]
        let progress = household.progress(for: person.id)
        for p in eligiblePlatforms(for: person) {
            let until: Date
            if let submitted = progress.doneAt[p.id] {
                until = p.holdUntil(submitted: submitted)
                guard now < until else { continue }
            } else { until = .distantFuture }
            for e in directory where p.covers(domain: e.domain) != nil && out[e.id] == nil { out[e.id] = PlatformHold(name: p.shortName, until: until) }
        }
        return out
    }

    // MARK: One email for every form

    var contactEmail: String { household.contactEmail ?? "" }
    var formEmail: String? { household.formEmail }
    var pageDetails: [DetailGroup] { selectedPerson.map { DetailChoices.groups(for: $0, email: formEmail) } ?? [] }

    // MARK: Draft & run log

    private var draftStore: ProfileDraftStore { ProfileDraftStore(database: store.database, keys: store.keyProvider) }
    private var runLogStore: RunLogStore { RunLogStore(database: store.database, keys: store.keyProvider) }

    func logRun(_ event: RunLog.Event, site: String? = nil, detail: String? = nil, now: Date = Date()) {
        if runLog.entries.isEmpty, !runLogLoaded { runLog = runLogStore.load() }
        runLogLoaded = true
        // Foreground transition still reports appIsActive == false transiently on iOS.
        let active = event == .foreground || platform.appIsActive
        runLog.add(RunLogEntry(date: now, event: event.rawValue, site: site, detail: detail, appActive: active,
                               awayFor: active && event != .foreground ? nil : leftScreenAt.map { (now.timeIntervalSince($0) * 10).rounded() / 10 }))
        let log = runLog, logs = runLogStore
        saveQueue.async { try? logs.save(log) }
    }
    private var runLogLoaded = false
    func currentRunLog() -> RunLog {
        if !runLogLoaded { runLog = runLogStore.load(); runLogLoaded = true }
        return runLog
    }

    func saveDraft(_ person: Person, email: String) {
        let draft = ProfileDraft(personID: person.id, person: person, email: email), drafts = draftStore
        saveQueue.async { try? drafts.save(draft) }
    }
    func loadDraft(for id: UUID) -> ProfileDraft? { saveQueue.sync { draftStore.load() }.flatMap { $0.personID == id ? $0 : nil } }
    func clearDraft() { let drafts = draftStore; saveQueue.async { drafts.clear() } }

    private static let setupDoneKey = "setup.profile.done"
    func resumeSetupIfNeeded() {
        let args = ProcessInfo.processInfo.arguments
        if args.contains(where: { $0.hasPrefix("-uitest") }), !args.contains("-uitest-resume-setup") { return }
        guard case .nothing = pending, !showProfileGate, storageProblem == nil, !defaults.bool(forKey: Self.setupDoneKey) else { return }
        if let p = selectedPerson, isReady(p) { defaults.set(true, forKey: Self.setupDoneKey); return }
        showProfileGate = true
    }

    func saveProfile(_ person: Person, contactEmail: String?) {
        household.update(person)
        if let contactEmail { household.setContactEmail(contactEmail) }
        save()
    }

    func setContactEmail(_ email: String) { household.setContactEmail(email); save() }

    func formPerson(_ person: Person) -> Person {
        guard let email = household.formEmail else { return person }
        var p = person
        p.emails = [email] + person.emails.filter { $0.lowercased() != email.lowercased() }
        return p
    }

    func isReady(_ person: Person) -> Bool { person.isComplete && household.formEmail != nil }

    var missingForSelected: [String] {
        guard let p = selectedPerson else { return [] }
        return p.missingRequiredDetails + (household.formEmail == nil ? [L10n.noun("Email address")] : [])
    }

    // MARK: Profile gate

    @Published var showProfileGate = false
    @Published var incomingLink: String?
    var coveredByASheet: Bool { if runReport != nil || showProfileGate { return true }; if case .nothing = pending { return false }; return true }

    static func sharedLink(in url: URL) -> String? {
        guard url.scheme == "exnay", url.host == "link",
              let u = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "u" })?.value,
              let link = URL(string: u), ["https", "http"].contains(link.scheme?.lowercased() ?? "") else { return nil }
        return u
    }
    private var afterProfile: (() -> Void)?

    func requireProfile(_ action: @escaping () -> Void) {
        if let p = selectedPerson, isReady(p) { action(); return }
        afterProfile = action
        showProfileGate = true
    }

    func profileGateFinished(completed: Bool) {
        showProfileGate = false
        if completed { defaults.set(true, forKey: Self.setupDoneKey) }
        let next = afterProfile; afterProfile = nil
        if completed { next?(); Task { await runDueAutomation() } }
    }

    var incompleteReason: String? {
        let missing = missingForSelected
        guard let p = selectedPerson, !missing.isEmpty else { return nil }
        return Loc.f("Add %@'s %@ to start.", p.displayName, missing.joined(separator: ", "))
    }

    var searchBlockedReason: String? {
        if let incomplete = incompleteReason { return incomplete }
        guard let p = selectedPerson, !p.canBeSearched() else { return nil }
        let why = p.isPublicFigure ? "a public figure" : "under 18"
        return Loc.f("Searches are off for %@ (%@). Several sites' terms don't allow searching for minors, public officials or celebrities. Opt-out requests still work.", p.displayName, why)
    }

    // MARK: Automatic protection

    struct AutoOptOutRow: Identifiable, Equatable { let id: String; let domain: String; let result: AutoOptOutResult }

    var autoSettings: AutoSettings { household.autoSettings }
    var autoOptOutStarted: Bool { household.autoSettings.lastOptOut != nil || autoBusy == "optout" }

    func method(for entry: DirectoryEntry) -> MethodVerdict { method(for: entry, person: selectedPerson) }

    func method(for entry: DirectoryEntry, person: Person?) -> MethodVerdict {
        let last = person.flatMap { household.progress(for: $0.id).optOutAttempts[entry.id]?.last?.outcome }
        return OptOutMethods.classify(resolved(entry), confirmingIdentity: person?.mayConfirmOwnIdentity() ?? false, challengedBefore: last == "challenged",
                                      failedBefore: last == "failed" || last == "rejected")
    }

    func setAuto(scan: Bool, optOut: Bool) {
        household.updateAuto { a in
            if scan || optOut { a.turnOnBoth(now: a.decidedAt ?? Date()) }
            else { a.declineForNow(now: a.decidedAt ?? Date()) }
            a.scanEnabled = scan; a.optOutEnabled = optOut
            if optOut { a.stoppedByPerson = nil }
        }
        save()
        if scan || optOut, !ProcessInfo.processInfo.arguments.contains("-uitest-reset") { platform.requestNotificationPermission() }
        platform.scheduleAutomation(autoSettings)
    }

    private static var skipsTrackingPromptForTests: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains(where: { $0.hasPrefix("-uitest") })
        #else
        false
        #endif
    }

    private func beginOptOutRun(total: Int, useContinued: Bool) {
        autoBusy = "optout"; autoStopRequested = false; personStopRequested = false; runCutOff = false
        let earliest = people.compactMap { household.progress(for: $0.id).optOutAttempts.values.flatMap { $0 }.filter(\.wasSubmitted).map(\.date).min() }.min()
        if household.autoSettings.periodAnchor == nil { household.updateAuto { $0.periodAnchor = min(earliest ?? Date(), Date()) } }
        let carriedOn = household.autoSettings.passStarted != nil
        household.updateAuto {
            $0.optOutResumePending = true; $0.pausedAt = nil; $0.pauseReason = nil; $0.thisRunStarted = Date()
            if $0.passStarted == nil { $0.passStarted = Date(); $0.passKind = $0.nextRunKind(now: Date()); $0.runStarted = $0.passStarted }
        }
        save()
        askToResume = false
        logRun(.runStarted, detail: "\(household.autoSettings.passKind?.rawValue ?? "run")\(carriedOn ? ", carried on" : ""), \(total) sites")
        if useContinued {
            continuedRun = platform.startContinuedRun(total: max(total, 1), onExpire: { [weak self] in
                guard let self else { return }
                self.continuedRunExpired(appActive: self.platform.appIsActive)
            })
            if let continuedRun {
                logRun(continuedGranted ? .backgroundTimeGranted : .backgroundTimeRequested)
                continuedRun.onGranted = { [weak self] in self?.logRun(.backgroundTimeGranted) }
            } else { logRun(.backgroundTimeRefused, detail: "iOS would not take the request, or this iOS has no background time for a run") }
        }
    }

    private func pauseRun(_ reason: String) {
        household.updateAuto { $0.pausedAt = Date(); $0.pauseReason = reason }
        save()
        logRun(.paused, detail: reason)
    }

    func stopAutoOptOut() {
        guard autoBusy == "optout" else { return }
        personStopRequested = true
        household.updateAuto { $0.stoppedByPerson = true }
        save()
        logRun(.stoppedByPerson)
        NSLog("OptOutRun: stopped by the person")
    }

    func continuedRunExpired(appActive: Bool) {
        continuedRun?.finish(success: false)
        continuedRun = nil
        NSLog("OptOutRun: iOS ended the background time (app active=%d)", appActive ? 1 : 0)
        logRun(.backgroundTimeEnded)
        guard !appActive else { return }
        autoStopRequested = true
        pauseRun(Self.pausedBackgroundTimeEnded)
        platform.notifyPaused()
    }

    func scheduledTaskEnded() {
        logRun(.scheduledTaskEnded)
        guard autoBusy == "optout" else { return }
        autoStopRequested = true
        pauseRun(Self.pausedScheduledTaskEnded)
        platform.notifyPaused()
    }

    func memoryWarning() { if autoBusy != nil || household.autoSettings.optOutResumePending == true { logRun(.memoryWarning) } }

    @Published private(set) var activityCounts: ActivityCounts?
    func noteActivity(_ rows: [ActivityRow]) { activityCounts = ActivityCounts(rows) }
    func refreshActivityCounts() {
        guard let p = selectedPerson, storageProblem == nil else { return }
        let inputs = activityInputs(for: p)
        Task { [weak self] in
            let rows = await Task.detached(priority: .utility) { AppModel.activityPage(inputs).rows }.value
            self?.noteActivity(rows)
        }
    }
    private var countsRefresh: Task<Void, Never>?
    #if DEBUG
    private(set) var countsRefreshes = 0
    #endif
    func refreshActivityCountsSoon() {
        countsRefresh?.cancel()
        countsRefresh = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            #if DEBUG
            self?.countsRefreshes += 1
            #endif
            self?.refreshActivityCounts()
        }
    }

    struct ActivityCounts: Equatable {
        var groups: [ActivityGroup: Int]
        init(_ rows: [ActivityRow]) { groups = Dictionary(grouping: rows, by: \.group).mapValues(\.count) }
        init(groups: [ActivityGroup: Int]) { self.groups = groups }
        subscript(_ g: ActivityGroup) -> Int? { groups[g] }
        var total: Int { groups.values.reduce(0, +) }
        var scanned: Int { total - stillToDo }
        var needsYou: Int { groups[.needsYou] ?? 0 }
        var stillToDo: Int { groups[.notTried] ?? 0 }
        var complete: Bool { stillToDo == 0 }
    }

    var autoCardComplete: Bool {
        guard let c = activityCounts, autoBusy == nil else { return false }
        return c.complete || (!autoSettings.resumable && autoSettings.pausedAt == nil && autoSettings.stoppedByPerson != true)
    }

    static func moreToRunLine(_ c: ActivityCounts) -> String? {
        switch c.stillToDo {
        case 0: return nil
        case 1: return Loc.t("1 more site can run automatically")
        default: return Loc.f("%lld more sites can run automatically", c.stillToDo)
        }
    }

    struct RetryCounts: Equatable, Sendable {
        var pageDidNotLoad = 0, formNotFinished = 0, fullPass = 0
        var total: Int { pageDidNotLoad + formNotFinished + fullPass }
        nonisolated static func pageDidNotLoad(_ detail: String?) -> Bool {
            let d = (detail ?? "").lowercased()
            return [FormRun.pageGone, FormRun.pageRefused, FormRun.wrongCountry, "timed out", "did not load", "could not be reached", "connection", "network", "offline"]
                .contains { d.contains($0.lowercased()) }
        }
    }

    static func retryLine(_ r: RetryCounts) -> String? {
        guard r.total > 0 else { return nil }
        var why: [String] = []
        if r.pageDidNotLoad > 0 { why.append(Loc.f("the page did not load (%lld)", r.pageDidNotLoad)) }
        if r.formNotFinished > 0 { why.append(Loc.f("the form did not finish (%lld)", r.formNotFinished)) }
        if r.fullPass > 0 { why.append(Loc.f("a full pass tries checks again, as they change (%lld)", r.fullPass)) }
        return Loc.f("Run now tries %lld of these again, since a run may get through: %@", r.total, why.joined(separator: ", "))
    }

    nonisolated static func groupCounts(_ rows: [ActivityRow]) -> [ActivityGroup: Int] { Dictionary(grouping: rows, by: \.group).mapValues(\.count) }
    static func activityCountsLine(_ c: ActivityCounts) -> String { Loc.f("Scanned %lld sites", c.scanned) }

    private func healSteps(more: Int = 0, done: Int = 0) {
        guard autoBusy == "optout", let p = autoProgress, more > 0 || done > 0 else { return }
        let next = (done: min(p.done + done, p.total + more), total: p.total + more)
        autoProgress = next
        continuedRun?.report(done: next.done, total: next.total)
    }

    private func endOptOutRun(interrupted: Bool) {
        refreshActivityCounts()
        logRun(.runEnded, detail: interrupted ? "stopped before every site was done" : "every site done")
        if interrupted, household.autoSettings.stoppedByPerson != true, household.autoSettings.pausedAt == nil, !personStopRequested {
            household.updateAuto { $0.pausedAt = Date(); $0.pauseReason = Self.pausedEarly }
            logRun(.stoppedEarly, detail: Self.pausedEarly)
        }
        autoBusy = nil; autoProgress = nil
        planCache = nil
        if !interrupted {
            household.updateAuto {
                $0.optOutResumePending = nil
                if $0.passKind == .full { $0.lastFullRun = Date() }
                $0.passStarted = nil; $0.passKind = nil; $0.passEverySite = nil
            }
        }
        continuedRun?.finish(success: !interrupted)
        continuedRun = nil
        save(); endBackgroundTime()
        if interrupted, platform.appIsActive { offerToResume() }
    }

    // MARK: Run periods

    func runPeriod(now: Date = Date()) -> RunPeriod? { autoSettings.periodAnchor.map { RunPeriod.containing(now, anchor: $0) } }

    func automaticSites(for person: Person, now: Date = Date()) -> [DirectoryEntry] {
        let domains = automaticDomains(for: person)
        let kept = Set(autoSettings.periodTargetIDs(person: person.id.uuidString))
        return directory.filter { domains.contains($0.domain) || kept.contains($0.id) }.sorted { $0.domain < $1.domain }
    }

    func periodHistory(for person: Person, now: Date = Date()) -> [PeriodTally] {
        guard let anchor = autoSettings.periodAnchor else { return [] }
        return RunPeriods.history(anchor: anchor, now: now, siteIDs: automaticSites(for: person).map(\.id), attempts: household.progress(for: person.id).optOutAttempts)
    }

    var currentPeriodTally: PeriodTally? { selectedPerson.flatMap { periodHistory(for: $0).first } }

    struct ActivityRow: Identifiable, Equatable {
        let id: String, domain: String
        let group: ActivityGroup
        let line: String
    }

    var runDatesLine: String? {
        let last = autoSettings.lastOptOut.map { Loc.date($0) }, next = autoSettings.nextOptOutDate().map { Loc.date($0) }
        switch (last, next) {
        case let (l?, n?): return Loc.f("Last run %@ · Next run %@", l, n)
        case let (l?, nil): return Loc.f("Last run %@", l)
        case let (nil, n?): return Loc.f("Next run %@", n)
        default: return nil
        }
    }

    func activityRows(for person: Person, now: Date = Date()) -> [ActivityRow] { Self.activityPage(activityInputs(for: person, now: now)).rows }
    func allRunsRows(for person: Person, now: Date = Date()) -> [ActivityRow] { Self.allRunsPage(activityInputs(for: person, now: now)) }

    nonisolated static func periodPage(_ i: ActivityInputs) -> [ActivityRow] {
        var whole = i; whole.since = nil
        return activityPage(whole).rows
    }

    nonisolated static func allRunsPage(_ i: ActivityInputs) -> [ActivityRow] {
        let now = i.now, progress = i.progress, attempts = progress.optOutAttempts
        let pass = Set(AutoOptOut.backgroundSites(.full, entries: i.entries, person: i.plans.person, progress: progress, now: now, plans: i.plans).map(\.domain))
        let ids = automaticRunSiteIDs(i, pass: pass)
        let byID = Dictionary(i.entries.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return RunPeriods.allRuns(siteIDs: Array(ids), attempts: attempts).compactMap { s -> ActivityRow? in
            guard let e = byID[s.id] else { return nil }
            func row(_ g: ActivityGroup, _ line: String) -> ActivityRow { ActivityRow(id: e.id, domain: e.domain, group: g, line: line) }
            if case .sent = s.group {
                return row(.sent, s.sends == 1 ? Loc.f("Sent once, on %@", Loc.date(s.lastSent ?? now)) : Loc.f("Sent %lld times, last on %@", s.sends, Loc.date(s.lastSent ?? now)))
            }
            if let only = e.onlyFor { return row(.noAction, Loc.f("Only holds data on %@: nothing to do unless that is you", only.who)) }
            if progress.isParked(e.id, now: now) { return row(.noAction, Loc.t("You set it aside")) }
            if s.group == .notListed || progress.notListedRecently(e.id, now: now) {
                return row(.noAction, Loc.f("Not listed: the site found no record of you on %@", Loc.date(progress.latestSiteCheck(e.id)?.date ?? s.last?.date ?? now)))
            }
            if s.group == .needsYou {
                let last = s.last.map { ReviewItem(id: e.id, domain: e.domain, outcome: $0.outcome, detail: $0.detail, date: $0.date, hasScreenshot: false).label } ?? ""
                return row(.needsYou, s.tries == 1 ? Loc.f("Tried once, never sent: %@", last) : Loc.f("Tried %lld times, never sent: %@", s.tries, last))
            }
            return row(.notTried, Loc.t("No run has tried it yet"))
        }.sorted { $0.domain < $1.domain }
    }

    struct ActivityInputs: @unchecked Sendable {
        let entries: [DirectoryEntry]
        let plans: FillPlans
        let progress: OptOutKitCore.Progress
        let holds: [String: PlatformHold]
        let period: RunPeriod?
        let nextKind: RunKind
        let automaticIDs: Set<String>
        let lastRun: [String: AutoOptOutResult]
        let now: Date
        var since: Date? = nil
        var runStart: Date? = nil
    }

    func activityInputs(for person: Person, now: Date = Date()) -> ActivityInputs {
        ActivityInputs(entries: directory.map(resolved), plans: fillPlans(for: person), progress: household.progress(for: person.id), holds: holds(for: person, now: now),
                       period: runPeriod(now: now), nextKind: autoSettings.nextRunKind(now: now), automaticIDs: Set(automaticSites(for: person, now: now).map(\.id)),
                       lastRun: Dictionary((optOutRun[person.id] ?? []).map { ($0.id, $0.result) }, uniquingKeysWith: { _, b in b }), now: now,
                       since: autoSettings.runStarted, runStart: autoSettings.thisRunStarted ?? autoSettings.runStarted)
    }

    nonisolated static func automaticRunSiteIDs(_ i: ActivityInputs, pass: Set<String>) -> Set<String> {
        var ids = i.automaticIDs
        for e in i.entries where pass.contains(e.domain) || (i.progress.optOutAttempts[e.id]?.contains { !$0.wasEmailed } ?? false) { ids.insert(e.id) }
        return ids
    }

    nonisolated static func activityPage(_ i: ActivityInputs) -> (rows: [ActivityRow], runNow: Int, retry: RetryCounts, runCounts: [ActivityGroup: Int]) {
        let now = i.now, progress = i.progress, period = i.period
        let fullSites = AutoOptOut.backgroundSites(.full, entries: i.entries, person: i.plans.person, progress: progress, now: now, plans: i.plans)
        let pass = Set(fullSites.map(\.domain))
        let neverTried = Set(i.entries.filter { (progress.optOutAttempts[$0.id] ?? []).isEmpty }.map(\.domain))
        let nextPass = i.nextKind == .full ? pass
            : Set(fullSites.filter { AutoOptOut.inRepeatPass($0, progress: progress) }.map(\.domain)).union(pass.intersection(neverTried))
        var reasons: [String: AutoOptOutResult?] = [:]
        func reason(_ e: DirectoryEntry) -> AutoOptOutResult? {
            if let r = reasons[e.id] { return r }
            let r = skipResult(AutoOptOut.standIn(e), plans: i.plans, progress: progress, everySite: false, hold: i.holds[e.id], period: period, now: now)
            reasons[e.id] = r; return r
        }
        let ids = automaticRunSiteIDs(i, pass: pass)
        let byID = Dictionary(i.entries.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let rows = RunPeriods.activity(siteIDs: Array(ids), attempts: progress.optOutAttempts, period: period, since: i.since).compactMap { s -> ActivityRow? in
            guard let e = byID[s.id] else { return nil }
            var group = s.group, date = s.date
            if group == .notListed { group = .noAction }
            if group == .notTried, progress.notListedRecently(e.id, now: now), !progress.isParked(e.id, now: now) { group = .noAction; date = progress.latestSiteCheck(e.id)?.date }
            if let only = e.onlyFor, group != .sent, !s.byPerson { return ActivityRow(id: e.id, domain: e.domain, group: .noAction, line: Loc.f("Only holds data on %@: nothing to do unless that is you", only.who)) }
            let line: String
            switch group {
            case .sent: line = s.unconfirmed ? Loc.f("Sent %@; the site did not show a confirmation", Loc.date(date ?? now)) : Loc.f("Sent %@", Loc.date(date ?? now))
            case .earlier where s.byPerson: line = Loc.f("You sent it yourself on %@", Loc.date(date ?? now))
            case .notListed, .noAction, .earlier: line = Loc.f("Not listed: the site found no record of you on %@", Loc.date(date ?? now))
            case .needsYou: line = ReviewItem(id: e.id, domain: e.domain, outcome: s.outcome ?? "failed", detail: s.detail, date: s.date ?? now, hasScreenshot: false).label
            case .notTried:
                let attempts = progress.optOutAttempts[e.id] ?? []
                if progress.isParked(e.id, now: now) { return ActivityRow(id: e.id, domain: e.domain, group: .noAction, line: Loc.t("You set it aside")) }
                if let why = reason(e) {
                    switch why {
                    case .tooSoon:
                        let sent = attempts.filter(\.wasSubmitted).map(\.date).max() ?? now
                        return ActivityRow(id: e.id, domain: e.domain, group: .earlier, line: Loc.f("Sent %@, in an earlier run", Loc.date(sent)))
                    case .coveredByPlatform, .skippedNotListed: return ActivityRow(id: e.id, domain: e.domain, group: .noAction, line: why.label)
                    case .needsData, .needsYou: return ActivityRow(id: e.id, domain: e.domain, group: .needsYou, line: why.label)
                    default: line = why.label
                    }
                } else if !nextPass.contains(e.domain) {
                    let last = attempts.last
                    if let last, last.wasEmailed { return ActivityRow(id: e.id, domain: e.domain, group: .earlier, line: Loc.f("You emailed your request on %@", Loc.date(last.date))) }
                    if let last, AutoOptOut.lastAttemptNeedsPerson(last) { return ActivityRow(id: e.id, domain: e.domain, group: .needsYou, line: AppModel.leftForPersonLine(last)) }
                    if !pass.contains(e.domain) { return ActivityRow(id: e.id, domain: e.domain, group: .needsYou, line: Loc.t("A run cannot send this form: it is in your semi-automated queue")) }
                    line = AppModel.leftForPersonLine(last)
                } else if let r = i.lastRun[e.id] { line = r.label }
                else { line = i.since == nil ? Loc.t("Not tried yet this period") : Loc.t("Not tried yet in this run") }
            }
            return ActivityRow(id: e.id, domain: e.domain, group: group, line: line)
        }.sorted { $0.domain < $1.domain }
        let remaining = AutoOptOut.notSent(in: period, i.entries.filter { nextPass.contains($0.domain) }, progress: progress)
        let runNowDomains = Set(remaining.filter { reason($0) == nil }.map(\.domain))
        var retry = RetryCounts()
        for r in rows where r.group == .needsYou && runNowDomains.contains(r.domain) {
            let last = progress.optOutAttempts[r.id]?.last
            if let last, AutoOptOut.lastAttemptNeedsPerson(last) { retry.fullPass += 1 }
            else if RetryCounts.pageDidNotLoad(last?.detail) { retry.pageDidNotLoad += 1 } else { retry.formNotFinished += 1 }
        }
        return (rows, runNowDomains.count, retry, runCounts(i, ids: ids, byID: byID))
    }

    nonisolated static func runCounts(_ i: ActivityInputs, ids: Set<String>, byID: [String: DirectoryEntry]) -> [ActivityGroup: Int] {
        guard let start = i.runStart else { return [:] }
        var counts: [ActivityGroup: Int] = [:]
        for id in ids {
            let all = (i.progress.optOutAttempts[id] ?? []).filter { !$0.wasEmailed }
            let tried = all.filter { $0.date >= start }
            guard let last = tried.max(by: { $0.date < $1.date }) else { continue }
            let group: ActivityGroup
            if tried.contains(where: \.wasSentByRun) { group = .sent }
            else if all.contains(where: { $0.wasSubmitted && (i.period?.contains($0.date) ?? true) }) { continue }
            else if last.wasNotListed || byID[id]?.onlyFor != nil { group = .noAction }
            else { group = .needsYou }
            counts[group, default: 0] += 1
        }
        return counts
    }

    nonisolated static func humanCheckLine(_ detail: String?) -> String {
        let what = (detail ?? "").trimmingCharacters(in: .whitespaces)
        if what.isEmpty || what.lowercased() == "a human check" { return Loc.t("Blocked by a human check: only you can clear it") }
        return Loc.f("Blocked by a human check (%@): only you can clear it", what)
    }

    nonisolated static func leftForPersonLine(_ last: OptOutAttempt?) -> String {
        guard let last else { return Loc.t("Waits for the next full re-test") }
        if AutoOptOut.isHumanCheck(outcome: last.outcome, detail: last.detail) { return humanCheckLine(last.detail) }
        if AutoOptOut.lastAttemptNeedsPerson(last), let detail = last.detail, !detail.isEmpty { return Loc.f("Needs you: %@", detail) }
        return Loc.t("Waits for the next full re-test")
    }

    private func recordRunRow(_ entry: DirectoryEntry, _ result: AutoOptOutResult, for personID: UUID) {
        var rows = optOutRun[personID] ?? []
        rows.removeAll { $0.id == entry.id }
        rows.append(AutoOptOutRow(id: entry.id, domain: entry.domain, result: result))
        optOutRun[personID] = rows
    }

    func recordAutoResult(_ entry: DirectoryEntry, _ result: AutoOptOutResult, pageSaid: String? = nil, for personID: UUID, dryRun: Bool) {
        MainThreadWatch.note("recording a result")
        defer { MainThreadWatch.note("after recording a result") }
        guard !dryRun else { return }
        if var attempt = AutoOptOut.attempt(for: result, now: Date(), pageSaid: pageSaid) {
            attempt.source = OptOutAttempt.automatic
            household.mutateProgress(for: personID) { $0.recordOptOutAttempt(attempt, site: entry.id) }
        }
        logRun(.site, site: entry.domain, detail: String(describing: result) + (RunStep.takeFrozen().map { "; given up while \($0)" } ?? ""))
        recordRunRow(entry, result, for: personID)
        save()
    }

    func refreshReminders() {
        platform.updateReminders(summary: activitySummary, target: remainingKinds.first.flatMap { BrokerCategory(rawValue: $0.kind) })
    }

    func appDidEnterBackground() {
        refreshReminders()
        leftScreenAt = Date()
        guard autoBusy == "optout", backgroundTask == 0 else { return }
        logRun(.background, detail: continuedGranted ? "the run has its own background time" : "no background time for the run")
        if continuedGranted { return }
        backgroundTask = platform.beginBackgroundTask("optout-finish-site") { [weak self] in
            Task { @MainActor in self?.logRun(.finishSiteTimeEnded); self?.autoStopRequested = true; self?.platform.notifyPaused(); self?.endBackgroundTime() }
        }
        autoStopRequested = true
        logRun(.stopAfterSite)
        pauseRun(Self.pausedLeftScreen)
        NSLog("OptOutRun: background, finishing the current site then stopping")
        platform.scheduleResume()
    }

    func appDidBecomeActive() {
        protectedDataAvailable()
        refreshActivityCounts()
        endBackgroundTime()
        refreshReminders()
        if autoBusy == "optout" {
            autoStopRequested = false
            logRun(.foreground)
            household.updateAuto { $0.pausedAt = nil; $0.pauseReason = nil }
        }
        let opened = !openedBefore || leftScreenAt != nil
        openedBefore = true
        if opened { warnIfVPN() }
        leftScreenAt = nil
        offerToResume()
    }

    func warnIfVPN() {
        guard platform.vpnIsOn, !defaults.bool(forKey: Self.vpnWarningOffKey) else { return }
        vpnWarning = true
    }

    func turnOffVPNWarning() { defaults.set(true, forKey: Self.vpnWarningOffKey); vpnWarning = false }

    func offerToResume() {
        guard autoBusy == nil, storageProblem == nil, !askToResume, household.autoSettings.resumable, people.contains(where: isReady) else { return }
        if household.autoSettings.pausedAt == nil {
            household.updateAuto { $0.pausedAt = Date(); $0.pauseReason = Self.pausedAppClosed }
            save()
            logRun(.foundCutOff, detail: Self.pausedAppClosed)
        }
        askToResume = true
        logRun(.resumeAsked, detail: household.autoSettings.pauseReason)
    }

    func resumeRun() {
        askToResume = false
        logRun(.resumeAccepted)
        guard autoBusy == nil else { return }
        Task {
            beginOptOutRun(total: 0, useContinued: true)
            for person in people where isReady(person) { await runAutoOptOut(for: person) }
            endOptOutRun(interrupted: runCutOff)
        }
    }

    func declineResume() {
        askToResume = false
        household.updateAuto { $0.stoppedByPerson = true }
        save()
        logRun(.resumeDeclined)
    }

    var resumeQuestion: String {
        let why: String
        switch household.autoSettings.pauseReason {
        case Self.pausedBackgroundTimeEnded, Self.pausedScheduledTaskEnded:
            why = Loc.t("It stopped when iOS took back its time to run in the background.")
        case Self.pausedLeftScreen: why = Loc.t("It stopped when you left the app.")
        case Self.pausedAppClosed: why = Loc.t("It stopped when the app was closed.")
        default: why = Loc.t("It stopped before it was done.")
        }
        return why + " " + Loc.t("Carry on with the sites it has not done yet? Keep the app open while it runs, so iOS does not stop it again.")
    }

    static let pausedBackgroundTimeEnded = "iOS took back the run's background time while the app was not on screen"
    static let pausedLeftScreen = "the app left the screen, and this iOS gives a run no background time"
    static let pausedAppClosed = "the app was closed, or ended by iOS, during the run"
    static let pausedScheduledTaskEnded = "iOS ended the scheduled background task the run was in"
    static let pausedEarly = "the run stopped before every site was done, for no reason it was told"

    func endBackgroundTime() {
        guard backgroundTask != 0 else { return }
        platform.endBackgroundTask(backgroundTask); backgroundTask = 0
    }

    func runAutoOptOut(for original: Person, dryRun: Bool = false, automaticOnly: Bool = true, everySite asked: Bool = false, submitter: FormSubmitter? = nil, inspector: PageInspector? = nil) async {
        let person = formPerson(original)
        let everySite = asked || (!dryRun && household.autoSettings.passStarted != nil && household.autoSettings.passEverySite == true)
        guard storageProblem == nil, isReady(original) else { return }
        if !dryRun, household.autoSettings.stoppedByPerson == true { household.updateAuto { $0.stoppedByPerson = nil } }
        let automatic = automaticDomains(for: original)
        let kind = household.autoSettings.nextRunKind(now: Date())
        var runnable = automaticOnly ? runDomains(for: original, kind: kind) : nil
        if !everySite, !dryRun, let r = runnable { runnable = remainingDomains(of: r, for: original) }
        var skippedReasons: [String: Int] = [:]
        if !dryRun, let r = runnable {
            let tryNow = willTry(r, for: original, everySite: everySite)
            let held = holds(for: original)
            for e in directory where r.contains(e.domain) && !tryNow.contains(e.domain) {
                if let why = skipReason(e, for: original, everySite: everySite, holds: held) { skippedReasons[why, default: 0] += 1 }
            }
            runnable = tryNow
        }
        var pinned = false
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "-only-domains"), args.indices.contains(i + 1) { runnable = Set(args[i + 1].split(separator: ",").map(String.init)); pinned = true }
        #endif
        let ownsBusy = autoBusy == nil && !dryRun
        if ownsBusy { beginOptOutRun(total: runnable?.count ?? directory.count, useContinued: submitter == nil) }
        var interrupted = false
        defer { if ownsBusy { endOptOutRun(interrupted: interrupted) } }
        var adID: String?
        if submitter == nil, !Self.skipsTrackingPromptForTests, platform.advertisingIDIsAsked(by: directory.filter { runnable?.contains($0.domain) ?? true }) { adID = await platform.currentAdvertisingID() }
        if !dryRun, let runnable {
            let ids = directory.filter { runnable.contains($0.domain) && automatic.contains($0.domain) }.map(\.id)
            household.updateAuto { $0.addPeriodTargets(ids, person: person.id.uuidString) }
        }
        let engine = AutoOptOut(submitter: submitter ?? platform.makeSubmitter(person: person, advertisingID: adID),
                                minInterval: everySite ? AutoOptOut.retestMinInterval : AutoOptOut.defaultMinInterval,
                                spacing: submitter == nil && !platform.sendsWithoutPause ? 2 : 0,
                                parallel: submitter == nil ? AutoOptOut.appParallel : 1)
        let now = Date()
        let passStart = household.autoSettings.passStarted
        let triedThisPass: (DirectoryEntry) -> Bool = { e in
            guard let passStart, !dryRun, let last = self.household.progress(for: original.id).optOutAttempts[e.id]?.last else { return false }
            return last.date >= passStart
        }
        let toRun = directory.filter { (runnable?.contains($0.domain) ?? true) && !triedThisPass($0) }.map(resolved)
        let alreadyDone = dryRun ? 0 : directory.filter { triedThisPass($0) && AutoOptOut.standIn(resolved($0)).optOutForm != nil }.count
        autoCarriedOn = alreadyDone > 0
        if !dryRun, autoBusy == "optout" {
            let total = alreadyDone + toRun.filter { AutoOptOut.standIn($0).optOutForm != nil }.count
            autoProgress = (alreadyDone, total)
            continuedRun?.report(done: alreadyDone, total: total)
        }
        let saveEvidence: @Sendable (DirectoryEntry, Data) -> Void = { [evidence, personID = original.id] entry, shot in
            try? evidence.save(shot, person: personID, site: entry.id)
            Self.exportForReview(entry.domain, shot)
        }
        var results = await engine.run(entries: toRun.filter { automatic.contains($0.domain) } + toRun.filter { !automatic.contains($0.domain) }, person: person, progress: household.progress(for: person.id), now: now, dryRun: dryRun, holds: holds(for: person, now: now),
                                   progressCallback: { done, total in Task { @MainActor in
                                       guard self.autoBusy != nil else { return }
                                       self.autoProgress = (alreadyDone + done, alreadyDone + total); self.continuedRun?.report(done: alreadyDone + done, total: alreadyDone + total) } },
                                   evidence: saveEvidence,
                                   period: everySite ? nil : runPeriod(now: now),
                                   onResult: { [weak self] entry, result, said in await self?.recordAutoResult(entry, result, pageSaid: said, for: person.id, dryRun: dryRun) },
                                   shouldStop: { [weak self] in await self?.shouldStopRun ?? true })
        let expected = toRun.filter { AutoOptOut.standIn($0).optOutForm != nil }.count
        interrupted = !dryRun && results.count < expected
        if interrupted { runCutOff = true }
        NSLog("OptOutRun: %d of %d sites have a result%@", results.count, expected, interrupted ? " (cut off; the rest waits)" : "")
        func runFollowUp(_ entries: [DirectoryEntry], now: Date, period: RunPeriod?) async -> [(DirectoryEntry, AutoOptOutResult)] {
            healSteps(more: entries.count)
            return await engine.run(entries: entries, person: person, progress: household.progress(for: person.id), now: now, dryRun: false,
                                    progressCallback: { _, _ in Task { @MainActor in self.healSteps(done: 1) } }, evidence: saveEvidence, period: period,
                                    onResult: { [weak self] entry, result, said in await self?.recordAutoResult(entry, result, pageSaid: said, for: person.id, dryRun: false) },
                                    shouldStop: { [weak self] in await self?.shouldStopRun ?? true })
        }
        if !dryRun, !shouldStopRun {
            let gone = results.filter { if case .failed(let why) = $0.1 { return why == FormRun.pageGone } else { return false } }.prefix(10)
            var retry: [DirectoryEntry] = []
            healSteps(more: gone.count)
            for (entry, _) in gone {
                if shouldStopRun { break }
                if let original = sites[id: entry.id], await healLink(for: original, inspector: inspector, deadline: Date().addingTimeInterval(AutoOptOut.siteLimit)) != nil { retry.append(resolved(original)) }
                healSteps(done: 1)
            }
            if !retry.isEmpty, !shouldStopRun {
                for (entry, result) in await runFollowUp(retry, now: now, period: runPeriod(now: now)) {
                    if let i = results.firstIndex(where: { $0.0.id == entry.id }) { results[i] = (entry, result) }
                }
            }
        }
        // Catch sites that became eligible mid-run (e.g. expired hold or healed link) before finishing.
        if !dryRun, !interrupted, automaticOnly, !pinned, !shouldStopRun {
            let had = Set(results.map(\.0.domain))
            let now = Date()
            let due = willTry(remainingDomains(of: runDomains(for: original, kind: kind, now: now), for: original, now: now), for: original, everySite: everySite, now: now)
            let more = directory.filter { due.contains($0.domain) && !had.contains($0.domain) && !triedThisPass($0) }.map(resolved)
                .filter { AutoOptOut.standIn($0).optOutForm != nil }
            if !more.isEmpty {
                NSLog("OptOutRun: %d sites came into the run while it went", more.count)
                let late = await runFollowUp(more, now: now, period: everySite ? nil : runPeriod(now: now))
                results += late
                if late.count < more.count { interrupted = true; runCutOff = true }
            }
        }
        NSLog("OptOutRun: run returned %d results, interrupted=%d", results.count, interrupted ? 1 : 0)
        optOutRun[person.id] = results.map { AutoOptOutRow(id: $0.0.id, domain: $0.0.domain, result: $0.1) }
        Self.exportResults(results.map { ($0.0.domain, $0.1.label) })
        if !dryRun, !interrupted {
            for (_, result) in results {
                switch result {
                case .submitted, .challenged, .needsYou, .needsData, .rejected, .failed, .emailed: break
                default: skippedReasons[result.label, default: 0] += 1
                }
            }
            let report = RunReport(person: original.displayName, rows: optOutRun[person.id] ?? [], personID: original.id, skipped: skippedReasons)
            household.updateAuto {
                $0.lastOptOut = now
                $0.lastAttempted = report.attempted; $0.lastSent = report.sent; $0.lastNeedYou = report.needYou.count
            }
            if report.attempted > 0 || report.skippedCount > 0 { runReport = report }
        }
        save()
        refreshReminders()
        if !dryRun, !interrupted { platform.notifyOptOut(sent: results.filter { $0.1.wentOut }.count,
                                                  needYou: results.filter { if case .needsYou = $0.1 { return true } else { return false } }.count) }
    }

    #if DEBUG
    func seedHistoryForTesting(attempts: Int = 10, skipping: (DirectoryEntry) -> Bool = { _ in false }, now: Date = Date()) {
        let said = String(repeating: "Thank you, your request has been received and will be processed. ", count: 6)
        let start = now.addingTimeInterval(-200 * 86_400)
        let sites = directory.filter { !skipping($0) }
        household.mutateProgress(for: selectedID) { p in
            for (i, e) in sites.enumerated() {
                for k in 0..<attempts {
                    p.recordOptOutAttempt(OptOutAttempt(date: start.addingTimeInterval(Double(k * 86_400 + i)), outcome: k % 3 == 0 ? "submitted" : "failed",
                                                        detail: k % 3 == 0 ? nil : "no success message was shown", pageSaid: said), site: e.id)
                }
            }
        }
        var log = RunLog()
        for i in 0..<RunLog.kept { log.add(RunLogEntry(date: start.addingTimeInterval(Double(i)), event: RunLog.Event.site.rawValue, site: sites[i % max(1, sites.count)].domain,
                                                       detail: "failed(\"the site stopped answering\"); given up while waiting for the page", appActive: true, awayFor: nil)) }
        runLog = log; runLogLoaded = true
        try? runLogStore.save(log)
        save()
    }

    func resetProgressForTesting() { household.mutateProgress(for: selectedID) { $0.optOutAttempts = [:] } }
    func setRunStartedForTesting(_ date: Date) { household.updateAuto { $0.runStarted = date } }
    func updateAutoForTesting(_ change: (inout AutoSettings) -> Void) { household.updateAuto(change) }
    func startPeriodForTesting() { household.updateAuto { $0.periodAnchor = Date().addingTimeInterval(-86_400) } }
    func setLastFullRunForTesting(_ date: Date) { household.updateAuto { $0.lastFullRun = date } }
    func recordSiteCheckForTesting(_ result: CheckResult, site: DirectoryEntry) { household.mutateProgress(for: selectedID) { $0.recordSiteCheck(result, site: site.id, source: .selfReported) } }
    func recordAttemptForTesting(_ attempt: OptOutAttempt, site: String) { household.mutateProgress(for: selectedID) { $0.recordOptOutAttempt(attempt, site: site) } }
    #endif

    // MARK: Today's goals

    private static let batchDayKey = "daily.day", batchCountKey = "daily.batches", themesKey = "daily.themes"

    var dailyBatches: Int {
        get { defaults.string(forKey: Self.batchDayKey) == Self.dayString(Date()) ? max(1, defaults.integer(forKey: Self.batchCountKey)) : 1 }
        set { objectWillChange.send(); startTodayIfNeeded(); defaults.set(max(1, newValue), forKey: Self.batchCountKey) }
    }

    // Reset all daily keys together on day rollover so stale counts/themes never bleed into today.
    private func startTodayIfNeeded() {
        let today = Self.dayString(Date())
        guard defaults.string(forKey: Self.batchDayKey) != today else { return }
        defaults.set(today, forKey: Self.batchDayKey)
        defaults.set(1, forKey: Self.batchCountKey)
        defaults.set([String](), forKey: Self.themesKey)
    }

    var dailyThemes: [String] {
        get { defaults.string(forKey: Self.batchDayKey) == Self.dayString(Date()) ? (defaults.stringArray(forKey: Self.themesKey) ?? []) : [] }
        set { objectWillChange.send(); startTodayIfNeeded(); defaults.set(newValue, forKey: Self.themesKey) }
    }

    func chooseFirstKind(_ id: String) {
        var t = dailyGoals.themes; if t.isEmpty || dailyGoals.verifyDone == 0 { t = [id] } else { t[0] = id }
        dailyThemes = t; dailyBatches = t.count
    }

    func addBatch(kind id: String) {
        var t = dailyGoals.themes; t.append(id)
        dailyThemes = t; dailyBatches = t.count
    }

    var remainingKinds: [(kind: String, count: Int)] {
        DailyGoals.remainingByKind(queue: semiQueue, entries: directory, attempts: progress.optOutAttempts, parked: progress.parkedSites().union(progress.notListedSites()))
    }

    // MARK: Daily summary

    private static let summaryDayKey = "summary.day"
    var activitySummary: ActivitySummary { ActivitySummary.build(entries: directory, attempts: progress.optOutAttempts) }
    var shouldShowDailySummary: Bool { defaults.string(forKey: Self.summaryDayKey) != Self.dayString(Date()) && !activitySummary.isEmpty }
    var needsKindChoice: Bool { dailyThemes.isEmpty && dailyGoals.verifyDone == 0 && !dailyGoals.verify.isEmpty }

    // MARK: Email follow-ups and pasted links

    private func followUpEntries(_ items: [(id: String, since: Date)]) -> [(entry: DirectoryEntry, since: Date)] {
        let byID = sites.byID
        return items.compactMap { p in byID[p.id].map { ($0, p.since) } }
    }

    var pendingFollowUps: [(entry: DirectoryEntry, since: Date)] { followUpEntries(FollowUps.pending(progress.optOutAttempts)) }

    private func recordFollowUp(_ entryID: String, outcome: String) {
        household.mutateProgress(for: selectedID) { p in
            p.recordOptOutAttempt(OptOutAttempt(date: FollowUps.nextDate(p.optOutAttempts[entryID] ?? []), outcome: outcome, source: OptOutAttempt.followUp), site: entryID)
        }
        save()
    }
    func markFollowUpDone(_ entryID: String) { recordFollowUp(entryID, outcome: "email_done") }
    func addFollowUpStep(_ entryID: String) { recordFollowUp(entryID, outcome: "submitted_email") }
    func followUpStepsDone(_ entryID: String) -> Int { FollowUps.stepsDone(progress.optOutAttempts[entryID] ?? []) }

    func completeFromLink(_ entryID: String, moreEmail: Bool = false) {
        guard let entry = sites[id: entryID], let me = selectedPerson else { markFollowUpDone(entryID); if moreEmail { addFollowUpStep(entryID) }; return }
        if pendingFollowUps.contains(where: { $0.entry.id == entryID }) { markFollowUpDone(entryID); if moreEmail { addFollowUpStep(entryID) } }
        else { recordAssisted(entry, .submitted(awaitingEmail: moreEmail), for: me) }
    }

    func checkLink(_ url: URL) -> LinkCheck { LinkCheck.check(url, entries: directory, attempts: progress.optOutAttempts) }
    func linkState(for entry: DirectoryEntry) -> LinkCheck { LinkCheck.state(of: entry, attempts: progress.optOutAttempts) }

    private static let linkTourKey = "linkfiller.toured", mailAppKey = "mail.app", gpcKey = "gpc.setup.done", autoSubmitKey = "autosubmit.default"
    private static let guidedIntroKey = "guided.intro.seen", emailLinksKey = "emaillinks.explained", followUpKey = "followup.explained"

    var shouldTourLinkFiller: Bool { !defaults.bool(forKey: Self.linkTourKey) }
    func markLinkFillerToured() { defaults.set(true, forKey: Self.linkTourKey) }

    var mailApp: MailApp { _ = regionTick; return defaults.string(forKey: Self.mailAppKey).flatMap(MailApp.init(rawValue:)) ?? .mail }
    func setMailApp(_ app: MailApp) { defaults.set(app.rawValue, forKey: Self.mailAppKey); regionTick += 1 }
    var installedMailApps: [MailApp] {
        MailApp.allCases.filter { app in
            if app == .mail || app == .other { return true }
            return app.probeScheme.flatMap { URL(string: $0 + "://") }.map(platform.canOpen) ?? false
        }
    }
    var composesInApp: Bool { mailApp == .mail && platform.canComposeMail }

    var autoSubmitDefault: Bool { _ = regionTick; return defaults.object(forKey: Self.autoSubmitKey) as? Bool ?? true }
    func setAutoSubmitDefault(_ on: Bool) { defaults.set(on, forKey: Self.autoSubmitKey); regionTick += 1 }
    @Published var autoSubmitSession: Bool?
    var autoSubmit: Bool { autoSubmitSession ?? autoSubmitDefault }

    var gpcSetupDone: Bool { _ = regionTick; return defaults.bool(forKey: Self.gpcKey) }
    func setGPCSetupDone(_ on: Bool) { defaults.set(on, forKey: Self.gpcKey); regionTick += 1 }

    var guidedIntroSeen: Bool {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if args.contains("-uitest-reset") { return !args.contains("-show-guided-intro") }
        #endif
        return defaults.bool(forKey: Self.guidedIntroKey)
    }
    func markGuidedIntroSeen() { defaults.set(true, forKey: Self.guidedIntroKey) }

    var shouldExplainEmailLinks: Bool { !defaults.bool(forKey: Self.emailLinksKey) }
    func markEmailLinksExplained() { defaults.set(true, forKey: Self.emailLinksKey) }
    @Published var requestedTab: Int?

    var shouldExplainFollowUp: Bool { !defaults.bool(forKey: Self.followUpKey) && activitySummary.sites > 0 }
    func markFollowUpExplained() { defaults.set(true, forKey: Self.followUpKey) }

    var overdueFollowUps: [(entry: DirectoryEntry, since: Date)] { followUpEntries(FollowUps.overdue(progress.optOutAttempts)) }
    var overdueFollowUpCount: Int { FollowUps.overdue(progress.optOutAttempts).count }
    func markDailySummaryShown() { defaults.set(Self.dayString(Date()), forKey: Self.summaryDayKey) }

    private static func dayString(_ d: Date) -> String { let c = Calendar.current.dateComponents([.year, .month, .day], from: d); return "\(c.year ?? 0)-\(c.month ?? 0)-\(c.day ?? 0)" }

    var dailyGoals: DailyGoals {
        let queue = semiQueue, attempts = progress.optOutAttempts, parked = progress.parkedSites().union(progress.notListedSites())
        let first = DailyGoals.build(queue: queue, entries: directory, attempts: attempts, batches: 1, chosen: Array(dailyThemes.prefix(1)), parked: parked)
        if first.verifyDone == 0 { return first }
        return DailyGoals.build(queue: queue, entries: directory, attempts: attempts, batches: dailyBatches, chosen: dailyThemes, parked: parked)
    }

    var verifyRemaining: Int {
        let queued = Set(semiQueue), parked = progress.parkedSites().union(progress.notListedSites()), ids = Set(sites.entries(domains: queued).filter { !parked.contains($0.id) }.map(\.id))
        let byID = sites.byID; return ids.filter { !(byID[$0]?.isHandled(progress) ?? false) }.count
    }

    // MARK: Opt-out emails

    func wasEmailed(_ entryID: String) -> Bool {
        progress.optOutAttempts[entryID]?.contains { $0.outcome == "emailed" && Date().timeIntervalSince($0.date) < AutoOptOut.defaultMinInterval * 4 } ?? false
    }

    private(set) var emailAdID: String?

    func emailBody(for batch: EmailBatch) -> String {
        guard let p = selectedPerson else { return "" }
        return batch.body(for: EmailIdentity(person: p, formEmail: formEmail), details: emailDetails(for: batch), advertisingID: emailAdID)
    }

    func emailDetails(for batch: EmailBatch) -> EmailDetails? {
        guard batch.entryIDs.count == 1, let entry = sites[id: batch.entryIDs[0]] else { return nil }
        return EmailDetails.needs(for: entry)
    }

    func needsAdIDExplained(for batch: EmailBatch) -> Bool { emailDetails(for: batch)?.advertisingID == true && platform.advertisingIDNotYetAsked }
    func skipAdID() { emailAdID = nil }

    func loadAdID(for batch: EmailBatch) async {
        emailAdID = nil
        guard emailDetails(for: batch)?.advertisingID == true else { return }
        emailAdID = await platform.currentAdvertisingID()
    }

    func recipients(for batch: EmailBatch) -> (to: [String], bcc: [String]) {
        batch.addresses.count == 1 ? (batch.addresses, [formEmail].compactMap { $0 }) : ([formEmail].compactMap { $0 }, batch.addresses)
    }

    func composeURL(for batch: EmailBatch, app: MailApp) -> URL? {
        let r = recipients(for: batch)
        return app.composeURL(to: r.to.joined(separator: ","), bcc: r.bcc, subject: batch.subject, body: emailBody(for: batch))
    }

    func markEmailed(_ batch: EmailBatch) {
        household.mutateProgress(for: selectedID) { p in
            for id in batch.entryIDs { p.recordOptOutAttempt(OptOutAttempt(date: Date(), outcome: "emailed", detail: batch.address), site: id) }
        }
        save()
    }

    // MARK: Reviewing a run

    struct ReviewItem: Identifiable, Equatable {
        let id: String, domain: String, outcome: String
        let detail: String?
        let date: Date
        let hasScreenshot: Bool
        var pageSaid: String? = nil
        var worked: Bool { OptOutAttempt(date: date, outcome: outcome, detail: detail).wasSubmitted }
        var label: String {
            if outcome == "failed", detail == AutoOptOut.sentUnconfirmed { return Loc.t("Sent; the site did not show a confirmation") }
            switch outcome {
            case "submitted": return Loc.t("Sent")
            case "submitted_email": return Loc.t("Sent; confirm the email they sent you")
            case "challenged" where AutoOptOut.isHumanCheck(outcome: outcome, detail: detail): return AppModel.humanCheckLine(detail)
            case "challenged": return Loc.f("Stopped: %@", detail ?? "")
            case "rejected": return Loc.f("The site refused: %@", detail ?? "")
            default: return Loc.f("No confirmation: %@", detail ?? "")
            }
        }
    }

    func reviewItems(for person: Person) -> [ReviewItem] {
        guard let lastRun = household.autoSettings.lastOptOut else { return [] }
        let attempts = household.progress(for: person.id).optOutAttempts
        let byID = sites.byID.mapValues(\.domain)
        let items: [ReviewItem] = attempts.compactMap { id, list in
            guard let last = list.last, abs(last.date.timeIntervalSince(lastRun)) < 3600, let domain = byID[id] else { return nil }
            return ReviewItem(id: id, domain: domain, outcome: last.outcome, detail: last.detail, date: last.date,
                              hasScreenshot: evidence.exists(person: person.id, site: id), pageSaid: last.pageSaid)
        }
        return items.sorted { ($0.worked ? 1 : 0, $0.domain) < ($1.worked ? 1 : 0, $1.domain) }
    }

    func reviewItem(entryID id: String, for person: Person) -> ReviewItem? {
        guard let last = household.progress(for: person.id).optOutAttempts[id]?.filter({ $0.outcome != "emailed" }).max(by: { $0.date < $1.date }),
              let domain = sites[id: id]?.domain else { return nil }
        return ReviewItem(id: id, domain: domain, outcome: last.outcome, detail: last.detail, date: last.date, hasScreenshot: evidence.exists(person: person.id, site: id),
                          pageSaid: last.pageSaid)
    }

    func screenshot(for item: ReviewItem, person: Person) -> Data? { evidence.load(person: person.id, site: item.id) }

    func markLooksWrong(_ item: ReviewItem, for person: Person) {
        household.mutateProgress(for: person.id) { p in
            p.optOutAttempts[item.id, default: []].removeAll { $0.wasSubmitted && abs($0.date.timeIntervalSince(item.date)) < 1 }
            p.recordOptOutAttempt(OptOutAttempt(date: item.date.addingTimeInterval(1), outcome: "failed", detail: "you said the confirmation did not look right", source: OptOutAttempt.byPerson), site: item.id)
        }
        save()
    }

    func runAutomaticNow() {
        requireProfile { [self] in
            guard autoBusy == nil, let person = selectedPerson else { return }
            Task { await runAutoOptOut(for: person) }
        }
    }

    func remainingDomains(of domains: Set<String>, for person: Person, now: Date = Date()) -> Set<String> {
        Set(AutoOptOut.notSent(in: runPeriod(now: now), directory.filter { domains.contains($0.domain) }, progress: household.progress(for: person.id)).map(\.domain))
    }

    func runDomains(for original: Person, kind: RunKind, now: Date = Date()) -> Set<String> {
        let progress = household.progress(for: original.id)
        let neverTried = Set(directory.filter { (progress.optOutAttempts[$0.id] ?? []).isEmpty }.map(\.domain))
        return backgroundDomains(for: original, kind: kind, now: now).union(backgroundDomains(for: original, kind: .full, now: now).intersection(neverTried))
    }

    func runNowCount(for person: Person, now: Date = Date()) -> Int {
        willTry(remainingDomains(of: runDomains(for: person, kind: autoSettings.nextRunKind(now: now), now: now), for: person, now: now), for: person, now: now).count
    }

    var runStoppedByPerson: Bool { autoSettings.stoppedByPerson == true }

    func skipReason(_ entry: DirectoryEntry, for original: Person, everySite: Bool = false, holds: [String: PlatformHold]? = nil, now: Date = Date()) -> String? {
        Self.skipReason(AutoOptOut.standIn(resolved(entry)), plans: fillPlans(for: original), progress: household.progress(for: original.id), everySite: everySite,
                        hold: (holds ?? self.holds(for: original, now: now))[entry.id], period: runPeriod(now: now), now: now)
    }

    nonisolated static func skipReason(_ e: DirectoryEntry, plans: FillPlans, progress: OptOutKitCore.Progress, everySite: Bool, hold: PlatformHold?, period: RunPeriod?, now: Date) -> String? {
        skipResult(e, plans: plans, progress: progress, everySite: everySite, hold: hold, period: period, now: now)?.label
    }

    nonisolated static func skipResult(_ e: DirectoryEntry, plans: FillPlans, progress: OptOutKitCore.Progress, everySite: Bool, hold: PlatformHold?, period: RunPeriod?, now: Date) -> AutoOptOutResult? {
        AutoOptOut.precheck(entry: e, person: plans.person, progress: progress, now: now,
                            minInterval: everySite ? AutoOptOut.retestMinInterval : AutoOptOut.defaultMinInterval,
                            hold: hold, period: everySite ? nil : period, plans: plans).result
    }

    func willTry(_ domains: Set<String>, for original: Person, everySite: Bool = false, now: Date = Date()) -> Set<String> {
        let held = holds(for: original, now: now), plans = fillPlans(for: original), progress = household.progress(for: original.id), period = runPeriod(now: now)
        return Set(directory.filter { domains.contains($0.domain) }.filter {
            Self.skipReason(AutoOptOut.standIn(resolved($0)), plans: plans, progress: progress, everySite: everySite, hold: held[$0.id], period: period, now: now) == nil
        }.map(\.domain))
    }

    var waitingForFirstPass: Bool { autoSettings.firstPassPending && (selectedPerson.map(isReady) ?? false) }
    var platformStep: PlanTask? { plan.flatMap(\.tasks).first { t in if case .platform = t.kind { return !isDone(t) } else { return false } } }
    var firstPassWaitsForPlatform: Bool { autoSettings.firstPassPending && platformStep != nil }

    func runFullRetestNow(submitter: FormSubmitter? = nil) {
        requireProfile { [self] in
            guard autoBusy == nil, let person = selectedPerson else { return }
            household.updateAuto { $0.startFullRetest() }
            save()
            Task { await runAutoOptOut(for: person, everySite: true, submitter: submitter) }
        }
    }

    func assistedItems(for original: Person, now: Date = Date()) -> [AssistedRunner.Item] {
        guard isReady(original) else { return [] }
        let person = formPerson(original), progress = household.progress(for: person.id), holdMap = holds(for: original, now: now)
        return directory.filter(Self.inTestScope).map(resolved).compactMap { entry -> AssistedRunner.Item? in
            guard let form = entry.optOutForm else { return nil }
            let pre = AutoOptOut.precheck(entry: entry, person: person, progress: progress, now: now, hold: holdMap[entry.id])
            if case .needsYou? = pre.result, let plan = pre.plan, FormFiller.needsListing(form), let search = entry.listingSearchURL(for: person) {
                return AssistedRunner.Item(entry: entry, form: form, plan: plan, searchURL: search)
            }
            guard pre.result == nil, let plan = pre.plan else { return nil }
            return AssistedRunner.Item(entry: entry, form: form, plan: plan)
        }
    }

    nonisolated static func inTestScope(_ entry: DirectoryEntry) -> Bool {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "-only-domains"), args.indices.contains(i + 1) { return args[i + 1].split(separator: ",").contains { $0 == entry.domain } }
        #endif
        return true
    }

    func makeAssistedDriver() -> AssistedDriver {
        platform.makeAssistedDriver(person: selectedPerson.map(formPerson), termsPolicy: makeTermsPolicy())
    }

    func verifyItems(domains: [String], for original: Person) -> [AssistedRunner.Item] {
        guard isReady(original) else { return [] }
        let set = Set(domains), person = formPerson(original), progress = household.progress(for: person.id), now = Date()
        return directory.map(resolved).compactMap { entry -> AssistedRunner.Item? in
            guard set.contains(entry.domain),
                  progress.optOutAttempts[entry.id]?.contains(where: { $0.wasSubmitted && now.timeIntervalSince($0.date) < AutoOptOut.defaultMinInterval }) != true else { return nil }
            if entry.optOutForm == nil, entry.liveForm?.found != true, entry.contactEmail != nil {
                let page = entry.optOutURL ?? URL(string: "https://\(entry.domain)/")!
                var item = AssistedRunner.Item(entry: entry, form: OptOutForm(page: page, method: "post", action: nil, fields: [], hops: 0), plan: FillPlan(values: [], verdict: .ready))
                item.emailOnly = true
                return item
            }
            guard let form = entry.optOutForm ?? (entry.liveForm?.page.flatMap(URL.init(string:)) ?? entry.optOutURL).map({ OptOutForm(page: $0, method: "post", action: nil, fields: [], hops: 1) }) else { return nil }
            var shown = form, fallback: OptOutForm?
            if let local = Regions.localizedPage(for: entry, language: Loc.language, country: ownerCountry), local != form.page {
                fallback = form
                shown = OptOutForm(page: local, method: form.method, action: nil, fields: [], hops: form.hops)
            }
            let plan = AutoOptOut.precheck(entry: entry, person: person, progress: progress, now: now).plan ?? FillPlan(values: [], verdict: .ready)
            let search = FormFiller.needsListing(form) ? entry.listingSearchURL(for: person) : nil
            return AssistedRunner.Item(entry: entry, form: shown, plan: plan, fallbackForm: fallback, searchURL: search)
        }
    }

    func reportIssue(_ kind: IssueKind, site: String) {
        household.mutateProgress(for: selectedID) { $0.reportIssue(kind, site: site); $0.skipSite(site, reason: .notWorking) }
        save()
    }

    func markSiteDone(_ site: String) {
        household.mutateProgress(for: selectedID) { $0.recordOptOutAttempt(OptOutAttempt(date: Date(), outcome: "submitted", detail: AppModel.markedByHand, source: OptOutAttempt.byPerson), site: site) }
        save()
    }
    func unmarkSiteDone(_ site: String) {
        household.mutateProgress(for: selectedID) { $0.optOutAttempts[site]?.removeAll { $0.detail == AppModel.markedByHand } }
        save()
    }
    static let markedByHand = "marked done by you"
    func wasMarkedByHand(_ site: String) -> Bool { progress.optOutAttempts[site]?.last?.detail == AppModel.markedByHand }

    // MARK: Skipped sites

    func skipSite(_ site: String, forever: Bool = false) {
        household.mutateProgress(for: selectedID) { $0.skipSite(site, reason: .skipped, forever: forever) }
        save()
    }
    func skipCount(_ site: String) -> Int { progress.skipCount(site) }
    func isSkippedForever(_ site: String) -> Bool { progress.isSkippedForever(site) }
    func bringBack(_ site: String) {
        household.mutateProgress(for: selectedID) { $0.unskip(site) }
        save()
    }

    var skippedSites: [(entry: DirectoryEntry, skip: SiteSkip, returns: Date?, forever: Bool)] {
        let byID = sites.byID, p = progress
        return p.skippedSites().compactMap { id in
            guard let e = byID[id], let skip = p.lastSkip(id) else { return nil }
            return (e, skip, p.skipReturns(id), p.isSkippedForever(id))
        }.sorted { $0.skip.date > $1.skip.date }
    }
    var skippedDueCount: Int { progress.skippedDue().count }
    func activeIssue(for site: String) -> SiteIssue? { progress.activeIssue(for: site) }

    // MARK: Healing moved links

    func resolved(_ entry: DirectoryEntry) -> DirectoryEntry {
        var e = entry
        if let healed = household.healedLink(for: entry.id) { e.optOutForm = healed.form; e.optOutURL = healed.form.page }
        if let site = Regions.regionalSite(for: entry, country: ownerCountry), let page = (site.privacyPage ?? site.url) as String?, URL(string: page) != nil {
            e.optOutForm = nil; e.optOutURL = URL(string: page)
            e.liveForm = LiveFormCheck(checked: e.liveForm?.checked ?? "", found: site.hasForm ?? false, page: page, blockers: [])
            e.runCheck = nil
        }
        return e
    }

    func healedLink(for siteID: String) -> HealedLink? { household.healedLink(for: siteID) }

    func effectiveURL(for entry: DirectoryEntry) -> URL? {
        household.healedLink(for: entry.id)?.form.page ?? Regions.localizedPage(for: entry, language: Loc.language, country: ownerCountry) ?? entry.optOutForm?.page ?? entry.optOutURL
    }
    func effectiveURL(for broker: Broker) -> URL? { household.healedLink(for: broker.id)?.form.page ?? broker.steps.compactMap(\.open).first }
    func makeInspector() -> PageInspector { platform.makeInspector() }

    @discardableResult
    func healLink(siteID: String, domain: String, inspector: PageInspector? = nil, deadline: Date? = nil) async -> HealedLink? {
        guard let home = URL(string: "https://\(domain)/") else { return nil }
        let result = await OptOutLinkFinder(inspector: inspector ?? makeInspector()).find(from: home, deadline: deadline)
        guard let form = result.form else { return nil }
        let link = HealedLink(siteID: siteID, form: form)
        household.saveHealedLink(link)
        save()
        return link
    }

    func healLink(for entry: DirectoryEntry, inspector: PageInspector? = nil, deadline: Date? = nil) async -> HealedLink? {
        await healLink(siteID: entry.id, domain: entry.domain, inspector: inspector, deadline: deadline)
    }

    func healLink(for broker: Broker, inspector: PageInspector? = nil) async -> HealedLink? {
        guard let host = broker.steps.compactMap(\.open).first?.host else { return nil }
        return await healLink(siteID: broker.id, domain: host.hasPrefix("www.") ? String(host.dropFirst(4)) : host, inspector: inspector)
    }

    func forgetHealedLink(_ siteID: String) { household.forgetHealedLink(siteID); save() }

    #if DEBUG
    var guidedPageMakerOverride: GuidedPageMaker?
    #endif

    func makeGuidedPageMaker() -> GuidedPageMaker {
        #if DEBUG
        if let override = guidedPageMakerOverride { return override }
        #endif
        return platform.makeGuidedPageMaker()
    }

    func guidedRunner(for broker: Broker) -> GuidedRunner? {
        guard let selected = selectedPerson, isReady(selected) else { return nil }
        let person = formPerson(selected)
        if let listing = listingRunner(for: broker, person: person) { return listing }
        var plan = GuidedPlanner.plan(for: broker)
        if let healed = household.healedLink(for: broker.id), let first = plan.steps.firstIndex(where: { if case .openPage = $0.action { return true } else { return false } }) {
            plan.steps[first].action = .openPage(healed.form.page)
        }
        let done = (0..<broker.steps.count).first { !progress.isStepDone(broker.id, $0) } ?? 0
        return GuidedRunner(plan: plan, resumeAt: done, person: person, page: makeGuidedPageMaker().make(),
                            onStepCompleted: { [weak self] i in self?.complete(broker, step: i) },
                            onIssue: { [weak self] kind in self?.reportIssue(kind, site: broker.id) },
                            healer: { [weak self] in await self?.healLink(for: broker)?.form.page })
    }

    private func listingRunner(for broker: Broker, person: Person) -> GuidedRunner? {
        guard let entry = Directory.entry(for: broker, in: directory).map(resolved), let form = entry.optOutForm,
              FormFiller.needsListing(form), let search = entry.listingSearchURL(for: person) else { return nil }
        let plan = GuidedPlanner.listingPlan(for: entry, search: search)
        let values = FormFiller.plan(for: form, signals: entry.signals, person: person).values
        let emailStep = broker.steps.firstIndex { $0.waitForEmail != nil } ?? broker.steps.count
        return GuidedRunner(plan: plan, person: person, fillValues: values, page: makeGuidedPageMaker().make(),
                            onStepCompleted: { [weak self] i in
                                guard let self else { return }
                                if plan.steps.indices.contains(i), case .send = plan.steps[i].action { for k in 0..<emailStep { self.complete(broker, step: k) } }
                                else if i >= plan.steps.count { for k in emailStep..<broker.steps.count { self.complete(broker, step: k) } }
                            },
                            onSent: { [weak self] result in self?.recordAssisted(entry, result, for: person) },
                            onIssue: { [weak self] kind in self?.reportIssue(kind, site: broker.id) },
                            healer: { [weak self] in await self?.healLink(for: broker)?.form.page })
    }

    func guidedRunner(for original: DirectoryEntry) -> GuidedRunner? {
        guard let selected = selectedPerson, isReady(selected) else { return nil }
        let person = formPerson(selected), entry = resolved(original)
        let plan: GuidedPlan
        if let form = entry.optOutForm, FormFiller.needsListing(form), let search = entry.listingSearchURL(for: person) {
            plan = GuidedPlanner.listingPlan(for: entry, search: search)
        } else {
            plan = GuidedPlanner.plan(for: entry)
        }
        let values = entry.optOutForm.map { FormFiller.plan(for: $0, signals: entry.signals, person: person).values } ?? []
        return GuidedRunner(plan: plan, person: person, fillValues: values, page: makeGuidedPageMaker().make(),
                            onSent: { [weak self] result in self?.recordAssisted(entry, result, for: person) },
                            onIssue: { [weak self] kind in self?.reportIssue(kind, site: entry.id) },
                            healer: { [weak self] in await self?.healLink(for: original)?.form.page })
    }

    func recordAssisted(_ entry: DirectoryEntry, _ result: AutoOptOutResult, for person: Person) {
        household.mutateProgress(for: person.id) { p in
            if var attempt = AutoOptOut.attempt(for: result, now: Date()) { attempt.source = OptOutAttempt.byPerson; p.recordOptOutAttempt(attempt, site: entry.id) }
            if case .needsYou(let why) = result, why == AssistedRunner.unloadable || why == AssistedRunner.noForm { p.skipSite(entry.id, reason: .skipped) }
        }
        recordRunRow(entry, result, for: person.id)
        save()
        refreshActivityCountsSoon()
    }

    func runDueAutomation(now: Date = Date(), resume: Bool = false) async {
        guard storageProblem == nil, autoBusy == nil, !showProfileGate else { return }
        if household.autoSettings.scanDue(now: now) {
            autoBusy = "scan"
            for person in people where person.canBeSearched() && isReady(person) { await scanExposure(for: person) }
            household.updateAuto { $0.lastScan = now }
            save()
            autoBusy = nil
        }
        if firstPassWaitsForPlatform { NSLog("OptOutRun: the first pass waits for the platform request") }
        else if household.autoSettings.startsByItself(now: now) || (resume && household.autoSettings.resumable) {
            NSLog("OptOutRun: starting a run (carried on=%d)", resume ? 1 : 0)
            beginOptOutRun(total: 0, useContinued: true)
            for person in people where isReady(person) { await runAutoOptOut(for: person) }
            endOptOutRun(interrupted: runCutOff)
        }
        platform.scheduleAutomation(autoSettings)
    }

    // MARK: Terms

    var termsApproval: TermsApproval? { household.termsApproval }
    var consentLog: [ConsentLogEntry] { household.consentLog }
    var termsReviewedCount: Int { termsLibrary?.reviewedCount ?? 0 }
    var termsActive: Bool {
        guard let lib = termsLibrary, lib.reviewedCount > 0, let a = termsApproval else { return false }
        return a.libraryVersion == lib.version
    }

    func approveTerms() {
        guard let lib = termsLibrary, lib.reviewedCount > 0 else { return }
        household.approveTerms(libraryVersion: lib.version); save()
    }
    func revokeTerms() { household.revokeTermsApproval(); save() }

    var termsNeedAnswer: Bool {
        guard let lib = termsLibrary, lib.reviewedCount > 0 else { return false }
        if let a = termsApproval { return a.libraryVersion != lib.version }
        return household.termsDeclinedVersion.map { $0 != lib.version } ?? false
    }

    func declineTerms() {
        guard let lib = termsLibrary else { return }
        household.declineTerms(libraryVersion: lib.version); save()
    }

    func makeTermsPolicy() -> TermsPolicy? {
        guard termsActive, let lib = termsLibrary else { return nil }
        return platform.makeTermsPolicy(library: lib, approval: termsApproval) { [weak self] entry in
            Task { @MainActor in self?.household.logConsent(entry); self?.save() }
        }
    }

    func scanExposure(for person: Person, fetcher: PageFetcher? = nil) async {
        guard scanProgress == nil, person.canBeSearched() else { return }
        scanProgress = (0, ExposureScan.scannable(directory).count)
        defer { scanProgress = nil }
        let fetchers = platform.makeScanFetchers(termsPolicy: makeTermsPolicy())
        let results = await ExposureScan(fetcher: fetcher ?? fetchers.plain, browserFetcher: fetchers.browser).run(directory, for: person) { [weak self] done, total in
            Task { @MainActor in self?.scanProgress = (done, total) }
        }
        exposure[person.id] = results
        household.mutateProgress(for: person.id) { p in
            for r in results where r.outcome.result.isConclusive { p.recordSiteCheck(r.outcome.result, site: r.entry.id, source: .automatic) }
        }
        save()
    }

    func scan(_ broker: Broker, for person: Person, fetcher: PageFetcher = URLSessionFetcher()) async -> CheckOutcome {
        await Rechecker(fetcher: fetcher).check(broker, for: person)
    }

    func runDueChecks(fetcher: PageFetcher = URLSessionFetcher(), now: Date = Date()) async {
        guard storageProblem == nil, !isChecking else { return }
        let due = CheckRunner.due(in: household, brokers: brokers, now: now)
        guard !due.isEmpty else { return }
        isChecking = true
        defer { isChecking = false }
        let outcomes = await CheckRunner(fetcher: fetcher).run(due)
        let events = household.apply(outcomes, now: now)
        save()
        platform.notify(events)
    }

    func reset(_ broker: Broker) { household.mutateProgress(for: selectedID) { $0.reset(broker.id) }; save() }

    @discardableResult
    func addPerson(named name: String, relationship: Relationship = .otherFamily) -> Person? {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        let person = Person(displayName: trimmed, relationship: relationship, names: [NameEntry(kind: .legal, name: trimmed)])
        household.add(person); selectedID = person.id; save()
        return person
    }

    func update(_ person: Person) { household.update(person); save() }

    func remove(_ id: UUID) {
        guard household.people.count > 1 else { return }
        household.remove(id)
        evidence.removeAll(person: id)
        if selectedID == id { selectedID = household.people[0].id }
        save()
    }

    func finishAnnouncements() { defaults.set(Announcements.newestID(catalog), forKey: Self.seenKey); pending = .nothing }
    func showWalkthrough() { pending = .walkthrough }
    var unguidedSites: [DirectoryEntry] { Directory.unguided(directory, brokers: brokers) }
    var sharedEmails: Set<String> { household.sharedEmails }
    func select(_ id: UUID) { if household.people.contains(where: { $0.id == id }) { selectedID = id } }

    func eraseAndStartOver() {
        try? store.erase()
        evidence.removeEverything()
        runLogStore.clear(); runLog = RunLog()
        household = Household()
        household.add(Person(displayName: "Me", relationship: .me))
        selectedID = household.people[0].id
        storageProblem = nil; storageCanErase = false; loadWaitsForUnlock = false
        save()
    }

    func protectedDataAvailable() {
        (defaults as? StoredPreferences)?.reload()
        if loadWaitsForUnlock {
            do {
                let saved = try store.load()
                loadWaitsForUnlock = false
                var loaded = saved ?? Household()
                if loaded.people.isEmpty { loaded.add(Person(displayName: "Me", relationship: .me)) }
                household = loaded; selectedID = loaded.people[0].id; storageProblem = nil
                NSLog("Storage: opened after the unlock")
            } catch where StorageError.isLocked(error) {
                return
            } catch {
                loadWaitsForUnlock = false
                storageProblem = Loc.f("Your saved profiles could not be opened on this device (%@). They are untouched.", error)
                storageCanErase = true
                return
            }
        }
        if saveWaitsForUnlock { saveWaitsForUnlock = false; save() }
        offerToResume()
    }

    #if DEBUG
    var savePendingUnlock: Bool { saveWaitsForUnlock }
    #endif

    private let saveQueue = DispatchQueue(label: "dev.optoutkit.save", qos: .utility)
    func flushSaves() { saveQueue.sync {} }

    private func save() {
        guard storageProblem == nil else { return }
        let snapshot = household, store = store
        let background = BackgroundTaskBox()
        let endTask: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in
                guard background.id != 0 else { return }
                self?.platform.endBackgroundTask(background.id)
                background.id = 0
            }
        }
        background.id = platform.beginBackgroundTask("save-profile", onExpire: endTask)
        saveQueue.async { [weak self] in
            do { try store.save(snapshot) } catch where StorageError.isLocked(error) {
                NSLog("Storage: save waits for the unlock")
                DispatchQueue.main.async { self?.saveWaitsForUnlock = true }
            } catch {
                DispatchQueue.main.async { self?.storageProblem = Loc.f("Could not save: %@", error) }
            }
            endTask()
        }
    }
}

final class BackgroundTaskBox: @unchecked Sendable { var id = 0 }
