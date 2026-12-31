import Foundation
import OptOutKitCore

/// The automatic run as one file the person can hand to whoever is helping them (Activity page, "Export this run"): every site the run deals with, its
/// group and the reason shown on the page, its recent attempts with what the page said, its latest search, and the screenshot kept for it. Built in memory
/// and given to the system share sheet; the app sends it nowhere and writes no file (docs/PRINCIPLES.md 2, docs/STORAGE.md). It holds the person's details
/// as the sites showed them, which the page says before it is shared.
struct RunExport: Codable, Equatable {
    struct Attempt: Codable, Equatable {
        let date: Date
        let outcome: String
        let detail: String?
        let pageSaid: String?
    }
    struct Search: Codable, Equatable {
        let date: Date
        let result: String
        let source: String
    }
    struct Site: Codable, Equatable {
        /// Its place in the export, which starts its screenshot's file name.
        let n: Int
        let id: String
        let domain: String
        /// The Activity page's group (`ActivityGroup`: needsYou, sent, noAction, earlier, notTried) and its line under the site.
        let group: String
        let status: String
        let optOutURL: String?
        let formPage: String?
        /// The latest attempts, oldest first (at most `attemptsKept`).
        let attempts: [Attempt]
        let lastSearch: Search?
        /// The screenshot's file name in the archive, or nil when none was kept.
        let screenshot: String?
        /// When it was taken. An attempt given up before sending keeps no picture, so the one here may be from an earlier attempt: compare with the attempts.
        let screenshotTaken: Date?
    }

    let app: String
    let build: String
    let exported: Date
    let runStarted: Date?
    let lastRun: Date?
    let periodStart: Date?
    let periodEnd: Date?
    /// How many sites are in each group.
    let counts: [String: Int]
    /// What the run tried since it was last started or carried on (`activityPage`'s `runCounts`): the page's "This run" row.
    let countsThisRun: [String: Int]
    let thisRunStarted: Date?
    /// The same groups over every run of this period, each site once (`AppModel.periodPage`): the page's "This period so far" row.
    let countsThisPeriod: [String: Int]
    let sites: [Site]
    /// Why the run last paused, when it has not finished (`AutoSettings.pauseReason`).
    let pausedAt: Date?
    let pauseReason: String?
    /// What happened to the run as it went, from its start (`RunLog`): starts and ends, the app leaving and coming back, iOS's background time, pauses, and each
    /// site's result with whether the app was on screen and, for a site given up, the step it was on.
    let log: [RunLogEntry]

    static let attemptsKept = 10
    /// The page's order: moved to semi-automatic, sent, no action needed, handled previously, still to do; by domain within each.
    static let groupOrder: [ActivityGroup] = [.needsYou, .sent, .noAction, .earlier, .notTried, .notListed]

    static let readme = """
    Exnay run export

    run.json lists every site the automatic run deals with, in the order of the Activity page: moved to semi-automatic ("needsYou"), sent by this run
    ("sent"), no action needed ("noAction": not listed, only for other people, covered by another request, set aside), handled previously ("earlier": sent
    by an earlier run this period) and still to do ("notTried"). For each: its group and the line the page shows, its opt-out page, its latest attempts (outcome, detail, and what the page said),
    its latest search, and "screenshot", the picture in this archive of what the site showed at the end of an attempt (null when none was kept), with
    "screenshotTaken": an attempt given up before sending keeps no picture, so the one here can be from an earlier attempt.
    "countsThisPeriod" is each group over every run of the period, each site once, as the page's "This period so far" row shows it; "countsThisRun" is
    what the run tried since it was last started or carried on ("thisRunStarted"), the page's "This run" row, each part of the period's same count.
    "log" is what happened to the run as it went: when it started, paused and ended and why, when the app left the screen and came back, and each site's
    result with whether the app was on screen (and, for a site given up, the step it was on).

    This file holds your details as the sites showed them. The app made it only because you asked, and sent it nowhere: it goes only where you share it.
    """
}

