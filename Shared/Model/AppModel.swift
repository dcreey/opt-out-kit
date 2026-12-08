import Foundation
import SwiftUI
import OptOutKitCore

/// Features switched off for now. Other people's profiles (family) are hidden until they are ready again.
enum Features { static let otherProfiles = false }

/// Holds the broker queue and everyone the app runs opt-outs for.
/// The household is one encrypted file on the device; the key lives in the Keychain (`AppPlatform.defaultKeys`).
@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var brokers: [Broker] = [] { didSet { planCache = nil } }
    /// Every profiled site, including those with no hand-written flow yet.
    @Published private(set) var directory: [DirectoryEntry] = [] { didSet { planCache = nil; sites = SiteIndex(directory) } }
    /// The sites by id, domain and family, rebuilt when the list changes: how one site is found (`SiteIndex`), never by scanning the list.
    private(set) var sites = SiteIndex([])
    /// The compiled catalog in the bundle; searched directly by `siteSearch` (its full-text index).
    private let catalogURL: URL?
    private var lastSearch: (text: String, ids: [String])?

    /// The sites the catalog's full-text search finds for what the person typed, best first (`Catalog.search`): by name, web address, what the company
    /// is, holds and sells (in any of the app's languages) and its description. The last answer is kept, since the screen asks again on every redraw.
    func siteSearch(_ text: String) -> [String] {
        if let last = lastSearch, last.text == text { return last.ids }
        let ids = catalogURL.flatMap { try? Catalog.search(text, in: $0) } ?? []
        lastSearch = (text, ids)
        return ids
    }
    /// Government and industry services that send one request to many brokers at once (California DROP). See docs/PLATFORMS.md.
    @Published private(set) var platforms: [Platform] = [] { didSet { planCache = nil } }
    /// What each state requires of data brokers and gives its residents, and the counts from the registries we pull.
    @Published private(set) var jurisdictions: [Jurisdiction] = []
    @Published private(set) var registrySummary: RegistrySummary?
    /// Paragraphs of terms text a person has (or has not yet) reviewed. Ships with none reviewed, so nothing is ever accepted
    /// for anyone until a reviewer marks paragraphs and the person turns this on. See docs/TERMS.md.
    @Published private(set) var termsLibrary: TermsLibrary?
    @Published private(set) var household = Household() {
        // Only a change to the people or their progress changes the plan; the email address and settings do not, and rebuilding the plan for
        // every site is what made typing in the email box slow.
        // While a run works, its own results do not rebuild the plan after every site (that took about a second each time, on the main thread, and made
        // the app slow during a run): the plan is rebuilt once when the run ends. A change the person makes (their profile) still rebuilds it at once.
        didSet {
            if oldValue.people != household.people { planCache = nil }
            else if oldValue.progress != household.progress, autoBusy != "optout" { planCache = nil }
        }
    }
    @Published private(set) var selectedID: UUID { didSet { planCache = nil } }
    @Published private var regionTick = 0 { didSet { planCache = nil } }
    @Published var loadError: String?
    /// Set when saved data exists but cannot be opened. Saving is paused so it is never overwritten by accident.
    @Published private(set) var storageProblem: String?
    /// Only when the saved data really could not be opened (not when the phone was just locked, nor when a save failed) is starting over offered.
    @Published private(set) var storageCanErase = false
    /// The saved profiles could not be opened yet because the phone has not been unlocked since it started; they open at the unlock.
    private var loadWaitsForUnlock = false
    /// A save came while the phone kept its files closed; it is written at the unlock. It once paused every later save until the app was restarted.
    private var saveWaitsForUnlock = false
    private var unlockObserver: NSObjectProtocol?

    @Published private(set) var pending: Pending = .nothing
    @Published private(set) var isChecking = false
    /// Last automatic opt-out run per person, in memory. What was actually sent is also saved in each person's progress.
    @Published private(set) var optOutRun: [UUID: [AutoOptOutRow]] = [:]
    @Published private(set) var autoBusy: String? {
        // A run only goes on while the app is in front, so the screen is kept awake for it.
        didSet { platform.setKeepScreenAwake(autoBusy != nil) }
    }
    /// Set when the app is about to be suspended: the run stops after the site it is on, and carries on the next time the app is open.
    /// iOS is about to suspend the app or took its background time back: stop between sites. Cleared when the app comes back in time (a glance away).
    private(set) var autoStopRequested = false
    /// The person tapped Stop. Unlike the flag above, coming back to the app never clears it.
    private(set) var personStopRequested = false
    /// The last run ended before it had worked through every site it set out to do (stopped, suspended, or iOS took the time back). Only a run that
    /// processed every site counts as finished: a stop flag that was cleared again later once made a cut-off run look complete, so the pass was
    /// recorded as done with about 300 sites never reached.
    private var runCutOff = false
    /// What the engine asks between sites.
    var shouldStopRun: Bool { autoStopRequested || personStopRequested }
    private var backgroundTask = 0          // 0: none (`AppPlatform.beginBackgroundTask`)
    /// iOS 26+: the system-sanctioned background run for the current opt-out run (a `ContinuedRun`), when iOS accepted it.
    private var continuedRun: ContinuedRunning?
    private var continuedGranted: Bool { continuedRun?.isGranted ?? false }
    /// While the weekly opt-out is running: how many sites it has been through, of how many.
    @Published private(set) var autoProgress: (done: Int, total: Int)?
    /// The run under way carried on after a pause (Stop, the app suspended or closed): its count includes the sites done before the pause.
    @Published private(set) var autoCarriedOn = false
    /// Set when an opt-out run finishes, so the result is shown right away: all sent, or which sites need the person.
    @Published var runReport: RunReport?
    /// A run stopped before finishing (paused, or cut off when the app was closed) and the app is on screen: ask the person whether to carry on. Never carried on
    /// by itself (decided 2026-11-24).
    @Published var askToResume = false
    /// A VPN was on when the person opened the app: they are told once per opening that it, or its ad and tracker blocking, can stop broker pages from opening.
    /// Not again while the app stays open, and never once they choose "Don't warn me again" (`vpnWarningOffKey`).
    @Published var vpnWarning = false
    static let vpnWarningOffKey = "vpn.warning.off"
    /// The app has been in front since it started: coming back from the background counts as opening it again; a glance at Control Center does not.
    private var openedBefore = false
    /// What happened to the run as it went (`RunLog`), for the run export. Loaded once; written after each entry, off the main thread.
    private(set) var runLog = RunLog()
    /// When the app last left the screen, for the run log ("away for N seconds").
    private var leftScreenAt: Date?
    /// Latest "where am I listed" scan per person. Kept in memory only: it is a snapshot, not a record.
    @Published private(set) var exposure: [UUID: [ScanResult]] = [:]
    @Published private(set) var scanProgress: (done: Int, total: Int)?

    private let store: HouseholdStore
    /// What the phone gives the model (`AppPlatform`): the real one in the app, a headless one in the Mac tests.
    let platform: AppPlatform
    /// Screenshots of what each site showed when an automatic opt-out finished, sealed with the household key.
    let evidence: EvidenceStore
    private let defaults: Preferences
    private let catalog: [Announcement]
    private static let seenKey = "announcement.lastSeen"
    private static let languageKey = "appLanguage"

    /// The languages the app is translated into, each named in itself.
    static let languages: [(code: String, name: String)] = [("en", "English"), ("fr", "Français"), ("es", "Español"), ("de", "Deutsch")]

    /// The language shown. It starts as the device's language when the app has it, else English, and the person can change it.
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

    /// Progress for whoever is selected, so the broker views stay person-agnostic.
    var progress: OptOutKitCore.Progress { household.progress(for: selectedID) }
    var people: [Person] { household.people }
    var selectedPerson: Person? { household.people.first { $0.id == selectedID } }

    nonisolated static func defaultStore() -> HouseholdStore {
        // One SQLite file holds the household, the screenshots and the profile draft (`UserDatabase`). Until build 52 they were separate files there, and the
        // first read moves them in.
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return HouseholdStore(url: dir.appendingPathComponent("exnay.sqlite"), keys: AppPlatformHolder.current.defaultKeys(),
                              legacy: UserDatabase.LegacyFiles(household: dir.appendingPathComponent("household.sealed"), evidence: dir.appendingPathComponent("household.evidence"),
                                                               draft: dir.appendingPathComponent("profile-draft.sealed")))
    }

    /// `catalogURL`: the data the app ships, compiled at build time (`Catalog`, Catalog.sqlite in the bundle); the app reads only that, never YAML or any
    /// other bundled file. `contents` replaces what it holds with data a test builds in memory (a small list of sites, one terms library); nothing is read
    /// from a folder.
    init(store: HouseholdStore = AppModel.defaultStore(),
         catalogURL: URL? = AppCatalog.url,
         contents: Catalog.Contents? = nil,
         defaults: Preferences? = nil,
         catalog: [Announcement] = AnnouncementCatalog.all,
         platform: AppPlatform = AppPlatformHolder.current) {
        self.platform = platform
        self.store = store
        self.catalogURL = catalogURL
        // The preferences are rows of the same database as the household (`StoredPreferences`); what an older build kept in UserDefaults is moved in first.
        // A test hands in its own (a UserDefaults suite, or memory).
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
            // The once-only explainers count as seen too (unless a test asks for them), so a fresh simulator (as in CI) behaves like one that has
            // seen them: on CI the email-links explainer covered the run report and the tests could not reach it.
            for k in ["emaillinks.explained", "followup.explained"] { defaults.set(!args.contains("-uitest-explainers"), forKey: k) }
            // Auto-send is on, as for a new person, unless a test needs a site left for it to send or skip (`-uitest-auto-send-off`; a `-autosubmit.default`
            // argument is not read: preferences are rows of the database). On GitHub's slow runner the first site was filled and sent before the test
            // could open the … menu (2026-12-06).
            if args.contains("-uitest-auto-send-off") { defaults.set(false, forKey: Self.autoSubmitKey) } else { defaults.removeObject(forKey: Self.autoSubmitKey) }
        }
        let initial = Self.initialLanguage(defaults)
        language = initial; L10n.language = initial; Loc.language = initial
        if args.contains("-uitest-reset") {
            try? store.erase()
            evidence.removeEverything()
            RunLogStore(database: store.database, keys: store.keyProvider).clear()
            // UI tests skip the walkthrough unless a test asks for it.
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
        // Everything the app ships, from the compiled catalog: one read-only SQLite file, read in a few hundredths of a second (parsing the YAML here took
        // 0.14 to 0.23 s on a Mac, on this thread, at every launch). Excluded sites are left out by the query itself.
        do {
            if let contents {
                directory = contents.sites.filter { $0.excluded == nil }; brokers = contents.brokers; platforms = contents.platforms
                jurisdictions = contents.jurisdictions; registrySummary = contents.registrySummary; termsLibrary = contents.termsLibrary
            } else {
                guard let catalogURL else { throw CocoaError(.fileNoSuchFile) }
                try Catalog.use(catalogURL)          // the page scripts and the ZIP lookup read through the same catalog
                let c = try Catalog.contents(of: catalogURL)
                directory = c.sites; brokers = c.brokers; platforms = c.platforms; jurisdictions = c.jurisdictions
                registrySummary = c.registrySummary; termsLibrary = c.termsLibrary
            }
        } catch {
            loadError = Loc.f("Could not load the broker registry: %@", error)
        }
        #if DEBUG
        // UI tests: `-uitest-sites N` keeps a representative sample of N sites that have a known form (`SiteSample`: some of every kind of site), so a test of a whole
        // automatic run takes minutes, not an hour. The weekly end-to-end job (.github/workflows/integration.yml) runs the same tests over every site.
        if let i = args.firstIndex(of: "-uitest-sites"), args.indices.contains(i + 1), let n = Int(args[i + 1]) {
            directory = SiteSample.pick(directory, count: n)
        }
        // Simulator work: `-reset-daily` forgets today's choice and the once-a-day screens, as if it were a new day.
        if args.contains("-reset-daily") { for k in ["daily.themes", "daily.day", "daily.batches", "summary.day", "followup.explained", "emaillinks.explained"] { defaults.removeObject(forKey: k) } }
        // A complete made-up profile, so screens that need one can be looked at without typing.
        if args.contains("-uitest-seed-profile"), var me = household.people.first(where: { $0.relationship == .me }) {
            me.names = [NameEntry(kind: .legal, name: "Pat Example")]
            me.addresses = [Address(street: "1 Main St", city: "Springfield", state: "IL", zip: "62701")]
            me.birthdate = "1985-03-14"          // a complete profile includes the birthdate
            household.update(me)
            household.setContactEmail("pat@example.com")
            household.updateAuto { $0.decidedAt = Date() }
        }
        // UI tests: `-uitest-seed-challenged a.com,b.com`: an automatic try of each site an hour ago met a check, so the site is in the semi-automated queue
        // until the person sends it (`OptOutMethods.classify`, `challengedBefore`).
        if let i = args.firstIndex(of: "-uitest-seed-challenged"), args.indices.contains(i + 1) {
            let wanted = Set(args[i + 1].split(separator: ",").map(String.init))
            for e in directory where wanted.contains(e.domain) {
                household.mutateProgress(for: selectedID) {
                    $0.recordOptOutAttempt(OptOutAttempt(date: Date().addingTimeInterval(-3_600), outcome: "challenged", detail: "a Cloudflare check", source: OptOutAttempt.automatic), site: e.id)
                }
            }
        }
        // UI tests: `-uitest-seed-history` gives the person months of history (`seedHistoryForTesting`) on every site but the ones the test runs
        // (`-only-domains`), and a full run log, so a test of how quick the app stays sees a returning person, not a blank one.
        if args.contains("-uitest-seed-history") {
            let running = args.firstIndex(of: "-only-domains").flatMap { args.indices.contains($0 + 1) ? Set(args[$0 + 1].split(separator: ",").map(String.init)) : nil } ?? []
            seedHistoryForTesting(skipping: { running.contains($0.domain) })
        }
        // UI tests: `-uitest-seed-multi` (with `-uitest-seed-profile`) gives the person several of everything (previous addresses, a second email and phone, a previous name and
        // a nickname), for pages that ask for more than one address, email or phone.
        if args.contains("-uitest-seed-multi"), var me = household.people.first(where: { $0.relationship == .me }) {
            me.names += [NameEntry(kind: .previousLegal, name: "Patricia Example"), NameEntry(kind: .nickname, name: "Patty")]
            me.addresses += [Address(street: "22 Oak Ave", city: "Portland", state: "OR", zip: "97201"), Address(street: "9 Pine Rd", city: "Austin", state: "TX", zip: "78701")]
            me.emails = ["pat.work@example.com", "pat.old@example.org"]
            me.phones = ["7735550101", "7735550102"]
            household.update(me)
        }
        // UI tests: `-uitest-seed-family` adds a complete parent's profile (the details of the seeded one); `-semi-domains` then runs for her, so the owner's
        // self-statement is shown never to be ticked for a family member.
        if args.contains("-uitest-seed-family"), let me = household.people.first(where: { $0.relationship == .me }) {
            var mom = me
            mom.id = UUID(); mom.displayName = "Mom"; mom.relationship = .parent
            household.add(mom); selectedID = mom.id
        }
        // UI tests: `-uitest-approve-terms` is the person having allowed "accept site terms for me" (Settings), for the current terms library.
        if args.contains("-uitest-approve-terms") { household.approveTerms(libraryVersion: termsLibrary?.version ?? 0) }
        // `-uitest-approved-old-terms`: the person allowed an earlier terms list, and the update brought a new one.
        if args.contains("-uitest-approved-old-terms") { household.approveTerms(libraryVersion: (termsLibrary?.version ?? 0) - 1) }
        // UI tests: automatic protection on, as a new person who said yes at first use (the first pass then starts when the app is open).
        if args.contains("-uitest-auto-on") { household.updateAuto { $0.turnOnBoth(now: Date()) } }
        #endif
    }

    #if DEBUG
    /// Launched with `-export-evidence` (simulator work only): also writes each screenshot, unsealed, to Documents/evidence-export so a
    /// whole run can be reviewed from outside the app. Never present in a release build.
    nonisolated static func exportForReview(_ domain: String, _ jpeg: Data) {
        guard ProcessInfo.processInfo.arguments.contains("-export-evidence"),
              let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let dir = docs.appendingPathComponent("evidence-export")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? jpeg.write(to: dir.appendingPathComponent(domain + ".jpg"))
    }
    #else
    nonisolated static func exportForReview(_ domain: String, _ jpeg: Data) {}
    #endif

    #if DEBUG
    nonisolated static func exportResults(_ rows: [(String, String)]) {
        guard ProcessInfo.processInfo.arguments.contains("-export-evidence"),
              let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let dir = docs.appendingPathComponent("evidence-export")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let text = rows.map { "\($0.0)\t\($0.1)" }.joined(separator: "\n")
        try? text.write(to: dir.appendingPathComponent("results.tsv"), atomically: true, encoding: .utf8)
    }
    #else
    nonisolated static func exportResults(_ rows: [(String, String)]) {}
    #endif

    #if DEBUG
    /// For looking at the result screens: runs the automatic opt-out against the fake submitter at launch.
    func runDemoOptOut() async {
        guard let me = people.first(where: { $0.relationship == .me }) else { return }
        // `-continued-demo`: the real run path (so the iOS 26 background run is requested), with the fake submitter, a pause per site.
        if ProcessInfo.processInfo.arguments.contains("-continued-demo") { await runAutoOptOut(for: me); return }
        await runAutoOptOut(for: me, submitter: platform.makeDemoSubmitter())
    }
    #endif

    func complete(_ broker: Broker, step: Int) {
        let wasDone = progress.isDone(broker.id)
        household.mutateProgress(for: selectedID) { $0.complete(broker, step: step) }
        save()
        if !wasDone, progress.isDone(broker.id), broker.recheck != nil,
           !ProcessInfo.processInfo.arguments.contains("-uitest-reset") {
            platform.requestNotificationPermission()   // first submitted opt-out: now there is a reason to ask
        }
    }

    // MARK: Platforms (California DROP and the like)

    /// Platforms the selected person may use, with the sites each one reaches listed on its walkthrough.
    var platformQueue: [Broker] {
        guard let person = selectedPerson else { return [] }
        return platforms.filter { $0.live && $0.eligible(person, ownerState: household.ownerState) }.map(walkthrough)
    }

    func walkthrough(_ platform: Platform) -> Broker {
        var b = platform.walkthrough
        b.covers = platform.coveredDomains
        return b
    }

    func platform(forWalkthrough id: String) -> Platform? { platforms.first { $0.id == id } }

    /// The state the owner chose in the walkthrough (two-letter code), until their profile has a current address.
    var ownerState: String? { household.ownerState }
    func setOwnerState(_ code: String?) { household.setOwnerState(code); save() }

    /// The state whose rules apply to the owner: their current address if they have one, else what they chose in the walkthrough.
    var ownerStateCode: String? {
        if let me = household.people.first(where: { $0.relationship == .me }), let state = me.currentAddress?.state,
           let name = USStates.name(for: state), let code = USStates.code(for: name) { return code }
        return household.ownerState
    }

    /// Whether the person chose California (or their address is there): only then is the California DROP link shown in Settings.
    var showsCaliforniaDrop: Bool { ownerCountry == "US" && ownerStateCode == "CA" }

    /// A US state's rules, by its two-letter code.
    func jurisdiction(code: String) -> Jurisdiction? { jurisdictions.first { $0.id == "us-" + code.lowercased() } }
    func jurisdiction(id: String) -> Jurisdiction? { jurisdictions.first { $0.id == id } }

    // MARK: Where the owner lives

    /// The country the owner chose, else the device's region when the app knows it.
    var ownerCountry: String? {
        if let chosen = household.ownerCountry { return chosen }
        let region = Locale.current.region?.identifier
        return region.flatMap { r in r == "US" || jurisdictions.contains { $0.kind == "country" && $0.code == r } ? r : nil }
    }

    /// Whether the person picked their place themselves (not just the device's region), so a walkthrough shown again does not ask them to read its rules again.
    var placeChosenExplicitly: Bool { household.ownerCountry != nil && (household.ownerCountry != "US" || household.ownerState != nil) }

    func setOwnerCountry(_ code: String?) { household.setOwnerCountry(code); save() }

    /// Every place the app has rules for as a country, by name in the chosen language, plus the United States.
    /// Sorting a few hundred names by the person's language is not free, and the profile editor asks on every keystroke: built once per language.
    private var countryOptionsCache: (language: String, items: [(code: String, name: String)])?
    var countryOptions: [(code: String, name: String)] {
        if let c = countryOptionsCache, c.language == language { return c.items }
        var items = jurisdictions.filter { $0.kind == "country" }.map { (code: $0.code, name: $0.displayName) }
        items.append((code: "US", name: Locale(identifier: language).localizedString(forRegionCode: "US") ?? "United States"))
        let sorted = items.sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
        countryOptionsCache = (language, sorted)
        return sorted
    }

    /// The rules that apply to the owner: their state if they live in the US, else their country, else nothing yet.
    var ownerJurisdiction: Jurisdiction? {
        switch ownerCountry {
        case "US": return ownerStateCode.flatMap { jurisdiction(code: $0) }
        case .some(let c) where c != "OTHER": return jurisdictions.first { $0.kind == "country" && $0.code == c }
        default: return nil
        }
    }

    /// What the owner's state does for them, in plain words, for the walkthrough and About.
    func statements(for jurisdiction: Jurisdiction) -> [JurisdictionStatement] {
        jurisdiction.statements(summary: registrySummary, platforms: platforms, others: jurisdictions)
    }

    /// The platform that already covers this site for the selected person, and until when asking the site directly is held off.
    /// `until` is nil while the person has not submitted that platform's request yet.
    func platformCover(for entry: DirectoryEntry) -> (platform: Platform, coverage: Platform.Coverage, until: Date?)? {
        guard let person = selectedPerson else { return nil }
        for p in platforms where p.live && p.eligible(person, ownerState: household.ownerState) {
            if let c = p.covers(domain: entry.domain) {
                return (p, c, household.progress(for: person.id).doneAt[p.id].map(p.holdUntil))
            }
        }
        return nil
    }

    /// A group of sites one platform request handles for the selected person. They are shown once, together, and are not separate work.
    struct PlatformGroup: Identifiable {
        let platform: Platform
        let brokers: [Broker]
        let entries: [DirectoryEntry]
        var id: String { platform.id }
        var count: Int { brokers.count + entries.count }
    }

    func isHandledByPlatform(_ entry: DirectoryEntry) -> Bool { platformCover(for: entry) != nil }

    /// A hand-written flow is handled when its own site (or any site it clears) is covered.
    func isHandledByPlatform(_ broker: Broker) -> Bool {
        if let e = Directory.entry(for: broker, in: directory), isHandledByPlatform(e) { return true }
        return false
    }

    /// Every site we track, each shown once in the Sites list (some as part of another site's request).
    var totalSites: Int { Set(plan.flatMap { $0.tasks.flatMap(\.domains) }).count + closedSites.count + lockedSites.count }

    /// Sites that no longer respond, with the evidence. They are not tasks: there is nothing left to opt out of.
    /// Sites with no route to opt out yet. They wait here until a form, page or address is found for them.
    var lockedSites: [DirectoryEntry] { OptOutPlan.locked(plan, entries: directory) }

    /// Every directory entry by its domain, for looking a task's sites up.
    var entryByDomain: [String: DirectoryEntry] { sites.byDomain }

    var closedSites: [DirectoryEntry] { directory.filter { $0.closed != nil }.sorted { $0.domain < $1.domain } }

    // MARK: First-visit guides

    /// Short "how this works" guides shown once, the first time a person reaches a kind of screen. UI tests start with them already
    /// seen unless they pass `-uitest-coach`.
    func shouldCoach(_ id: String) -> Bool { !defaults.bool(forKey: "coach.\(id)") }
    func didCoach(_ id: String) { defaults.set(true, forKey: "coach.\(id)") }
    func resetCoaching() { for id in CoachGuide.allIDs { defaults.removeObject(forKey: "coach.\(id)") } }

    // MARK: The plan

    /// Two-letter codes of the US states that count as local for the selected person: where they live and where they have lived.
    var localStates: Set<String> {
        var out = Set<String>()
        if let code = ownerStateCode { out.insert(code) }
        for a in selectedPerson?.addresses ?? [] { if let c = USStates.code(for: a.state) ?? (a.state.count == 2 ? a.state.uppercased() : nil) { out.insert(c) } }
        return out
    }

    /// Whether brokers registered in some state count as being in the person's country (only US states publish registries so far).
    var countryHasRegistries: Bool { (ownerCountry ?? "US") == "US" }

    /// The ranked queue: official service, then the app's own automatic run, then semi-automated, then manual, nearest first.
    var queue: [QueueBand] { builtPlan().queue }

    /// The plan and its ranked queue are built from every site, so they are kept until something they depend on changes (the profile,
    /// progress, language or data). Rebuilding them on every redraw made typing in the search box lag.
    private var planCache: (plan: [PlanStep], queue: [QueueBand])?
    #if DEBUG
    /// Tests: how many times the plan was built.
    private(set) var planBuilds = 0
    /// Tests: how many times the semi-automated queue was worked out.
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

    /// The semi-automated queue's sites in order (`OptOutPlan.verifyQueue`), kept with the plan it comes from. The Queue tab asks for it several times each
    /// time it is drawn (today's goals, the kinds left, the count left), and a run redraws it every few seconds: worked out each time, that made the app stall
    /// every few seconds during a run (2026-11-24).
    private var semiQueueCache: [String]?
    var semiQueue: [String] {
        let steps = plan          // rebuilt first if anything it depends on changed, which empties the cache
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

    /// Whether this person asked to see the sites that do not reach their country too (off until they say so).
    func includesOtherRegions(for id: UUID? = nil) -> Bool { _ = regionTick; return defaults.bool(forKey: otherRegionsKey(id ?? selectedID)) }
    func setIncludeOtherRegions(_ on: Bool) { defaults.set(on, forKey: otherRegionsKey(selectedID)); regionTick += 1 }

    /// The sites that collect data about people in the owner's country, and those that do not (the two always add up to every open site).
    var regionSplit: (inRegion: [DirectoryEntry], elsewhere: [DirectoryEntry]) { Regions.partition(directory, country: ownerCountry) }

    /// The sites the plan and every count work from for this person: their own region, plus the others once they ask.
    private func scopedDirectory(for person: Person?) -> [DirectoryEntry] {
        let split = regionSplit
        return split.elsewhere.isEmpty || (person.map { includesOtherRegions(for: $0.id) } ?? false) ? directory : split.inRegion
    }

    /// True when everything in the person's own region is done and sites elsewhere are waiting, so we can ask whether to carry on.
    var offerOtherRegions: Bool {
        !includesOtherRegions() && !regionSplit.elsewhere.isEmpty && remainingKinds.isEmpty && activitySummary.sites > 0
    }

    /// The plan for any one person (the selected one is cached by `plan`).
    func buildPlan(for person: Person?) -> [PlanStep] {
        let eligible: [Platform] = person.map { p in platforms.filter { $0.live && $0.eligible(p, ownerState: household.ownerState) } } ?? []
        // Each site's method is worked out once per build (the plan asks for some sites more than once), with the person's progress read once.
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

    /// The sites the app opts a person out of by itself: exactly the ones in the plan's automatic task, so the count the person is
    /// shown is the number the run works through.
    /// How many sites a full pass tries, counted for a person with every detail a form could ask for, so the number does not depend on who is using the app
    /// (said in the explanation of automatic protection).
    var fullPassSize: Int {
        let sample = Person(displayName: "Sample", relationship: .me, names: [NameEntry(kind: .legal, name: "Pat Example")],
                            addresses: [Address(street: "1 Main St", city: "Springfield", state: "IL", zip: "62701")], emails: ["pat@example.com"], phones: ["555-0100"],
                            birthdate: "1980-01-01", confirmsOwnIdentity: true)
        return AutoOptOut.backgroundSites(.full, entries: directory.map(resolved), person: sample, progress: Progress()).count
    }

    /// The sites a background run of this kind works through for this person (see `AutoOptOut.backgroundSites`): every site that can be tried for a full pass,
    /// the ones whose latest attempt went through for a repeat.
    func backgroundDomains(for original: Person, kind: RunKind, person: Person? = nil, now: Date = Date()) -> Set<String> {
        let p = person ?? formPerson(original)
        let plans = person == nil ? fillPlans(for: original) : nil
        return Set(AutoOptOut.backgroundSites(kind, entries: directory.map(resolved), person: p, progress: household.progress(for: original.id), now: now, plans: plans).map(\.domain))
    }

    /// How each site's form is filled for this person, kept until their details change (see `FillPlans`).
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

    /// The ordered steps for the selected person: their official removal service first, then ours, each site once.
    var plan: [PlanStep] { builtPlan().plan }

    /// Whether the selected person has already done what this task asks.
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
            // Done once every site has gone through this period (the next period starts it afresh).
            if let tally = currentPeriodTally, tally.total > 0 { return tally.complete }
            return !task.domains.isEmpty && task.domains.allSatisfy { d in sites[domain: d].map(\.id).map { progress.optOutAttempts[$0]?.contains(where: \.wasSubmitted) ?? false } ?? true }
        }
    }

    /// The hand-written flows that are real work for the selected person: not the ones a platform request already handles.
    var queueBrokers: [Broker] { brokers.filter { !isHandledByPlatform($0) } }

    /// Directory sites that are real work: no hand-written flow, and no platform request handling them.
    var workSites: [DirectoryEntry] { unguidedSites.filter { !isHandledByPlatform($0) } }

    /// Official one-request platforms come first (a state or country's own removal service), in the order they are loaded. A site
    /// goes in the first group that handles it and in no later one, so two platforms never list the same site.
    var platformGroups: [PlatformGroup] {
        guard let person = selectedPerson else { return [] }
        var claimed = Set<String>()
        return platforms.filter { $0.live && $0.eligible(person, ownerState: household.ownerState) }.compactMap { p in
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

    /// The method group a hand-written flow belongs to, by the same measured rules as every other site.
    func method(for broker: Broker) -> OptOutMethod { OptOutMethods.classify(broker, in: directory).method }

    /// Sites to leave alone for this person because a platform request already reaches them, by site id. Before they have submitted it
    /// the hold has no end (`distantFuture`): the one request comes first, and asking each site as well would be the same work twice.
    func holds(for person: Person, now: Date = Date()) -> [String: PlatformHold] {
        var out: [String: PlatformHold] = [:]
        let progress = household.progress(for: person.id)
        for p in platforms where p.live && p.eligible(person, ownerState: household.ownerState) {
            let until: Date
            if let submitted = progress.doneAt[p.id] {
                until = p.holdUntil(submitted: submitted)
                guard now < until else { continue }          // the hold ended: ask the sites directly again
            } else { until = .distantFuture }
            for e in directory where p.covers(domain: e.domain) != nil && out[e.id] == nil { out[e.id] = PlatformHold(name: p.shortName, until: until) }
        }
        return out
    }

    // MARK: One email for every form

    /// The address the person gave, as typed. Empty until they have given one.
    var contactEmail: String { household.contactEmail ?? "" }
    /// What goes into forms (Gmail addresses carry +optoutkit), or nil until a valid address has been given.
    var formEmail: String? { household.formEmail }
    /// What "My data" in the page menu of every flow offers to copy.
    var pageDetails: [DetailGroup] { selectedPerson.map { DetailChoices.groups(for: $0, email: formEmail) } ?? [] }

    // MARK: The profile being typed (kept for a crash) and the first-run setup

    private var draftStore: ProfileDraftStore { ProfileDraftStore(database: store.database, keys: store.keyProvider) }
    private var runLogStore: RunLogStore { RunLogStore(database: store.database, keys: store.keyProvider) }

    /// Writes down what just happened to the run (`RunLog`), with whether the app is on screen and how long it has been away.
    func logRun(_ event: RunLog.Event, site: String? = nil, detail: String? = nil, now: Date = Date()) {
        if runLog.entries.isEmpty, !runLogLoaded { runLog = runLogStore.load() }
        runLogLoaded = true
        // Coming back to the front is written as on the screen: iOS still reports the app inactive while it does (the export of 2026-11-24 showed every
        // "foreground" as away).
        let active = event == .foreground || platform.appIsActive
        runLog.add(RunLogEntry(date: now, event: event.rawValue, site: site, detail: detail, appActive: active,
                               awayFor: active && event != .foreground ? nil : leftScreenAt.map { (now.timeIntervalSince($0) * 10).rounded() / 10 }))
        let log = runLog, logs = runLogStore
        saveQueue.async { try? logs.save(log) }
    }
    private var runLogLoaded = false
    /// The run log as saved, for the export.
    func currentRunLog() -> RunLog {
        if !runLogLoaded { runLog = runLogStore.load(); runLogLoaded = true }
        return runLog
    }

    /// Keeps what is typed in the profile editor, sealed, off the main thread. Not the profile itself: nothing is rebuilt and the household is not rewritten.
    func saveDraft(_ person: Person, email: String) {
        let draft = ProfileDraft(personID: person.id, person: person, email: email), drafts = draftStore
        saveQueue.async { try? drafts.save(draft) }
    }
    /// What was typed for this person and never saved (the app closed or crashed first), or nil.
    func loadDraft(for id: UUID) -> ProfileDraft? { saveQueue.sync { draftStore.load() }.flatMap { $0.personID == id ? $0 : nil } }
    func clearDraft() { let drafts = draftStore; saveQueue.async { drafts.clear() } }

    private static let setupDoneKey = "setup.profile.done"
    /// After a crash or a close in the middle of the first-run setup, the profile screen comes back: the first run is not over until the profile is complete.
    /// Not during UI tests, which open the app on a bare profile on purpose, unless a test asks (`-uitest-resume-setup`).
    func resumeSetupIfNeeded() {
        let args = ProcessInfo.processInfo.arguments
        if args.contains(where: { $0.hasPrefix("-uitest") }), !args.contains("-uitest-resume-setup") { return }
        guard case .nothing = pending, !showProfileGate, storageProblem == nil, !defaults.bool(forKey: Self.setupDoneKey) else { return }
        if let p = selectedPerson, isReady(p) { defaults.set(true, forKey: Self.setupDoneKey); return }
        showProfileGate = true
    }

    /// The editor's single write: the profile and, when given, the household email, saved together once.
    func saveProfile(_ person: Person, contactEmail: String?) {
        household.update(person)
        if let contactEmail { household.setContactEmail(contactEmail) }
        save()
    }

    func setContactEmail(_ email: String) {
        household.setContactEmail(email)
        save()
    }

    /// The person as forms see them: the household's one email address replaces any per-profile address.
    func formPerson(_ person: Person) -> Person {
        guard let email = household.formEmail else { return person }
        var p = person
        // The household's form address goes first (it is what tracks replies); the person's other emails follow, for forms with more than one box.
        p.emails = [email] + person.emails.filter { $0.lowercased() != email.lowercased() }
        return p
    }

    /// Whether a profile has everything automatic work needs: legal name, current address and the household's email.
    func isReady(_ person: Person) -> Bool { person.isComplete && household.formEmail != nil }

    var missingForSelected: [String] {
        guard let p = selectedPerson else { return [] }
        return p.missingRequiredDetails + (household.formEmail == nil ? [L10n.noun("Email address")] : [])
    }

    // MARK: Profile gate: nothing runs until the person's current address is in

    /// True while the "finish your profile" sheet is showing.
    @Published var showProfileGate = false
    /// A link shared to Exnay from another app (exnay://link?u=…): the Email links tab loads it.
    @Published var incomingLink: String?
    /// A sheet over the whole app (the last run's report, the profile gate, what's new, the walkthrough): a link shared in waits behind it and opens when it is gone, since a page or a question cannot show under a sheet.
    var coveredByASheet: Bool { if runReport != nil || showProfileGate { return true }; if case .nothing = pending { return false }; return true }

    /// The web address inside an exnay://link?u=… address, https only.
    static func sharedLink(in url: URL) -> String? {
        guard url.scheme == "exnay", url.host == "link",
              let u = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "u" })?.value,
              let link = URL(string: u), ["https", "http"].contains(link.scheme?.lowercased() ?? "") else { return nil }
        return u
    }
    private var afterProfile: (() -> Void)?

    /// Runs `action` if the selected person has their legal name, current address and the household email; otherwise asks for them
    /// first (and prompts for previous addresses) and runs `action` once they are in. Every way of opting someone out goes through this.
    func requireProfile(_ action: @escaping () -> Void) {
        if let p = selectedPerson, isReady(p) { action(); return }
        afterProfile = action
        showProfileGate = true
    }

    /// The gate was finished: close it and carry on with what the person was doing.
    func profileGateFinished(completed: Bool) {
        showProfileGate = false
        if completed { defaults.set(true, forKey: Self.setupDoneKey) }
        let next = afterProfile; afterProfile = nil
        if completed { next?(); Task { await runDueAutomation() } }
    }

    /// Why nothing automatic runs for the selected person yet: a profile without its legal name and current address.
    var incompleteReason: String? {
        let missing = missingForSelected
        guard let p = selectedPerson, !missing.isEmpty else { return nil }
        return Loc.f("Add %@'s %@ to start.", p.displayName, missing.joined(separator: ", "))
    }

    /// Why searching is off for the selected person, or nil when it is allowed. Minors and public figures are never searched.
    var searchBlockedReason: String? {
        if let incomplete = incompleteReason { return incomplete }
        guard let p = selectedPerson, !p.canBeSearched() else { return nil }
        let why = p.isPublicFigure ? "a public figure" : "under 18"
        return Loc.f("Searches are off for %@ (%@). Several sites' terms don't allow searching for minors, public officials or celebrities. Opt-out requests still work.", p.displayName, why)
    }

    // MARK: Automatic protection: a daily scan and a weekly opt-out, switched on by the person at first use

    struct AutoOptOutRow: Identifiable, Equatable { let id: String; let domain: String; let result: AutoOptOutResult }

    var autoSettings: AutoSettings { household.autoSettings }
    /// Whether the automatic opt-out has begun (or run before): the "let the app do these for you" card is then replaced by its status.
    var autoOptOutStarted: Bool { household.autoSettings.lastOptOut != nil || autoBusy == "optout" }

    /// The person's answer to the first-run question, or a later change in Settings.
    /// Whether the account owner allowed "I am this person" boxes to be ticked for them. Never applies to family profiles.
    /// How this site gets opted out for the selected person, including what real page loads and past sends have shown.
    func method(for entry: DirectoryEntry) -> MethodVerdict { method(for: entry, person: selectedPerson) }

    /// How this site gets opted out for one person. What the last automatic try showed counts: a check moves the site to
    /// semi-automated, a failure or refusal to a guide.
    func method(for entry: DirectoryEntry, person: Person?) -> MethodVerdict {
        let last = person.flatMap { household.progress(for: $0.id).optOutAttempts[entry.id]?.last?.outcome }
        let verdict = OptOutMethods.classify(resolved(entry), confirmingIdentity: person?.mayConfirmOwnIdentity() ?? false, challengedBefore: last == "challenged",
                                             failedBefore: last == "failed" || last == "rejected")
        return verdict
    }
    var confirmingIdentityForSelected: Bool { selectedPerson?.mayConfirmOwnIdentity() ?? false }


    func setAuto(scan: Bool, optOut: Bool) {
        household.updateAuto { a in
            if scan || optOut { a.turnOnBoth(now: a.decidedAt ?? Date()) }
            else { a.declineForNow(now: a.decidedAt ?? Date()) }
            a.scanEnabled = scan; a.optOutEnabled = optOut
            if optOut { a.stoppedByPerson = nil }          // turning it on again means it may run
        }
        save()
        if scan || optOut, !ProcessInfo.processInfo.arguments.contains("-uitest-reset") { platform.requestNotificationPermission() }
        platform.scheduleAutomation(autoSettings)
    }

    /// UI tests never wait on iOS's tracking prompt: on a fresh simulator (as in CI) it comes up at an unpredictable moment and a run waited for it for
    /// ever. The walkthrough's advertising-ID page has its own test.
    private static var skipsTrackingPromptForTests: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains(where: { $0.hasPrefix("-uitest") })
        #else
        false
        #endif
    }

    /// UI tests that fake sending have no site to be polite to, so the pause between sites is skipped.
    private var usesFakeSubmitter: Bool { platform.sendsWithoutPause }

    private func makeSubmitter(for person: Person? = nil, advertisingID: String? = nil) -> FormSubmitter {
        platform.makeSubmitter(person: person, advertisingID: advertisingID)
    }

    /// A real opt-out run begins: written down as in progress (so a cut-off run is carried on at the next launch), the screen kept awake, and on iOS 26 the
    /// system asked to keep it going while the person uses another app.
    private func beginOptOutRun(total: Int, useContinued: Bool) {
        autoBusy = "optout"; autoStopRequested = false; personStopRequested = false; runCutOff = false
        // Periods (months) are counted from the first run; an earlier send by hand counts as the start so nothing already done is lost from the tally.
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

    /// The run stopped before finishing for a reason that is not the person's: written down for the question "Carry on?" and the run log.
    private func pauseRun(_ reason: String) {
        household.updateAuto { $0.pausedAt = Date(); $0.pauseReason = reason }
        save()
        logRun(.paused, detail: reason)
    }

    /// The person stopped the run: it starts no more sites and ends when the ones in progress finish (at most `AutoOptOut.siteLimit`), keeping everything done so far. The pass is
    /// written down as unfinished, so the next run carries on with the sites it had not reached.
    func stopAutoOptOut() {
        guard autoBusy == "optout" else { return }
        personStopRequested = true
        // Written down, so the run does not start again when the person goes back, reopens the app, or the schedule comes round: only Run now or
        // Re-test all starts it again.
        household.updateAuto { $0.stoppedByPerson = true }
        save()
        logRun(.stoppedByPerson)
        NSLog("OptOutRun: stopped by the person")
    }

    /// iOS took back the background time it gave the run. With the app on screen the run needs no background time, so it carries on (and if the person
    /// later leaves, `appDidEnterBackground` stops it after that site as on older iOS). Only when the person is away does it stop and say it is paused.
    /// It once stopped either way, so a run started with "Run now" could end after its first site while the person watched.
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

    /// iOS ended a scheduled background task while it was running: a run in it stops after the site in progress, and waits for the person.
    func scheduledTaskEnded() {
        logRun(.scheduledTaskEnded)
        guard autoBusy == "optout" else { return }
        autoStopRequested = true
        pauseRun(Self.pausedScheduledTaskEnded)
        platform.notifyPaused()
    }

    /// iOS said memory is low: written down, since an app in the background can then be ended without another word.
    func memoryWarning() { if autoBusy != nil || household.autoSettings.optOutResumePending == true { logRun(.memoryWarning) } }

    /// The run is over. One that stopped early (the app went to the background) stays pending; one that went through every site is finished.
    /// How many sites are in each of the automatic page's groups, as last worked out (`activityPage`), for the Queue tab's card: the same numbers as the
    /// page, never worked out while the Queue tab draws (decided 2026-11-24: the card counted only the plan's 34 automatic sites, the page 503).
    @Published private(set) var activityCounts: ActivityCounts?
    func noteActivity(_ rows: [ActivityRow]) { activityCounts = ActivityCounts(rows) }
    /// Works the groups out again away from the main thread and keeps the counts.
    func refreshActivityCounts() {
        guard let p = selectedPerson, storageProblem == nil else { return }
        let inputs = activityInputs(for: p)
        Task { [weak self] in
            let rows = await Task.detached(priority: .utility) { AppModel.activityPage(inputs).rows }.value
            self?.noteActivity(rows)
        }
    }
    /// After a site is done in Solve and send the card is worked out again, once the person pauses (a second), not after every site of a quick streak.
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

    /// The home card's number (decided 2026-11-25): only how many sites the run has looked at. What was done is the total below the day's work, the Sites
    /// tab's own "Done" count (`doneSiteCount`), so the two always agree.
    struct ActivityCounts: Equatable {
        var groups: [ActivityGroup: Int]
        init(_ rows: [ActivityRow]) { groups = Dictionary(grouping: rows, by: \.group).mapValues(\.count) }
        init(groups: [ActivityGroup: Int]) { self.groups = groups }
        subscript(_ g: ActivityGroup) -> Int? { groups[g] }
        var total: Int { groups.values.reduce(0, +) }
        /// Every site the run has looked at: the page's sites but those still to do.
        var scanned: Int { total - stillToDo }
        var needsYou: Int { groups[.needsYou] ?? 0 }
        var stillToDo: Int { groups[.notTried] ?? 0 }
        /// The run has nothing left to try. Sites moved to semi-automatic are the person's, in the queue, and do not hold it back (decided 2026-11-25;
        /// build 64 waited for those too, so the check never showed).
        var complete: Bool { stillToDo == 0 }
    }

    /// Green and "complete" on the card: once the run has nothing left to try, and also once a run ended on its own with sites still to do (decided
    /// 2026-11-26: a site that joined the catalog, or that a stuck run never reached, left the card plain until the next run two months on). The card then
    /// says how many more can run (`moreToRunLine`). Not while a run works, waits to carry on, is paused, or was stopped by the person.
    var autoCardComplete: Bool {
        guard let c = activityCounts, autoBusy == nil else { return false }
        if c.complete { return true }
        return !autoSettings.resumable && autoSettings.pausedAt == nil && autoSettings.stoppedByPerson != true
    }

    /// The card's line under the scanned count while sites are still to do: "1 more site can run automatically".
    static func moreToRunLine(_ c: ActivityCounts) -> String? {
        switch c.stillToDo {
        case 0: return nil
        case 1: return Loc.t("1 more site can run automatically")
        default: return Loc.f("%lld more sites can run automatically", c.stillToDo)
        }
    }

    /// The sites under "Needs you" that Run now tries again, by why (decided 2026-11-27): a site stopped by a human check, a code or a field only the person
    /// can fill is tried again only by a full pass (every 6 months, or the first: checks and forms change); every other failure may be passing (the page did
    /// not load) or the app's own shortcoming (the form did not finish), so any run tries it again.
    struct RetryCounts: Equatable, Sendable {
        var pageDidNotLoad = 0
        var formNotFinished = 0
        /// Stopped by a check, a code or a field only the person can fill, and the next run is a full pass, which tries every site.
        var fullPass = 0
        var total: Int { pageDidNotLoad + formNotFinished + fullPass }
        /// The site's page never came up: gone, refused, timed out, or the connection failed.
        nonisolated static func pageDidNotLoad(_ detail: String?) -> Bool {
            let d = (detail ?? "").lowercased()
            return [FormRun.pageGone, FormRun.pageRefused, FormRun.wrongCountry, "timed out", "did not load", "could not be reached", "connection", "network", "offline"]
                .contains { d.contains($0.lowercased()) }
        }
    }

    /// The automatic page's line under the counts: "Run now tries 3 of these again, since a run may get through: the page did not load (2), the form did not finish (1)".
    static func retryLine(_ r: RetryCounts) -> String? {
        guard r.total > 0 else { return nil }
        var why: [String] = []
        if r.pageDidNotLoad > 0 { why.append(Loc.f("the page did not load (%lld)", r.pageDidNotLoad)) }
        if r.formNotFinished > 0 { why.append(Loc.f("the form did not finish (%lld)", r.formNotFinished)) }
        if r.fullPass > 0 { why.append(Loc.f("a full pass tries checks again, as they change (%lld)", r.fullPass)) }
        return Loc.f("Run now tries %lld of these again, since a run may get through: %@", r.total, why.joined(separator: ", "))
    }

    /// How many rows are in each group: the automatic page's "This period so far" row (`periodPage`).
    nonisolated static func groupCounts(_ rows: [ActivityRow]) -> [ActivityGroup: Int] { Dictionary(grouping: rows, by: \.group).mapValues(\.count) }

    /// The home card's line: "Scanned 598 sites".
    static func activityCountsLine(_ c: ActivityCounts) -> String { Loc.f("Scanned %lld sites", c.scanned) }

    /// The steps after the sites (looking for moved links, trying those sites again) count in the run's progress like sites do.
    private func healSteps(more: Int = 0, done: Int = 0) {
        guard autoBusy == "optout", let p = autoProgress, more > 0 || done > 0 else { return }
        let next = (done: min(p.done + done, p.total + more), total: p.total + more)
        autoProgress = next
        continuedRun?.report(done: next.done, total: next.total)
    }

    private func endOptOutRun(interrupted: Bool) {
        refreshActivityCounts()
        logRun(.runEnded, detail: interrupted ? "stopped before every site was done" : "every site done")
        // Stopped early and not by the person, with no pause written down: whatever stopped it, the person is asked, like any other stop.
        if interrupted, household.autoSettings.stoppedByPerson != true, household.autoSettings.pausedAt == nil, !personStopRequested {
            household.updateAuto { $0.pausedAt = Date(); $0.pauseReason = Self.pausedEarly }
            logRun(.stoppedEarly, detail: Self.pausedEarly)
        }
        autoBusy = nil; autoProgress = nil
        planCache = nil          // the run's results are in the plan now, once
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
        // On screen when it stopped (iOS took the time back as the person came back, say): ask now, not at the next return.
        if interrupted, platform.appIsActive { offerToResume() }
    }

    // MARK: Run periods

    /// The current period of the automatic run (three months), once a first run has set its start.
    func runPeriod(now: Date = Date()) -> RunPeriod? {
        autoSettings.periodAnchor.map { RunPeriod.containing(now, anchor: $0) }
    }

    /// The sites the automatic run handles for a person, in name order.
    /// The sites the automatic run handles for a person this period, in name order: those it handles now, and those it took on earlier in the
    /// period that have since moved to another group because they did not go through (they stay on the list, unchecked).
    func automaticSites(for person: Person, now: Date = Date()) -> [DirectoryEntry] {
        let domains = automaticDomains(for: person)
        let kept = Set(autoSettings.periodTargetIDs(person: person.id.uuidString))
        return directory.filter { domains.contains($0.domain) || kept.contains($0.id) }.sorted { $0.domain < $1.domain }
    }

    /// How many automatic sites went through this period, and every earlier period back to the first run (current first).
    func periodHistory(for person: Person, now: Date = Date()) -> [PeriodTally] {
        guard let anchor = autoSettings.periodAnchor else { return [] }
        return RunPeriods.history(anchor: anchor, now: now, siteIDs: automaticSites(for: person).map(\.id), attempts: household.progress(for: person.id).optOutAttempts)
    }

    /// This period's tally for the selected person, or nil before the first run has set the period's start.
    var currentPeriodTally: PeriodTally? { selectedPerson.flatMap { periodHistory(for: $0).first } }

    /// One automatic site's standing in the current period, for the status page's checklist.
    struct PeriodSiteRow: Identifiable, Equatable {
        let id: String
        let domain: String
        let handledOn: Date?          // when it went through in this period; nil when it has not
        let note: String?             // why not, from the latest attempt that did not go through
        var handled: Bool { handledOn != nil }
    }

    func periodRows(for person: Person, now: Date = Date()) -> [PeriodSiteRow] {
        let attempts = household.progress(for: person.id).optOutAttempts
        let period = runPeriod(now: now)
        return automaticSites(for: person).map { e in
            let list = attempts[e.id] ?? []
            let sentOn = period.flatMap { p in list.filter { $0.wasSubmitted && p.contains($0.date) }.map(\.date).max() }
            var note: String?
            if sentOn == nil, let last = list.filter({ !$0.wasSubmitted && $0.outcome != "emailed" && (period?.contains($0.date) ?? true) }).max(by: { $0.date < $1.date }) {
                note = AppModel.ReviewItem(id: e.id, domain: e.domain, outcome: last.outcome, detail: last.detail, date: last.date, hasScreenshot: false).label
            }
            return PeriodSiteRow(id: e.id, domain: e.domain, handledOn: sentOn, note: note)
        }
    }

    /// One site on the activity page: which group it is in and the one line that says why.
    struct ActivityRow: Identifiable, Equatable {
        let id: String
        let domain: String
        let group: ActivityGroup
        let line: String
    }

    /// The automatic page's one status line, above its counts (decided 2026-11-24): "Last run Nov 24, 2026 · Next run Jan 26, 2027", or the half that is known.
    var runDatesLine: String? {
        let last = autoSettings.lastOptOut.map { Loc.date($0) }, next = autoSettings.nextOptOutDate().map { Loc.date($0) }
        switch (last, next) {
        case let (l?, n?): return Loc.f("Last run %@ · Next run %@", l, n)
        case let (l?, nil): return Loc.f("Last run %@", l)
        case let (nil, n?): return Loc.f("Next run %@", n)
        default: return nil
        }
    }

    /// Every site the automatic run deals with this period, sorted into needs you, sent and not tried: the "done for you" sites, the sites the next pass
    /// would try, and any site the run tried this period that did not go through (it has moved to the semi-automated queue, so it is in neither of the others).
    func activityRows(for person: Person, now: Date = Date()) -> [ActivityRow] { Self.activityPage(activityInputs(for: person, now: now)).rows }

    /// Every site any run has dealt with, and every site the automatic run takes on, with its standing over all runs combined: how often it was sent and
    /// tried, and its latest result. For the "Every site, all runs" page, in the automatic page's words (decided 2026-11-24): moved to semi-automatic (tried,
    /// never sent), sent (at least once), no action needed (not listed, only for other people, set aside) and still to do (no run has tried it yet). "Handled
    /// previously" is the current run's word only: over every run, a site an earlier run sent is sent.
    func allRunsRows(for person: Person, now: Date = Date()) -> [ActivityRow] { Self.allRunsPage(activityInputs(for: person, now: now)) }

    /// The page's sites over every run of the current period, each site once in one group: a site sent in any run this period is sent, even if a later run
    /// was stopped by a check. The automatic page's second row of counts, "This period so far" (decided 2026-11-27: every site is sent again each period, so a
    /// send from an earlier period is not counted; an all-time row counted it). The same rules as the page itself, without the run's start.
    nonisolated static func periodPage(_ i: ActivityInputs) -> [ActivityRow] {
        var whole = i
        whole.since = nil
        return activityPage(whole).rows
    }

    /// `allRunsRows` from plain values, so it can be worked out away from the main thread.
    nonisolated static func allRunsPage(_ i: ActivityInputs) -> [ActivityRow] {
        let now = i.now, progress = i.progress, attempts = progress.optOutAttempts
        // The same sites as the automatic page (`automaticRunSiteIDs`): a new person saw 490 still to do there and 36 here, and later 503 there and 595 here.
        let pass = Set(AutoOptOut.backgroundSites(.full, entries: i.entries, person: i.plans.person, progress: progress, now: now, plans: i.plans).map(\.domain))
        let ids = automaticRunSiteIDs(i, pass: pass)
        let byID = Dictionary(i.entries.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return RunPeriods.allRuns(siteIDs: Array(ids), attempts: attempts).compactMap { s -> ActivityRow? in
            guard let e = byID[s.id] else { return nil }
            func row(_ g: ActivityGroup, _ line: String) -> ActivityRow { ActivityRow(id: e.id, domain: e.domain, group: g, line: line) }
            switch s.group {
            case .sent:
                return row(.sent, s.sends == 1 ? Loc.f("Sent once, on %@", Loc.date(s.lastSent ?? now)) : Loc.f("Sent %lld times, last on %@", s.sends, Loc.date(s.lastSent ?? now)))
            default: break
            }
            // Nothing to do, whatever earlier tries did: the same rules as the automatic page.
            if let only = e.onlyFor { return row(.noAction, Loc.f("Only holds data on %@: nothing to do unless that is you", only.who)) }
            if progress.isParked(e.id, now: now) { return row(.noAction, Loc.t("You set it aside")) }
            // A site a recent look found no listing on is not listed here too (the two pages disagreed: 3 not listed on one, 0 on the other).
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

    /// Everything the automatic opt-out page shows, as plain values taken on the main thread (quick); `activityPage` does the slow part anywhere.
    struct ActivityInputs: @unchecked Sendable {
        let entries: [DirectoryEntry]          // resolved (healed links, regional pages)
        let plans: FillPlans
        let progress: OptOutKitCore.Progress
        let holds: [String: PlatformHold]
        let period: RunPeriod?
        let nextKind: RunKind
        let automaticIDs: Set<String>
        let lastRun: [String: AutoOptOutResult]
        let now: Date
        /// When the current run began: the page shows that run only (nil before the first run: the period instead).
        var since: Date? = nil
        /// When the run was last started or carried on: the "This run" counts (`activityPage`'s `runCounts`) hold what was tried since.
        var runStart: Date? = nil
    }

    func activityInputs(for person: Person, now: Date = Date()) -> ActivityInputs {
        ActivityInputs(entries: directory.map(resolved), plans: fillPlans(for: person), progress: household.progress(for: person.id), holds: holds(for: person, now: now),
                       period: runPeriod(now: now), nextKind: autoSettings.nextRunKind(now: now), automaticIDs: Set(automaticSites(for: person, now: now).map(\.id)),
                       lastRun: Dictionary((optOutRun[person.id] ?? []).map { ($0.id, $0.result) }, uniquingKeysWith: { _, b in b }), now: now,
                       since: autoSettings.runStarted, runStart: autoSettings.thisRunStarted ?? autoSettings.runStarted)
    }

    /// The sites both pages count (decided 2026-11-24: "Every site, all runs" counted 595 and the automatic page 503): every site the automatic run takes
    /// on (`pass`, the full pass, and the plan's automatic sites) and every site any attempt has reached, so the two pages always add up to the same total.
    nonisolated static func automaticRunSiteIDs(_ i: ActivityInputs, pass: Set<String>) -> Set<String> {
        var ids = i.automaticIDs
        for e in i.entries where pass.contains(e.domain) || (i.progress.optOutAttempts[e.id]?.contains { !$0.wasEmailed } ?? false) { ids.insert(e.id) }
        return ids
    }

    /// The page's groups and the number "Run now" would try, each site's form checked once. The same rules as `runDomains`, `remainingDomains`,
    /// `willTry` and `skipReason` (a test holds them equal); build 47 worked the page out on the main thread in seconds, after every site of a run.
    nonisolated static func activityPage(_ i: ActivityInputs) -> (rows: [ActivityRow], runNow: Int, retry: RetryCounts, runCounts: [ActivityGroup: Int]) {
        let now = i.now, progress = i.progress, period = i.period
        // Every site a full pass covers, whatever kind the next run is: a repeat period must not make the others vanish from the page.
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
            // Every site is in one of five groups (decided 2026-11-24: a second run in a period showed the first run's sends among 323 "Not tried"): moved to
            // semi-automatic, sent (by this run), no action needed, handled previously (by an earlier run this period), and still to do.
            var group = s.group, date = s.date
            if group == .notListed { group = .noAction }
            // Not listed in an earlier run, and still inside its window: the run leaves it alone, and there is nothing to do.
            if group == .notTried, progress.notListedRecently(e.id, now: now), !progress.isParked(e.id, now: now) { group = .noAction; date = progress.latestSiteCheck(e.id)?.date }
            // A site that holds data only on some people (`onlyFor`) is not the run's, whatever an earlier attempt did: it says who it is for.
            if let only = e.onlyFor, group != .sent, !s.byPerson { return ActivityRow(id: e.id, domain: e.domain, group: .noAction, line: Loc.f("Only holds data on %@: nothing to do unless that is you", only.who)) }
            let line: String
            switch group {
            // Sent and not confirmed counts as sent (decided 2026-11-24); its line says the site showed no confirmation.
            case .sent: line = s.unconfirmed ? Loc.f("Sent %@; the site did not show a confirmation", Loc.date(date ?? now)) : Loc.f("Sent %@", Loc.date(date ?? now))
            case .earlier where s.byPerson: line = Loc.f("You sent it yourself on %@", Loc.date(date ?? now))
            case .notListed, .noAction, .earlier: line = Loc.f("Not listed: the site found no record of you on %@", Loc.date(date ?? now))
            case .needsYou: line = ReviewItem(id: e.id, domain: e.domain, outcome: s.outcome ?? "failed", detail: s.detail, date: s.date ?? now, hasScreenshot: false).label
            case .notTried:
                // The reason is worked out now, not taken from the last run (which is forgotten when the app closes).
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
                } else if !pass.contains(e.domain) {
                    // Tried before, but a run no longer takes it on (its form asks for a code, the person's listing, or something else a run cannot do): it is in
                    // the semi-automated queue, so it is counted there, not as still to do.
                    let last = attempts.last
                    if let last, last.wasEmailed { return ActivityRow(id: e.id, domain: e.domain, group: .earlier, line: Loc.f("You emailed your request on %@", Loc.date(last.date))) }
                    if let last, AutoOptOut.lastAttemptNeedsPerson(last) { return ActivityRow(id: e.id, domain: e.domain, group: .needsYou, line: AppModel.leftForPersonLine(last)) }
                    return ActivityRow(id: e.id, domain: e.domain, group: .needsYou, line: Loc.t("A run cannot send this form: it is in your semi-automated queue"))
                } else if !nextPass.contains(e.domain) {
                    let last = attempts.last
                    if let last, last.wasEmailed { return ActivityRow(id: e.id, domain: e.domain, group: .earlier, line: Loc.f("You emailed your request on %@", Loc.date(last.date))) }
                    // Stopped before by a check, a code or a field no profile fills: it is in the semi-automated queue.
                    if let last, AutoOptOut.lastAttemptNeedsPerson(last) { return ActivityRow(id: e.id, domain: e.domain, group: .needsYou, line: AppModel.leftForPersonLine(last)) }
                    line = AppModel.leftForPersonLine(last)
                } else if let r = i.lastRun[e.id] { line = r.label }
                else { line = i.since == nil ? Loc.t("Not tried yet this period") : Loc.t("Not tried yet in this run") }
            }
            return ActivityRow(id: e.id, domain: e.domain, group: group, line: line)
        }.sorted { $0.domain < $1.domain }
        let remaining = AutoOptOut.notSent(in: period, i.entries.filter { nextPass.contains($0.domain) }, progress: progress)
        let runNowDomains = Set(remaining.filter { reason($0) == nil }.map(\.domain))
        // The sites that need you that Run now tries again (decided 2026-11-27): each did not go through for a reason a run can get past, said by kind.
        var retry = RetryCounts()
        for r in rows where r.group == .needsYou && runNowDomains.contains(r.domain) {
            let last = progress.optOutAttempts[r.id]?.last
            if let last, AutoOptOut.lastAttemptNeedsPerson(last) { retry.fullPass += 1 }
            else if RetryCounts.pageDidNotLoad(last?.detail) { retry.pageDidNotLoad += 1 } else { retry.formNotFinished += 1 }
        }
        return (rows, runNowDomains.count, retry, runCounts(i, ids: ids, byID: byID))
    }

    /// The automatic page's "This run" counts (decided 2026-11-28): only the sites tried since the run was last started or carried on, by the latest result
    /// since then, so they start at zero when Run now is pressed. Each is also in the same count of "This period so far" (`periodPage`), which holds the
    /// period's every run: a site sent this run is sent; one the run found not listed, or that holds data only on others, needs nothing; one that did not go
    /// through needs you, unless it was already sent this period (only Re-test all tries such a site, and the earlier request stands), when it is left out.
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

    /// The line of a site a human check stopped: says so first, then which check (decided 2026-11-24: "Stopped: a reCAPTCHA checkbox" and "Waits for the next
    /// full re-test" did not say it was a check only the person can clear).
    nonisolated static func humanCheckLine(_ detail: String?) -> String {
        let what = (detail ?? "").trimmingCharacters(in: .whitespaces)
        if what.isEmpty || what.lowercased() == "a human check" { return Loc.t("Blocked by a human check: only you can clear it") }
        return Loc.f("Blocked by a human check (%@): only you can clear it", what)
    }

    /// The line of a site that a run does not try again (`AutoOptOut.inRepeatPass` leaves it out) and no other reason covers: why, from its latest attempt.
    nonisolated static func leftForPersonLine(_ last: OptOutAttempt?) -> String {
        guard let last else { return Loc.t("Waits for the next full re-test") }
        if AutoOptOut.isHumanCheck(outcome: last.outcome, detail: last.detail) { return humanCheckLine(last.detail) }
        if AutoOptOut.lastAttemptNeedsPerson(last), let detail = last.detail, !detail.isEmpty { return Loc.f("Needs you: %@", detail) }
        return Loc.t("Waits for the next full re-test")
    }

    /// One site's result, written down at once (not when the whole run ends), so closing the app never loses a request that was sent.
    func recordAutoResult(_ entry: DirectoryEntry, _ result: AutoOptOutResult, pageSaid: String? = nil, for personID: UUID, dryRun: Bool) {
        MainThreadWatch.note("recording a result")
        defer { MainThreadWatch.note("after recording a result") }
        guard !dryRun else { return }
        if var attempt = AutoOptOut.attempt(for: result, now: Date(), pageSaid: pageSaid) {
            attempt.source = OptOutAttempt.automatic
            household.mutateProgress(for: personID) { $0.recordOptOutAttempt(attempt, site: entry.id) }
        }
        logRun(.site, site: entry.domain, detail: String(describing: result) + (RunStep.takeFrozen().map { "; given up while \($0)" } ?? ""))
        var rows = optOutRun[personID] ?? []
        rows.removeAll { $0.id == entry.id }
        rows.append(AutoOptOutRow(id: entry.id, domain: entry.domain, result: result))
        optOutRun[personID] = rows
        save()
    }

    /// Lines up the reminders that bring the person back (3 days, a week, a month of no opt-outs, and a streak nudge), aimed at the next kind of broker to go after.
    func refreshReminders() {
        platform.updateReminders(summary: activitySummary, target: remainingKinds.first.flatMap { BrokerCategory(rawValue: $0.kind) })
    }

    /// The app left the front: ask iOS for the extra time it gives (about 30 seconds) to finish the site in progress, then stop between sites.
    func appDidEnterBackground() {
        refreshReminders()
        leftScreenAt = Date()
        guard autoBusy == "optout", backgroundTask == 0 else { return }
        logRun(.background, detail: continuedGranted ? "the run has its own background time" : "no background time for the run")
        // iOS 26 gave the run its own background time (shown as a Live Activity): carry on, the expiry handler stops it if iOS takes the time back.
        if continuedGranted { return }
        backgroundTask = platform.beginBackgroundTask("optout-finish-site") { [weak self] in
            Task { @MainActor in self?.logRun(.finishSiteTimeEnded); self?.autoStopRequested = true; self?.platform.notifyPaused(); self?.endBackgroundTime() }
        }
        // Stop after the current site instead of starting another one that iOS would freeze half-way.
        autoStopRequested = true
        logRun(.stopAfterSite)
        pauseRun(Self.pausedLeftScreen)
        NSLog("OptOutRun: background, finishing the current site then stopping")
        platform.scheduleResume()
    }

    /// Back in front: if the run was asked to stop, the next due-check (below) carries on with the sites left.
    func appDidBecomeActive() {
        protectedDataAvailable()
        // Each site's form is checked against the person once, away from the main thread, so the automatic opt-out page and the start of a run are quick.
        refreshActivityCounts()
        endBackgroundTime()
        refreshReminders()
        // A quick glance away: the run was only asked to stop, so let it go on.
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

    /// The person opened the app with a VPN on: warn them (`vpnWarning`), unless they turned the warning off.
    func warnIfVPN() {
        guard platform.vpnIsOn, !defaults.bool(forKey: Self.vpnWarningOffKey) else { return }
        vpnWarning = true
    }

    /// "Don't warn me again" on the VPN warning.
    func turnOffVPNWarning() {
        defaults.set(true, forKey: Self.vpnWarningOffKey)
        vpnWarning = false
    }

    /// A run that stopped before finishing, with the app on screen and no run going: ask the person whether to carry on (`askToResume`).
    func offerToResume() {
        guard autoBusy == nil, storageProblem == nil, !askToResume, household.autoSettings.resumable, people.contains(where: isReady) else { return }
        if household.autoSettings.pausedAt == nil {
            // Nothing wrote down a pause: the app was closed, or ended by iOS, in the middle of the run.
            household.updateAuto { $0.pausedAt = Date(); $0.pauseReason = Self.pausedAppClosed }
            save()
            logRun(.foundCutOff, detail: Self.pausedAppClosed)
        }
        askToResume = true
        logRun(.resumeAsked, detail: household.autoSettings.pauseReason)
    }

    /// The person said to carry on with the run that stopped. It runs whatever else is in the way: a due-check that does not start it (a first pass waiting on
    /// California's DROP, the profile screen up) would have answered "Carry on" with nothing.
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

    /// The person said not now: the run waits until they press Run now on the automatic page (which carries it on), as if they had pressed Stop. They are not
    /// asked again (decided 2026-11-24: "Not now" asked again each time the app came back to the front).
    func declineResume() {
        askToResume = false
        household.updateAuto { $0.stoppedByPerson = true }
        save()
        logRun(.resumeDeclined)
    }

    /// The words under "Carry on with the opt-out run?": why it stopped, in the person's language.
    var resumeQuestion: String {
        let why: String
        switch household.autoSettings.pauseReason {
        case Self.pausedBackgroundTimeEnded: why = Loc.t("It stopped when iOS took back its time to run in the background.")
        case Self.pausedLeftScreen: why = Loc.t("It stopped when you left the app.")
        case Self.pausedScheduledTaskEnded: why = Loc.t("It stopped when iOS took back its time to run in the background.")
        case Self.pausedAppClosed: why = Loc.t("It stopped when the app was closed.")
        default: why = Loc.t("It stopped before it was done.")
        }
        return why + " " + Loc.t("Carry on with the sites it has not done yet? Keep the app open while it runs, so iOS does not stop it again.")
    }

    /// Why a run paused, as the question and the run log say it.
    static let pausedBackgroundTimeEnded = "iOS took back the run's background time while the app was not on screen"
    static let pausedLeftScreen = "the app left the screen, and this iOS gives a run no background time"
    static let pausedAppClosed = "the app was closed, or ended by iOS, during the run"
    static let pausedScheduledTaskEnded = "iOS ended the scheduled background task the run was in"
    static let pausedEarly = "the run stopped before every site was done, for no reason it was told"

    func endBackgroundTime() {
        guard backgroundTask != 0 else { return }
        platform.endBackgroundTask(backgroundTask); backgroundTask = 0
    }

    /// Sends opt-out requests for one person to every site whose form we found. `dryRun` fills forms but never sends them.
    /// `everySite`: "Re-test all", which tries every site of the pass again. Otherwise a run leaves out the sites already sent this period (`AutoOptOut.notSent`),
    /// so "Run now" does only what is left: sites due again, sites not reached, and sites that did not go through.
    func runAutoOptOut(for original: Person, dryRun: Bool = false, automaticOnly: Bool = true, everySite asked: Bool = false, submitter: FormSubmitter? = nil, inspector: PageInspector? = nil) async {
        let person = formPerson(original)
        // A "Re-test all" that was stopped or cut off is carried on as one, by Run now or by itself: what it had not reached is still sent again.
        let everySite = asked || (!dryRun && household.autoSettings.passStarted != nil && household.autoSettings.passEverySite == true)
        guard storageProblem == nil, isReady(original) else { return }
        // A run only starts by itself when the person has not stopped it (`AutoSettings.startsByItself`), so a run starting means it may go on.
        if !dryRun, household.autoSettings.stoppedByPerson == true { household.updateAuto { $0.stoppedByPerson = nil } }
        // A full pass (the first run, then every six months) tries every site that can be tried; the pass in between repeats the sites that went through and tries again the ones that did not. The "done for you"
        // sites go first. A site that does not go through is never marked done: it is left in the person's semi-automated queue, with what happened as the reason.
        let automatic = automaticDomains(for: original)
        let kind = household.autoSettings.nextRunKind(now: Date())
        var runnable = automaticOnly ? runDomains(for: original, kind: kind) : nil
        if !everySite, !dryRun, let r = runnable { runnable = remainingDomains(of: r, for: original) }
        // Only the sites it will really try: a site its own rules leave alone (covered by a platform request, marked not working, not listed there, sent
        // recently) is not counted in the run, so "N of M" and the report are honest. Those sites stay on the activity page with their reason.
        var skippedReasons: [String: Int] = [:]
        if !dryRun, let r = runnable {
            let tryNow = willTry(r, for: original, everySite: everySite)
            let held = holds(for: original)
            for e in directory where r.contains(e.domain) && !tryNow.contains(e.domain) {
                if let why = skipReason(e, for: original, everySite: everySite, holds: held) { skippedReasons[why, default: 0] += 1 }
            }
            runnable = tryNow
        }
        var pinned = false          // the sites were named (`-only-domains`): the run takes on no others
        #if DEBUG
        // Simulator work: `-only-domains a.com,b.com` runs just those sites, whatever group they are in.
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "-only-domains"), args.indices.contains(i + 1) { runnable = Set(args[i + 1].split(separator: ",").map(String.init)); pinned = true }
        #endif
        let ownsBusy = autoBusy == nil && !dryRun
        if ownsBusy { beginOptOutRun(total: runnable?.count ?? directory.count, useContinued: submitter == nil) }
        var interrupted = false
        defer { if ownsBusy { endOptOutRun(interrupted: interrupted) } }
        // Only when a form in this run asks for the phone's advertising ID is the person asked (once) for permission to read it.
        var adID: String?
        if submitter == nil, !Self.skipsTrackingPromptForTests, platform.advertisingIDIsAsked(by: directory.filter { runnable?.contains($0.domain) ?? true }) { adID = await platform.currentAdvertisingID() }
        // The sites this run takes on are remembered for the period, so a site that fails (and so leaves the automatic group) still counts in "of N".
        // Only the automatic sites are counted in the period ("handled of N"): a semi-automated site that does not go through must not hold the period open.
        if !dryRun, let runnable {
            let ids = directory.filter { runnable.contains($0.domain) && automatic.contains($0.domain) }.map(\.id)
            household.updateAuto { $0.addPeriodTargets(ids, person: person.id.uuidString) }
        }
        let engine = AutoOptOut(submitter: submitter ?? makeSubmitter(for: person, advertisingID: adID),
                                minInterval: everySite ? AutoOptOut.retestMinInterval : AutoOptOut.defaultMinInterval,
                                spacing: submitter == nil && !usesFakeSubmitter ? 2 : 0,
                                parallel: submitter == nil ? AutoOptOut.appParallel : 1)
        let now = Date()
        // A pass that was cut off carries on with the sites it has not tried yet (any outcome counts as tried).
        let passStart = household.autoSettings.passStarted
        let triedThisPass: (DirectoryEntry) -> Bool = { e in
            guard let passStart, !dryRun, let last = self.household.progress(for: original.id).optOutAttempts[e.id]?.last else { return false }
            return last.date >= passStart
        }
        let toRun = directory.filter { (runnable?.contains($0.domain) ?? true) && !triedThisPass($0) }.map(resolved)
        // The count shown is what this run really has left, from the start: a run carried on after it was cut off showed "0 of" every site in the
        // directory until its first site was done, and looked as if it had started again from scratch.
        // A run carried on after a pause counts on from the sites it already did: it read "0 of 32" after "2 of 35", and looked as if it had started again
        // (2026-11-23). `autoCarriedOn` records it (the page no longer shows a line for it, decided 2026-11-24).
        // Every site this pass already did (sent ones are no longer in `runnable`, which holds only what is left).
        let alreadyDone = dryRun ? 0 : directory.filter { triedThisPass($0) && AutoOptOut.standIn(resolved($0)).optOutForm != nil }.count
        autoCarriedOn = alreadyDone > 0
        if !dryRun, autoBusy == "optout" {
            let total = alreadyDone + toRun.filter { AutoOptOut.standIn($0).optOutForm != nil }.count
            autoProgress = (alreadyDone, total)
            continuedRun?.report(done: alreadyDone, total: total)
        }
        var results = await engine.run(entries: toRun.filter { automatic.contains($0.domain) } + toRun.filter { !automatic.contains($0.domain) }, person: person, progress: household.progress(for: person.id), now: now, dryRun: dryRun, holds: holds(for: person, now: now),
                                   progressCallback: { done, total in Task { @MainActor in
                                       // A count that arrives after the run ended must not bring back a progress bar that then never moves.
                                       guard self.autoBusy != nil else { return }
                                       self.autoProgress = (alreadyDone + done, alreadyDone + total); self.continuedRun?.report(done: alreadyDone + done, total: alreadyDone + total) } },
                                   evidence: { [evidence, personID = original.id] entry, shot in
                                       try? evidence.save(shot, person: personID, site: entry.id)
                                       Self.exportForReview(entry.domain, shot)
                                   },
                                   period: everySite ? nil : runPeriod(now: now),
                                   onResult: { [weak self] entry, result, said in await self?.recordAutoResult(entry, result, pageSaid: said, for: person.id, dryRun: dryRun) },
                                   shouldStop: { [weak self] in await self?.shouldStopRun ?? true })
        // Finished only if every site it set out to do has a result. A stop flag is not proof either way: it can be cleared again after the loop has already stopped.
        let expected = toRun.filter { AutoOptOut.standIn($0).optOutForm != nil }.count
        interrupted = !dryRun && results.count < expected
        if interrupted { runCutOff = true }
        NSLog("OptOutRun: %d of %d sites have a result%@", results.count, expected, interrupted ? " (cut off; the rest waits)" : "")
        // A page that has gone is usually a moved link: look for the new one and try that site again, once. Each look is a step of the run (the count moves,
        // so iOS does not take the run for stalled), has at most a site's time (`AutoOptOut.siteLimit`), and Stop ends it: build 65 stood at "458 of 458"
        // here for four minutes, Stop did nothing, and iOS took the background time back.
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
                healSteps(more: retry.count)
                let again = await engine.run(entries: retry, person: person, progress: household.progress(for: person.id), now: now, dryRun: false,
                                             progressCallback: { _, _ in Task { @MainActor in self.healSteps(done: 1) } }, period: runPeriod(now: now),
                                             onResult: { [weak self] entry, result, said in await self?.recordAutoResult(entry, result, pageSaid: said, for: person.id, dryRun: false) },
                                             shouldStop: { [weak self] in await self?.shouldStopRun ?? true })
                for (entry, result) in again { if let i = results.firstIndex(where: { $0.0.id == entry.id }) { results[i] = (entry, result) } }
            }
        }
        // The run's list was worked out when it started; the page works it out again with the same rules when it is drawn. A site that came into the pass
        // while the run went (its hold ended, it was brought back, a link was healed) was shown as "still to do" by a run that had finished, and stayed so:
        // build 65 left courtcasefinder.com there, never tried. Before it ends, a run that went through its list takes on every site its rules now give it
        // and it has not tried this pass, once.
        if !dryRun, !interrupted, automaticOnly, !pinned, !shouldStopRun {
            let had = Set(results.map(\.0.domain))
            let now = Date()
            let due = willTry(remainingDomains(of: runDomains(for: original, kind: kind, now: now), for: original, now: now), for: original, everySite: everySite, now: now)
            let more = directory.filter { due.contains($0.domain) && !had.contains($0.domain) && !triedThisPass($0) }.map(resolved)
                .filter { AutoOptOut.standIn($0).optOutForm != nil }
            if !more.isEmpty {
                NSLog("OptOutRun: %d sites came into the run while it went", more.count)
                healSteps(more: more.count)
                let late = await engine.run(entries: more, person: person, progress: household.progress(for: person.id), now: now, dryRun: false,
                                            progressCallback: { _, _ in Task { @MainActor in self.healSteps(done: 1) } }, period: everySite ? nil : runPeriod(now: now),
                                            onResult: { [weak self] entry, result, said in await self?.recordAutoResult(entry, result, pageSaid: said, for: person.id, dryRun: false) },
                                            shouldStop: { [weak self] in await self?.shouldStopRun ?? true })
                results += late
                if late.count < more.count { interrupted = true; runCutOff = true }
            }
        }
        NSLog("OptOutRun: run returned %d results, interrupted=%d", results.count, interrupted ? 1 : 0)
        optOutRun[person.id] = results.map { AutoOptOutRow(id: $0.0.id, domain: $0.0.domain, result: $0.1) }
        Self.exportResults(results.map { ($0.0.domain, $0.1.label) })
        if !dryRun, !interrupted {
            // Every site that produced no try is in the report with its real reason: the ones left out before the run, and the ones the engine passed over
            // during it (sent recently, not listed there, covered by a platform request, ...). Nothing is silently dropped from the count.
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
    /// Tests: a history the size of a phone that has run for months (the one that showed the app stalling every few seconds on 2026-11-24 had about 830
    /// sites): every site tried `attempts` times, the first of each three sent, each with what the page said; and a full run log. Only data, built at once:
    /// a test that uses it still sends to a handful of sites, because what the screens cost depends on how much the app holds, not on how many it sends.
    func seedHistoryForTesting(attempts: Int = 10, skipping: (DirectoryEntry) -> Bool = { _ in false }, now: Date = Date()) {
        let said = String(repeating: "Thank you, your request has been received and will be processed. ", count: 6)
        let start = now.addingTimeInterval(-200 * 86_400)          // older than a period, so a run still has sites to send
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
    /// A full pass finished then, so the next run is a repeat.
    func setLastFullRunForTesting(_ date: Date) { household.updateAuto { $0.lastFullRun = date } }
    func recordSiteCheckForTesting(_ result: CheckResult, site: DirectoryEntry) { household.mutateProgress(for: selectedID) { $0.recordSiteCheck(result, site: site.id, source: .selfReported) } }
        func recordAttemptForTesting(_ attempt: OptOutAttempt, site: String) { household.mutateProgress(for: selectedID) { $0.recordOptOutAttempt(attempt, site: site) } }
    #endif

    // MARK: Today's goals

    private static let batchDayKey = "daily.day", batchCountKey = "daily.batches"

    /// How many batches the person has taken today (back to 1 each new day).
    var dailyBatches: Int {
        get {
            guard defaults.string(forKey: Self.batchDayKey) == Self.dayString(Date()) else { return 1 }
            return max(1, defaults.integer(forKey: Self.batchCountKey))
        }
        set {
            objectWillChange.send()
            startTodayIfNeeded()
            defaults.set(max(1, newValue), forKey: Self.batchCountKey)
        }
    }

    /// The first change of the day clears what an earlier day left: otherwise setting today's date for one value made the other (the batch count of a
    /// day with several batches) look like it was from today, and a fresh pick brought extra batches of other kinds with it.
    private func startTodayIfNeeded() {
        let today = Self.dayString(Date())
        guard defaults.string(forKey: Self.batchDayKey) != today else { return }
        defaults.set(today, forKey: Self.batchDayKey)
        defaults.set(1, forKey: Self.batchCountKey)
        defaults.set([String](), forKey: Self.themesKey)
    }
    private static let themesKey = "daily.themes"

    /// The kinds of broker the person chose for today's batches, in order. Empty until they choose, and again each new day.
    var dailyThemes: [String] {
        get { defaults.string(forKey: Self.batchDayKey) == Self.dayString(Date()) ? (defaults.stringArray(forKey: Self.themesKey) ?? []) : [] }
        set { objectWillChange.send(); startTodayIfNeeded(); defaults.set(newValue, forKey: Self.themesKey) }
    }

    /// Choose the kind for today's first batch (before anything is finished today).
    func chooseFirstKind(_ id: String) {
        var t = dailyGoals.themes; if t.isEmpty || dailyGoals.verifyDone == 0 { t = [id] } else { t[0] = id }
        dailyThemes = t; dailyBatches = t.count
    }

    /// Take another batch of a kind the person picks.
    func addBatch(kind id: String) {
        var t = dailyGoals.themes; t.append(id)
        dailyThemes = t; dailyBatches = t.count
    }

    /// How many sites still wait in each kind of broker, for the person to choose from.
    var remainingKinds: [(kind: String, count: Int)] {
        DailyGoals.remainingByKind(queue: semiQueue, entries: directory, attempts: progress.optOutAttempts, parked: progress.parkedSites().union(progress.notListedSites()))
    }

    // MARK: Daily summary

    private static let summaryDayKey = "summary.day"

    /// What the selected person has done so far, for the welcome-back summary.
    var activitySummary: ActivitySummary { ActivitySummary.build(entries: directory, attempts: progress.optOutAttempts) }

    /// True the first time the app is opened each day, once there is something to summarize.
    var shouldShowDailySummary: Bool { defaults.string(forKey: Self.summaryDayKey) != Self.dayString(Date()) && !activitySummary.isEmpty }

    /// True when nothing has been chosen or started today, so the day opens on the question of which kind of broker to tackle.
    var needsKindChoice: Bool { dailyThemes.isEmpty && dailyGoals.verifyDone == 0 && !dailyGoals.verify.isEmpty }

    // MARK: Email follow-ups and pasted links

    /// Sites that were sent but said an email would follow with more to do, oldest first.
    var pendingFollowUps: [(entry: DirectoryEntry, since: Date)] {
        let byID = sites.byID
        return FollowUps.pending(progress.optOutAttempts).compactMap { p in byID[p.id].map { ($0, p.since) } }
    }

    func markFollowUpDone(_ entryID: String) {
        household.mutateProgress(for: selectedID) { p in
            p.recordOptOutAttempt(OptOutAttempt(date: FollowUps.nextDate(p.optOutAttempts[entryID] ?? []), outcome: "email_done", source: OptOutAttempt.followUp), site: entryID)
        }
        save()
    }

    /// The site has another email step still to come (or the person cannot tell): it goes back on the waiting list, however many steps it already finished.
    func addFollowUpStep(_ entryID: String) {
        household.mutateProgress(for: selectedID) { p in
            p.recordOptOutAttempt(OptOutAttempt(date: FollowUps.nextDate(p.optOutAttempts[entryID] ?? []), outcome: "submitted_email", source: OptOutAttempt.followUp), site: entryID)
        }
        save()
    }

    /// How many email steps of this site are finished.
    func followUpStepsDone(_ entryID: String) -> Int { FollowUps.stepsDone(progress.optOutAttempts[entryID] ?? []) }

    /// A form was sent from a pasted link and the page showed it went through. A site that was waiting on its email just finishes that step; a site that was
    /// not waiting on anything (the person sent it somewhere else, or it was never in the queue) is recorded as sent now, so it counts as done like any other.
    /// `moreEmail`: this step is finished but the site has another email step still to come (or the person cannot tell), so it stays on the waiting list.
    func completeFromLink(_ entryID: String, moreEmail: Bool = false) {
        guard let entry = sites[id: entryID], let me = selectedPerson else { markFollowUpDone(entryID); if moreEmail { addFollowUpStep(entryID) }; return }
        if pendingFollowUps.contains(where: { $0.entry.id == entryID }) { markFollowUpDone(entryID); if moreEmail { addFollowUpStep(entryID) } }
        else { recordAssisted(entry, .submitted(awaitingEmail: moreEmail), for: me) }
    }

    func checkLink(_ url: URL) -> LinkCheck { LinkCheck.check(url, entries: directory, attempts: progress.optOutAttempts) }
    /// A site the person chose for a link, with what is known of its request (finished when, waiting on an email).
    func linkState(for entry: DirectoryEntry) -> LinkCheck { LinkCheck.state(of: entry, attempts: progress.optOutAttempts) }

    private static let linkTourKey = "linkfiller.toured"
    var shouldTourLinkFiller: Bool { !defaults.bool(forKey: Self.linkTourKey) }
    func markLinkFillerToured() { defaults.set(true, forKey: Self.linkTourKey) }

    private static let mailAppKey = "mail.app"
    /// The mail app the person chose for every email we prepare. Mail (the system composer) until they pick another.
    var mailApp: MailApp {
        _ = regionTick
        return defaults.string(forKey: Self.mailAppKey).flatMap(MailApp.init(rawValue:)) ?? .mail
    }
    func setMailApp(_ app: MailApp) { defaults.set(app.rawValue, forKey: Self.mailAppKey); regionTick += 1 }
    /// Mail, and each other app on this phone that we know how to open with a message ready.
    var installedMailApps: [MailApp] {
        MailApp.allCases.filter { app in
            if app == .mail || app == .other { return true }          // "Another mail app" is the phone's default mail app, whichever it is
            guard let scheme = app.probeScheme, let url = URL(string: scheme + "://") else { return false }
            return platform.canOpen(url)
        }
    }
    /// True when the message should open in the in-app composer (which tells us whether it was sent) rather than another app.
    var composesInApp: Bool { mailApp == .mail && platform.canComposeMail }

    private static let gpcKey = "gpc.setup.done"
    // MARK: Sending for the person

    private static let autoSubmitKey = "autosubmit.default"
    /// Whether the guides press a form's own send button for the person unless they turn that off. On unless the person changes it in Settings.
    var autoSubmitDefault: Bool { _ = regionTick; return defaults.object(forKey: Self.autoSubmitKey) as? Bool ?? true }
    func setAutoSubmitDefault(_ on: Bool) { defaults.set(on, forKey: Self.autoSubmitKey); regionTick += 1 }
    /// The choice made with the checkbox in a guide; it lasts until the app is closed. Nil until the person touches it.
    @Published var autoSubmitSession: Bool?
    var autoSubmit: Bool { autoSubmitSession ?? autoSubmitDefault }

    /// Whether the person said they turned on the Global Privacy Control in the browser they use. It is a one-time setting task, not a site: it
    /// is not in the plan, so it never counts toward the day's sites, requests sent or the streak.
    var gpcSetupDone: Bool { _ = regionTick; return defaults.bool(forKey: Self.gpcKey) }
    func setGPCSetupDone(_ on: Bool) { defaults.set(on, forKey: Self.gpcKey); regionTick += 1 }

    private static let guidedIntroKey = "guided.intro.seen"
    /// Whether the person has been through the walkthrough of the guided flows (it opens the first time one is used, and About replays it).
    var guidedIntroSeen: Bool {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if args.contains("-uitest-reset") { return !args.contains("-show-guided-intro") }
        #endif
        return defaults.bool(forKey: Self.guidedIntroKey)
    }
    func markGuidedIntroSeen() { defaults.set(true, forKey: Self.guidedIntroKey) }

    private static let emailLinksKey = "emaillinks.explained"
    /// The first time a request is sent that waits on an email, once: why the email matters and how the Email links tab finishes it.
    var shouldExplainEmailLinks: Bool { !defaults.bool(forKey: Self.emailLinksKey) }
    func markEmailLinksExplained() { defaults.set(true, forKey: Self.emailLinksKey) }
    /// A screen asks for another tab (the explainer's "show me" button).
    @Published var requestedTab: Int?

    private static let followUpKey = "followup.explained"
    /// The first time the person has sent anything, once: why the day ends with an email and what to expect in the inbox.
    var shouldExplainFollowUp: Bool { !defaults.bool(forKey: Self.followUpKey) && activitySummary.sites > 0 }
    func markFollowUpExplained() { defaults.set(true, forKey: Self.followUpKey) }

    /// Requests that have waited on the site's confirmation email longer than sites usually take (45 days), oldest first.
    var overdueFollowUps: [(entry: DirectoryEntry, since: Date)] {
        let byID = sites.byID
        return FollowUps.overdue(progress.optOutAttempts).compactMap { p in byID[p.id].map { ($0, p.since) } }
    }
    var overdueFollowUpCount: Int { FollowUps.overdue(progress.optOutAttempts).count }

    func markDailySummaryShown() { defaults.set(Self.dayString(Date()), forKey: Self.summaryDayKey) }

    private static func dayString(_ d: Date) -> String { let c = Calendar.current.dateComponents([.year, .month, .day], from: d); return "\(c.year ?? 0)-\(c.month ?? 0)-\(c.day ?? 0)" }

    /// Today's goals for the selected person: the next batch of semi-automated sites and the email to the same sites.
    var dailyGoals: DailyGoals {
        let queue = semiQueue
        // A site a recent look found no listing on has nothing to do, so it is left out like one set aside.
        let attempts = progress.optOutAttempts, parked = progress.parkedSites().union(progress.notListedSites())
        // Nothing finished today means only the first batch can be real: a second one is taken only after finishing the first. A saved count or list of
        // kinds that says otherwise is left over from a bug (a new day's pick inherited an earlier day's batches) and would fill the day with other kinds.
        let first = DailyGoals.build(queue: queue, entries: directory, attempts: attempts, batches: 1, chosen: Array(dailyThemes.prefix(1)), parked: parked)
        if first.verifyDone == 0 { return first }
        return DailyGoals.build(queue: queue, entries: directory, attempts: attempts, batches: dailyBatches, chosen: dailyThemes, parked: parked)
    }

    /// Sites still waiting for the semi-automated step, and so how many days at one batch a day.
    var verifyRemaining: Int {
        let queued = Set(semiQueue); let parked = progress.parkedSites().union(progress.notListedSites()); let ids = Set(sites.entries(domains: queued).filter { !parked.contains($0.id) }.map(\.id))
        let byID = sites.byID; return ids.filter { !(byID[$0]?.isHandled(progress) ?? false) }.count
    }

    // MARK: Opt-out emails

    func wasEmailed(_ entryID: String) -> Bool {
        progress.optOutAttempts[entryID]?.contains { $0.outcome == "emailed" && Date().timeIntervalSince($0.date) < AutoOptOut.defaultMinInterval * 4 } ?? false
    }

    /// The phone's advertising ID, once read for an email in this run. Never stored.
    private(set) var emailAdID: String?

    /// One company: only the details its form (or its kind of company) needs. Several: the plain request with name, email and address.
    func emailBody(for batch: EmailBatch) -> String {
        guard let p = selectedPerson else { return "" }
        let who = EmailIdentity(person: p, formEmail: formEmail)
        return batch.body(for: who, details: emailDetails(for: batch), advertisingID: emailAdID)
    }

    /// What one company's email carries, or nil for a message to several companies.
    func emailDetails(for batch: EmailBatch) -> EmailDetails? {
        guard batch.entryIDs.count == 1, let entry = sites[id: batch.entryIDs[0]] else { return nil }
        return EmailDetails.needs(for: entry)
    }

    /// True when this message wants the advertising ID and the person has not yet been asked, so we explain first.
    func needsAdIDExplained(for batch: EmailBatch) -> Bool {
        emailDetails(for: batch)?.advertisingID == true && platform.advertisingIDNotYetAsked
    }

    /// The person chose to send without the advertising ID.
    func skipAdID() { emailAdID = nil }

    /// Reads the advertising ID for a message that wants it (Apple's prompt shows on the first time). Without permission the message goes without it.
    func loadAdID(for batch: EmailBatch) async {
        emailAdID = nil
        guard emailDetails(for: batch)?.advertisingID == true else { return }
        emailAdID = await platform.currentAdvertisingID()
    }

    /// Who a message goes to. One company: it is the To address and you are in Bcc for a copy. Many: you are To and every company is in Bcc, so none sees another.
    func recipients(for batch: EmailBatch) -> (to: [String], bcc: [String]) {
        if batch.addresses.count == 1 { return (batch.addresses, [formEmail].compactMap { $0 }) }
        return ([formEmail].compactMap { $0 }, batch.addresses)
    }

    /// The link that opens `app`'s compose screen with the message ready (see `recipients(for:)`).
    func composeURL(for batch: EmailBatch, app: MailApp) -> URL? {
        let r = recipients(for: batch)
        return app.composeURL(to: r.to.joined(separator: ","), bcc: r.bcc, subject: batch.subject, body: emailBody(for: batch))
    }

    /// The person tapped Send on the message: every site it covers is recorded as asked.
    func markEmailed(_ batch: EmailBatch) {
        household.mutateProgress(for: selectedID) { p in
            for id in batch.entryIDs { p.recordOptOutAttempt(OptOutAttempt(date: Date(), outcome: "emailed", detail: batch.address), site: id) }
        }
        save()
    }

    // MARK: Reviewing a run

    /// One site's result from the last run, with whether there is a screenshot to look at.
    struct ReviewItem: Identifiable, Equatable {
        let id: String            // directory entry id
        let domain: String
        let outcome: String       // submitted | submitted_email | challenged | rejected | failed
        let detail: String?
        let date: Date
        let hasScreenshot: Bool
        /// What the page said at the end of the attempt (`OptOutAttempt.pageSaid`), shown on the site's screen.
        var pageSaid: String? = nil
        /// Sent: confirmed by the site, or sent with no confirmation shown in time (that counts as sent too, decided 2026-11-24).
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

    /// Every site the last run tried for this person, the ones that need them first. Built from the saved history, so it is still there
    /// after the app is closed.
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

    /// The latest attempt that reached a site, as a review item (for its status page), or nil when none was recorded.
    func reviewItem(entryID id: String, for person: Person) -> ReviewItem? {
        guard let last = household.progress(for: person.id).optOutAttempts[id]?.filter({ $0.outcome != "emailed" }).max(by: { $0.date < $1.date }),
              let domain = sites[id: id]?.domain else { return nil }
        return ReviewItem(id: id, domain: domain, outcome: last.outcome, detail: last.detail, date: last.date, hasScreenshot: evidence.exists(person: person.id, site: id),
                          pageSaid: last.pageSaid)
    }

    func screenshot(for item: ReviewItem, person: Person) -> Data? { evidence.load(person: person.id, site: item.id) }

    /// The person looked at the screenshot and it does not show a finished request: the site is not counted as done and moves to a guide.
    func markLooksWrong(_ item: ReviewItem, for person: Person) {
        household.mutateProgress(for: person.id) { p in
            p.optOutAttempts[item.id, default: []].removeAll { $0.wasSubmitted && abs($0.date.timeIntervalSince(item.date)) < 1 }
            p.recordOptOutAttempt(OptOutAttempt(date: item.date.addingTimeInterval(1), outcome: "failed", detail: "you said the confirmation did not look right", source: OptOutAttempt.byPerson), site: item.id)
        }
        save()
    }

    /// The one way to run the automatic opt-out by hand: it works in the background and only reports the sites that need the person.
    func runAutomaticNow() {
        requireProfile { [self] in
            guard autoBusy == nil, let person = selectedPerson else { return }
            Task { await runAutoOptOut(for: person) }
        }
    }

    /// Of these sites, the ones with no request sent this period.
    func remainingDomains(of domains: Set<String>, for person: Person, now: Date = Date()) -> Set<String> {
        let entries = directory.filter { domains.contains($0.domain) }
        return Set(AutoOptOut.notSent(in: runPeriod(now: now), entries, progress: household.progress(for: person.id)).map(\.domain))
    }

    /// The sites a run of this kind sets out to do: the pass's own sites, and every site a full pass covers that no run has ever tried. A site never
    /// reached is never left for six months just because the next run is a repeat (a pass that was cut off and wrongly counted as finished once left
    /// about 300 sites that way); new sites in the directory are picked up the same way.
    func runDomains(for original: Person, kind: RunKind, now: Date = Date()) -> Set<String> {
        let progress = household.progress(for: original.id)
        let neverTried = Set(directory.filter { (progress.optOutAttempts[$0.id] ?? []).isEmpty }.map(\.domain))
        return backgroundDomains(for: original, kind: kind, now: now).union(backgroundDomains(for: original, kind: .full, now: now).intersection(neverTried))
    }

    /// How many sites "Run now" would really try for this person now: the run's sites not yet sent this period that its own rules do not leave alone.
    func runNowCount(for person: Person, now: Date = Date()) -> Int {
        willTry(remainingDomains(of: runDomains(for: person, kind: autoSettings.nextRunKind(now: now), now: now), for: person, now: now), for: person, now: now).count
    }

    /// Whether the person stopped the run; nothing starts by itself until they press Run now or Re-test all.
    var runStoppedByPerson: Bool { autoSettings.stoppedByPerson == true }

    /// Why a run leaves this site alone right now (covered by a platform request, marked not working, not listed there, sent recently, a detail missing),
    /// or nil when it would try it. The same check the run makes before each site (`AutoOptOut.precheck`).
    func skipReason(_ entry: DirectoryEntry, for original: Person, everySite: Bool = false, holds: [String: PlatformHold]? = nil, now: Date = Date()) -> String? {
        Self.skipReason(AutoOptOut.standIn(resolved(entry)), plans: fillPlans(for: original), progress: household.progress(for: original.id), everySite: everySite,
                        hold: (holds ?? self.holds(for: original, now: now))[entry.id], period: runPeriod(now: now), now: now)
    }

    /// The same, from values only, so the automatic opt-out page can work it out away from the main thread.
    nonisolated static func skipReason(_ e: DirectoryEntry, plans: FillPlans, progress: OptOutKitCore.Progress, everySite: Bool, hold: PlatformHold?, period: RunPeriod?, now: Date) -> String? {
        skipResult(e, plans: plans, progress: progress, everySite: everySite, hold: hold, period: period, now: now)?.label
    }

    /// Why a run would leave the site alone now, as a result (nil: it would try it).
    nonisolated static func skipResult(_ e: DirectoryEntry, plans: FillPlans, progress: OptOutKitCore.Progress, everySite: Bool, hold: PlatformHold?, period: RunPeriod?, now: Date) -> AutoOptOutResult? {
        AutoOptOut.precheck(entry: e, person: plans.person, progress: progress, now: now,
                            minInterval: everySite ? AutoOptOut.retestMinInterval : AutoOptOut.defaultMinInterval,
                            hold: hold, period: everySite ? nil : period, plans: plans).result
    }

    /// Of these sites, the ones a run would really try now.
    func willTry(_ domains: Set<String>, for original: Person, everySite: Bool = false, now: Date = Date()) -> Set<String> {
        let held = holds(for: original, now: now), plans = fillPlans(for: original), progress = household.progress(for: original.id), period = runPeriod(now: now)
        return Set(directory.filter { domains.contains($0.domain) }.filter {
            Self.skipReason(AutoOptOut.standIn(resolved($0)), plans: plans, progress: progress, everySite: everySite, hold: held[$0.id], period: period, now: now) == nil
        }.map(\.domain))
    }

    /// The selected person's first automatic pass is still to finish, so the semi-automated queue waits (see `AutoSettings.firstPassPending`).
    /// Not while the profile is incomplete: the run cannot start then, and the profile gate asks for what is missing.
    var waitingForFirstPass: Bool { autoSettings.firstPassPending && (selectedPerson.map(isReady) ?? false) }

    /// The official one-request service the selected person can use and has not made yet (California's DROP, for someone in California). It comes
    /// before the automatic pass: until it is made, every site it reaches is held, so the pass would leave them all alone. Nil for everyone it does
    /// not apply to: outside California DROP is not offered at all and holds nothing.
    var platformStep: PlanTask? {
        plan.flatMap(\.tasks).first { t in if case .platform = t.kind { return !isDone(t) } else { return false } }
    }

    /// The first automatic pass waits for the platform request (see `platformStep`).
    var firstPassWaitsForPlatform: Bool { autoSettings.firstPassPending && platformStep != nil }

    /// Re-tests every site that can be tried, now, whatever the schedule says. The usual schedule carries on from it (the next full re-test is counted from when this one finishes).
    func runFullRetestNow(submitter: FormSubmitter? = nil) {
        requireProfile { [self] in
            guard autoBusy == nil, let person = selectedPerson else { return }
            household.updateAuto { $0.startFullRetest() }
            save()
            Task { await runAutoOptOut(for: person, everySite: true, submitter: submitter) }
        }
    }

    /// Sites the person can finish with one tap each: their form is found, their details are on the profile, and nothing was sent
    /// in the last week. The app fills and sends each one once the person has solved its check.
    func assistedItems(for original: Person, now: Date = Date()) -> [AssistedRunner.Item] {
        guard isReady(original) else { return [] }
        let person = formPerson(original)
        let progress = household.progress(for: person.id)
        let holdMap = holds(for: original, now: now)
        return directory.filter(Self.inTestScope).map(resolved).compactMap { entry -> AssistedRunner.Item? in
            guard let form = entry.optOutForm else { return nil }
            let pre = AutoOptOut.precheck(entry: entry, person: person, progress: progress, now: now, hold: holdMap[entry.id])
            // A form that wants the person's own listing: the runner searches the site and has them pick it first.
            if case .needsYou? = pre.result, let plan = pre.plan, FormFiller.needsListing(form), let search = entry.listingSearchURL(for: person) {
                return AssistedRunner.Item(entry: entry, form: form, plan: plan, searchURL: search)
            }
            guard pre.result == nil, let plan = pre.plan else { return nil }
            return AssistedRunner.Item(entry: entry, form: form, plan: plan)
        }
    }

    /// Simulator work: with `-only-domains a.com,b.com` the semi-automated queue holds just those sites, as the automatic run does.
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

    /// The pages in the "tap to verify" task, ready for the visible runner. A placeholder plan stands in when the stored form's plan is
    /// not usable: the live page decides what is filled.
    func verifyItems(domains: [String], for original: Person) -> [AssistedRunner.Item] {
        guard isReady(original) else { return [] }
        let set = Set(domains), person = formPerson(original)
        let progress = household.progress(for: person.id)
        return directory.map(resolved).compactMap { entry -> AssistedRunner.Item? in
            guard set.contains(entry.domain) else { return nil }
            // No form at all, only an email address: shown one at a time with "no form exists, send an email instead".
            if entry.optOutForm == nil, entry.liveForm?.found != true, entry.contactEmail != nil {
                let page = entry.optOutURL ?? URL(string: "https://\(entry.domain)/")!
                let none = OptOutForm(page: page, method: "post", action: nil, fields: [], hops: 0)
                if progress.optOutAttempts[entry.id]?.contains(where: { $0.wasSubmitted && Date().timeIntervalSince($0.date) < AutoOptOut.defaultMinInterval }) == true { return nil }
                var item = AssistedRunner.Item(entry: entry, form: none, plan: FillPlan(values: [], verdict: .ready)); item.emailOnly = true
                return item
            }
            // A form the crawl could not read but a real page load found: the live page decides what is filled, so a stand-in form is enough.
            guard let form = entry.optOutForm ?? (entry.liveForm?.page.flatMap(URL.init(string:)) ?? entry.optOutURL).map({ OptOutForm(page: $0, method: "post", action: nil, fields: [], hops: 1) }) else { return nil }
            // Shown in the person's language when the site offers its opt-out page in it; the original page is the fallback.
            var shown = form, fallback: OptOutForm?
            if let local = Regions.localizedPage(for: entry, language: Loc.language, country: ownerCountry), local != form.page {
                fallback = form
                shown = OptOutForm(page: local, method: form.method, action: nil, fields: [], hops: form.hops)
            }
            if progress.optOutAttempts[entry.id]?.contains(where: { $0.wasSubmitted && Date().timeIntervalSince($0.date) < AutoOptOut.defaultMinInterval }) == true { return nil }
            let plan = AutoOptOut.precheck(entry: entry, person: person, progress: progress, now: Date()).plan ?? FillPlan(values: [], verdict: .ready)
            let search = FormFiller.needsListing(form) ? entry.listingSearchURL(for: person) : nil
            return AssistedRunner.Item(entry: entry, form: shown, plan: plan, fallbackForm: fallback, searchURL: search)
        }
    }

    /// The person reported a problem with a site (broken link, gated by something else, blocked them). Queues leave it alone for a month.
    func reportIssue(_ kind: IssueKind, site: String) {
        household.mutateProgress(for: selectedID) { $0.reportIssue(kind, site: site); $0.skipSite(site, reason: .notWorking) }
        save()
    }

    /// The person says a site is done (they did it another way, or a confirmation was missed). Counts like any request that went through.
    func markSiteDone(_ site: String) {
        household.mutateProgress(for: selectedID) { $0.recordOptOutAttempt(OptOutAttempt(date: Date(), outcome: "submitted", detail: AppModel.markedByHand, source: OptOutAttempt.byPerson), site: site) }
        save()
    }
    /// Takes back a "done" the person set by hand (not one the app sent).
    func unmarkSiteDone(_ site: String) {
        household.mutateProgress(for: selectedID) { $0.optOutAttempts[site]?.removeAll { $0.detail == AppModel.markedByHand } }
        save()
    }
    static let markedByHand = "marked done by you"
    func wasMarkedByHand(_ site: String) -> Bool { progress.optOutAttempts[site]?.last?.detail == AppModel.markedByHand }

    // MARK: Skipped sites

    /// Sets a site aside: it leaves today's batch (the next site takes its place) and comes back after a week with a reminder. Skipping it a
    /// second time can be for good.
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

    /// Sites set aside and not finished since, with when each returns (nil: for good, or already back).
    var skippedSites: [(entry: DirectoryEntry, skip: SiteSkip, returns: Date?, forever: Bool)] {
        let byID = sites.byID
        let p = progress
        return p.skippedSites().compactMap { id in
            guard let e = byID[id], let skip = p.lastSkip(id) else { return nil }
            return (e, skip, p.skipReturns(id), p.isSkippedForever(id))
        }.sorted { $0.skip.date > $1.skip.date }
    }
    /// How many skipped sites have waited their week and are ready to be tried again.
    var skippedDueCount: Int { progress.skippedDue().count }

    func activeIssue(for site: String) -> SiteIssue? { progress.activeIssue(for: site) }

    // MARK: Healing moved links

    /// The directory entry with any link the app healed on this device swapped in, so every flow uses the working address.
    func resolved(_ entry: DirectoryEntry) -> DirectoryEntry {
        var e = entry
        if let healed = household.healedLink(for: entry.id) { e.optOutForm = healed.form; e.optOutURL = healed.form.page }
        // Someone outside the US is sent to the broker's own site for their country when it has one, and its form is found on the live page.
        if let site = Regions.regionalSite(for: entry, country: ownerCountry), let page = (site.privacyPage ?? site.url) as String?, URL(string: page) != nil {
            e.optOutForm = nil; e.optOutURL = URL(string: page)
            e.liveForm = LiveFormCheck(checked: e.liveForm?.checked ?? "", found: site.hasForm ?? false, page: page, blockers: [])
            e.runCheck = nil
        }
        return e
    }

    func healedLink(for siteID: String) -> HealedLink? { household.healedLink(for: siteID) }

    /// The address to use for a site's opt-out page: a link the app healed on this device, else the recorded one.
    func effectiveURL(for entry: DirectoryEntry) -> URL? {
        // The page in the person's language when the site has one, else the recorded address.
        household.healedLink(for: entry.id)?.form.page ?? Regions.localizedPage(for: entry, language: Loc.language, country: ownerCountry) ?? entry.optOutForm?.page ?? entry.optOutURL
    }
    func effectiveURL(for broker: Broker) -> URL? { household.healedLink(for: broker.id)?.form.page ?? broker.steps.compactMap(\.open).first }

    func makeInspector() -> PageInspector {
        platform.makeInspector()
    }

    /// Looks for a site's current opt-out form by crawling from its home page, and remembers it on this device. Sends nothing
    /// anywhere and uses no personal data. Returns the new link, or nil if none was found.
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
    /// Lets a test put its own page behind the guide (for example one that can never send).
    var guidedPageMakerOverride: GuidedPageMaker?
    #endif

    func makeGuidedPageMaker() -> GuidedPageMaker {
        #if DEBUG
        if let override = guidedPageMakerOverride { return override }
        #endif
        return platform.makeGuidedPageMaker()
    }

    /// A guided runner for a hand-written broker flow, resuming at the first step not yet done.
    func guidedRunner(for broker: Broker) -> GuidedRunner? {
        guard let selected = selectedPerson, isReady(selected) else { return nil }
        let person = formPerson(selected)
        if let listing = listingRunner(for: broker, person: person) { return listing }
        var plan = GuidedPlanner.plan(for: broker)
        if let healed = household.healedLink(for: broker.id), let first = plan.steps.firstIndex(where: { if case .openPage = $0.action { return true } else { return false } }) {
            plan.steps[first].action = .openPage(healed.form.page)         // the first page moved: use where it went
        }
        let done = (0..<broker.steps.count).first { !progress.isStepDone(broker.id, $0) } ?? 0
        return GuidedRunner(plan: plan, resumeAt: done, person: person, page: makeGuidedPageMaker().make(),
                            onStepCompleted: { [weak self] i in self?.complete(broker, step: i) },
                            onIssue: { [weak self] kind in self?.reportIssue(kind, site: broker.id) },
                            healer: { [weak self] in await self?.healLink(for: broker)?.form.page })
    }

    /// Semi-automated flow for a hand-written broker whose own opt-out form wants the person's listing (Spokeo): the app searches
    /// for them, they pick their listing, the app fills in and sends, they clear the check. Nil when that does not apply.
    private func listingRunner(for broker: Broker, person: Person) -> GuidedRunner? {
        guard let entry = Directory.entry(for: broker, in: directory).map(resolved), let form = entry.optOutForm,
              FormFiller.needsListing(form), let search = entry.listingSearchURL(for: person) else { return nil }
        let plan = GuidedPlanner.listingPlan(for: entry, search: search)
        let values = FormFiller.plan(for: form, signals: entry.signals, person: person).values
        let emailStep = broker.steps.firstIndex { $0.waitForEmail != nil } ?? broker.steps.count
        return GuidedRunner(plan: plan, person: person, fillValues: values, page: makeGuidedPageMaker().make(),
                            onStepCompleted: { [weak self] i in
                                // The plan's last step is sending; the broker steps before its email wait are done then, the rest after the email.
                                guard let self else { return }
                                if plan.steps.indices.contains(i), case .send = plan.steps[i].action { for k in 0..<emailStep { self.complete(broker, step: k) } }
                                else if i >= plan.steps.count { for k in emailStep..<broker.steps.count { self.complete(broker, step: k) } }
                            },
                            onSent: { [weak self] result in self?.recordAssisted(entry, result, for: person) },
                            onIssue: { [weak self] kind in self?.reportIssue(kind, site: broker.id) },
                            healer: { [weak self] in await self?.healLink(for: broker)?.form.page })
    }

    /// A guided runner for a directory site: the app fills and sends the form, the person clears what only they can.
    func guidedRunner(for original: DirectoryEntry) -> GuidedRunner? {
        guard let selected = selectedPerson, isReady(selected) else { return nil }
        let person = formPerson(selected)
        let entry = resolved(original)
        let plan: GuidedPlan
        if let form = entry.optOutForm, FormFiller.needsListing(form), let search = entry.listingSearchURL(for: person) {
            plan = GuidedPlanner.listingPlan(for: entry, search: search)
        } else {
            plan = GuidedPlanner.plan(for: entry)
        }
        let values: [FieldValue] = entry.optOutForm.map { FormFiller.plan(for: $0, signals: entry.signals, person: person).values } ?? []
        return GuidedRunner(plan: plan, person: person, fillValues: values, page: makeGuidedPageMaker().make(),
                            onSent: { [weak self] result in self?.recordAssisted(entry, result, for: person) },
                            onIssue: { [weak self] kind in self?.reportIssue(kind, site: entry.id) },
                            healer: { [weak self] in await self?.healLink(for: original)?.form.page })
    }

    /// A result from the Solve-and-send screen: remembered like any other automatic attempt.
    func recordAssisted(_ entry: DirectoryEntry, _ result: AutoOptOutResult, for person: Person) {
        household.mutateProgress(for: person.id) { p in
            if var attempt = AutoOptOut.attempt(for: result, now: Date()) { attempt.source = OptOutAttempt.byPerson; p.recordOptOutAttempt(attempt, site: entry.id) }
            // A page that would not load is skipped: it leaves today's batch and comes back in a week (the failure is not held against the site's method).
            if case .needsYou(let why) = result, why == AssistedRunner.unloadable || why == AssistedRunner.noForm { p.skipSite(entry.id, reason: .skipped) }
        }
        var rows = optOutRun[person.id] ?? []
        rows.removeAll { $0.id == entry.id }
        rows.append(AutoOptOutRow(id: entry.id, domain: entry.domain, result: result))
        optOutRun[person.id] = rows
        save()
        refreshActivityCountsSoon()
    }

    /// Runs whatever is due: the daily scan and the weekly opt-out, for everyone in the family. Does nothing until the person has said yes.
    /// `resume`: the person said to carry on with a run that stopped (`resumeRun`); a stopped run never carries on otherwise.
    func runDueAutomation(now: Date = Date(), resume: Bool = false) async {
        // Not while the person is still filling in their profile: the run would start before they finish adding previous addresses.
        guard storageProblem == nil, autoBusy == nil, !showProfileGate else { return }
        let settings = household.autoSettings
        if settings.scanDue(now: now) {
            autoBusy = "scan"
            for person in people where person.canBeSearched() && isReady(person) { await scanExposure(for: person) }
            household.updateAuto { $0.lastScan = now }
            save()
            autoBusy = nil
        }
        // Due on schedule, or a run that was cut off (the app was closed or suspended) and still has sites left.
        // A new person in California makes their DROP request first; the first pass starts once it is made (it would hold back every site DROP reaches).
        if firstPassWaitsForPlatform { NSLog("OptOutRun: the first pass waits for the platform request") }
        else if household.autoSettings.startsByItself(now: now) || (resume && household.autoSettings.resumable) {
            NSLog("OptOutRun: starting a run (carried on=%d)", resume ? 1 : 0)
            beginOptOutRun(total: 0, useContinued: true)
            for person in people where isReady(person) { await runAutoOptOut(for: person) }
            endOptOutRun(interrupted: runCutOff)
        }
        platform.scheduleAutomation(autoSettings)
    }

    // MARK: Terms on the person's behalf (off unless reviewed paragraphs exist AND the person approved this list version)

    var termsApproval: TermsApproval? { household.termsApproval }
    var consentLog: [ConsentLogEntry] { household.consentLog }
    var termsReviewedCount: Int { termsLibrary?.reviewedCount ?? 0 }
    var termsActive: Bool {
        guard let lib = termsLibrary, lib.reviewedCount > 0, let a = termsApproval else { return false }
        return a.libraryVersion == lib.version
    }

    func approveTerms() {
        guard let lib = termsLibrary, lib.reviewedCount > 0 else { return }
        household.approveTerms(libraryVersion: lib.version)
        save()
    }

    func revokeTerms() { household.revokeTermsApproval(); save() }

    /// An update brought a terms list the person has not answered: they allowed or declined an earlier one, so the app asks again the first time it is opened
    /// after the update (RootView), with Accept and Deny. Someone who never answered is not asked; the switch in Settings stays where it was.
    var termsNeedAnswer: Bool {
        guard let lib = termsLibrary, lib.reviewedCount > 0 else { return false }
        if let a = termsApproval { return a.libraryVersion != lib.version }
        if let declined = household.termsDeclinedVersion { return declined != lib.version }
        return false
    }

    /// No to the list an update brought: off, and not asked again until another list ships.
    func declineTerms() {
        guard let lib = termsLibrary else { return }
        household.declineTerms(libraryVersion: lib.version)
        save()
    }

    /// The policy handed to the web view, or nil when nothing may be accepted.
    func makeTermsPolicy() -> TermsPolicy? {
        guard termsActive, let lib = termsLibrary else { return nil }
        return platform.makeTermsPolicy(library: lib, approval: termsApproval) { [weak self] entry in
            Task { @MainActor in self?.household.logConsent(entry); self?.save() }
        }
    }

    /// Searches every directory site that can be checked automatically for one person. Read-only.
    func scanExposure(for person: Person, fetcher: PageFetcher? = nil) async {
        guard scanProgress == nil, person.canBeSearched() else { return }
        let total = ExposureScan.scannable(directory).count
        scanProgress = (0, total)
        defer { scanProgress = nil }
        // Sites whose results are built by JavaScript are read through the hidden web view; everything else through plain requests.
        let fetchers = platform.makeScanFetchers(termsPolicy: makeTermsPolicy())
        let useFetcher: PageFetcher = fetcher ?? fetchers.plain
        let browser: PageFetcher? = fetchers.browser
        let results = await ExposureScan(fetcher: useFetcher, browserFetcher: browser).run(directory, for: person) { [weak self] done, total in
            Task { @MainActor in self?.scanProgress = (done, total) }
        }
        exposure[person.id] = results
        household.mutateProgress(for: person.id) { p in
            for r in results where r.outcome.result.isConclusive { p.recordSiteCheck(r.outcome.result, site: r.entry.id, source: .automatic) }
        }
        save()
    }

    /// One-off "does this site have my data?" scan. It searches the broker the same way a re-check does,
    /// records nothing and submits nothing.
    func scan(_ broker: Broker, for person: Person, fetcher: PageFetcher = URLSessionFetcher()) async -> CheckOutcome {
        await Rechecker(fetcher: fetcher).check(broker, for: person)
    }

    /// Runs any automatic checks that are due, records the results and tells the user what changed.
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

    func reset(_ broker: Broker) {
        household.mutateProgress(for: selectedID) { $0.reset(broker.id) }
        save()
    }

    @discardableResult
    func addPerson(named name: String, relationship: Relationship = .otherFamily) -> Person? {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        let person = Person(displayName: trimmed, relationship: relationship,
                            names: [NameEntry(kind: .legal, name: trimmed)])
        household.add(person)
        selectedID = person.id
        save()
        return person
    }

    func update(_ person: Person) {
        household.update(person)
        save()
    }

    /// Deletes the person's profile and progress. The last remaining person cannot be removed.
    func remove(_ id: UUID) {
        guard household.people.count > 1 else { return }
        household.remove(id)
        evidence.removeAll(person: id)
        if selectedID == id { selectedID = household.people[0].id }
        save()
    }

    /// Marks everything shown so far as seen. A fresh install and an update both end up here.
    func finishAnnouncements() {
        defaults.set(Announcements.newestID(catalog), forKey: Self.seenKey)
        pending = .nothing
    }

    func showWalkthrough() { pending = .walkthrough }

    /// Sites we know about but have no step-by-step flow for yet.
    var unguidedSites: [DirectoryEntry] { Directory.unguided(directory, brokers: brokers) }

    var sharedEmails: Set<String> { household.sharedEmails }

    func select(_ id: UUID) { if household.people.contains(where: { $0.id == id }) { selectedID = id } }

    /// The user chose to discard unreadable data and start over.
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

    /// The phone was unlocked (or the app came to the front, which means it is): profiles that could not be opened while it was locked are opened
    /// now, and a save that had to wait is written.
    func protectedDataAvailable() {
        (defaults as? StoredPreferences)?.reload()          // the preferences work in memory until the database can be opened
        if loadWaitsForUnlock {
            do {
                let saved = try store.load()
                loadWaitsForUnlock = false
                var loaded = saved ?? Household()
                if loaded.people.isEmpty { loaded.add(Person(displayName: "Me", relationship: .me)) }
                household = loaded
                selectedID = loaded.people[0].id
                storageProblem = nil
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
        offerToResume()          // the phone was locked when the app came back: the question waited for the profiles to open
    }

    #if DEBUG
    /// Tests: a save is waiting for the unlock.
    var savePendingUnlock: Bool { saveWaitsForUnlock }
    #endif

    /// Encrypting and writing the household takes a moment, so it runs off the main thread, one write at a time and in order. A failure is shown when it comes back.
    private let saveQueue = DispatchQueue(label: "dev.optoutkit.save", qos: .utility)
    /// Waits until every save started so far has been written (saves run in the background). Tests read the file straight after a change.
    func flushSaves() { saveQueue.sync {} }

    private func save() {
        guard storageProblem == nil else { return }
        let snapshot = household, store = store
        // A save asked for as the app is closing must finish: iOS is told the app still has work to do until the file is written.
        let platform = self.platform
        let background = BackgroundTaskBox()
        background.id = platform.beginBackgroundTask("save-profile") { Task { @MainActor in platform.endBackgroundTask(background.id); background.id = 0 } }
        saveQueue.async { [weak self] in
            do { try store.save(snapshot) } catch where StorageError.isLocked(error) {
                // The phone is locked and its files closed: not a fault. Written again at the unlock, with everything that changed in between.
                NSLog("Storage: save waits for the unlock")
                DispatchQueue.main.async { self?.saveWaitsForUnlock = true }
            } catch {
                DispatchQueue.main.async { self?.storageProblem = Loc.f("Could not save: %@", error) }
            }
            DispatchQueue.main.async { if background.id != 0 { platform.endBackgroundTask(background.id); background.id = 0 } }
        }
    }
}

/// A background task's number, shared between the save and the code that ends it.
final class BackgroundTaskBox: @unchecked Sendable { var id = 0 }