extension AppModel {
    /// The export of `person`'s run as a zip (`StoredZip`): run.json, README.txt and one JPEG per site with a screenshot. The groups are worked out and the
    /// archive built away from the main thread; the sealed screenshots are read here.
    func runExport(for person: Person, now: Date = Date()) async -> Data {
        let inputs = activityInputs(for: person, now: now)
        let (page, thisPeriod) = await Task.detached(priority: .userInitiated) { (AppModel.activityPage(inputs), AppModel.periodPage(inputs)) }.value
        let files = runExportFiles(for: person, rows: page.rows, thisPeriod: thisPeriod, runCounts: page.runCounts, now: now)
        return await Task.detached(priority: .userInitiated) { StoredZip.make(files, date: now) }.value
    }

    /// The files of the export, in the archive's order: run.json, README.txt, then the screenshots.
    func runExportFiles(for person: Person, rows: [ActivityRow], thisPeriod: [ActivityRow]? = nil, runCounts: [ActivityGroup: Int]? = nil, now: Date = Date()) -> [(name: String, data: Data)] {
        let progress = household.progress(for: person.id)
        let order = Dictionary(uniqueKeysWithValues: RunExport.groupOrder.enumerated().map { ($1, $0) })
        let sorted = rows.sorted { (order[$0.group] ?? 9, $0.domain) < (order[$1.group] ?? 9, $1.domain) }
        var pictures: [(name: String, data: Data)] = []
        var listed: [RunExport.Site] = []
        for (i, row) in sorted.enumerated() {
            let n = i + 1
            var shot: String?
            if let jpeg = evidence.load(person: person.id, site: row.id) {
                shot = StoredZip.safeName(String(format: "%03d-%@.jpg", n, row.domain))
                pictures.append((shot!, jpeg))
            }
            let entry = sites[id: row.id]
            let attempts = (progress.optOutAttempts[row.id] ?? []).sorted { $0.date < $1.date }.suffix(RunExport.attemptsKept)
                .map { RunExport.Attempt(date: $0.date, outcome: $0.outcome, detail: $0.detail, pageSaid: $0.pageSaid) }
            let search = progress.latestSiteCheck(row.id).map { RunExport.Search(date: $0.date, result: $0.result.rawValue, source: $0.source.rawValue) }
            listed.append(RunExport.Site(n: n, id: row.id, domain: row.domain, group: row.group.rawValue, status: row.line,
                                         optOutURL: entry?.optOutURL?.absoluteString, formPage: entry?.optOutForm?.page.absoluteString,
                                         attempts: Array(attempts), lastSearch: search, screenshot: shot,
                                         screenshotTaken: shot == nil ? nil : evidence.taken(person: person.id, site: row.id)))
        }
        let period = runPeriod(now: now)
        let counts = Dictionary(grouping: rows, by: \.group.rawValue).mapValues(\.count)
        let fallbackInputs = (runCounts == nil || thisPeriod == nil) ? activityInputs(for: person, now: now) : nil
        let countsThisRun = (runCounts ?? AppModel.activityPage(fallbackInputs!).runCounts).reduce(into: [:]) { $0[$1.key.rawValue] = $1.value }
        let countsThisPeriod = AppModel.groupCounts(thisPeriod ?? AppModel.periodPage(fallbackInputs!)).reduce(into: [:]) { $0[$1.key.rawValue] = $1.value }
        let export = RunExport(app: "Exnay", build: Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "", exported: now,
                               runStarted: autoSettings.runStarted, lastRun: autoSettings.lastOptOut, periodStart: period?.start, periodEnd: period?.end,
                               counts: counts, countsThisRun: countsThisRun,
                               thisRunStarted: autoSettings.thisRunStarted, countsThisPeriod: countsThisPeriod, sites: listed, pausedAt: autoSettings.pausedAt, pauseReason: autoSettings.pauseReason,
                               log: currentRunLog().since(autoSettings.runStarted))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let json = (try? encoder.encode(export)) ?? Data()
        return [("run.json", json), ("README.txt", Data(RunExport.readme.utf8))] + pictures
    }
}
