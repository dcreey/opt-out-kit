import XCTest
import OptOutKitCore
@testable import AssistedRunLogic

private struct CountingSubmitter: FormSubmitter {
    let box: CallBox
    func submit(_ form: OptOutForm, plan: FillPlan, dryRun: Bool) async -> SubmitOutcome {
        box.calls += 1
        return dryRun ? .filledNotSubmitted : .submitted(awaitingEmail: false)
    }
}
private final class CallBox: @unchecked Sendable { var calls = 0 }

@MainActor
final class AutoProtectionTests: XCTestCase {
    private func model() -> AppModel {
        AppModel(store: HouseholdStore(url: FileManager.default.temporaryDirectory.appendingPathComponent("ook-\(UUID()).sealed"), keys: FixedKey()),
                 defaults: UserDefaults(suiteName: "ook.test.\(UUID())")!)
    }
    private func withProfile(_ m: AppModel) throws -> Person {
        var me = try XCTUnwrap(m.selectedPerson)
        me.names = [NameEntry(kind: .legal, name: "Pat Example")]; me.birthdate = "1985-03-14"
        me.emails = ["pat@example.com"]
        me.addresses = [Address(street: "1 Main St", city: "Springfield", state: "IL", zip: "62701")]
        m.update(me)
        m.setContactEmail("pat@example.com")
        return me
    }

    /// The automatic page shows the current run only: what an earlier run sent or failed is not in its groups once a new run has started. "Every site, all runs"
    /// combines them: a site sent in any run is sent there, one that was tried and never sent needs the person.
    func testTheAutomaticPageShowsOnlyTheCurrentRunAndAllRunsCombinesThem() throws {
        let m = model()
        let me = try withProfile(m)
        let ids = m.automaticSites(for: me).prefix(3).map(\.id)
        XCTAssertEqual(ids.count, 3)
        let (a, b, c) = (ids[0], ids[1], ids[2])
        let earlier = Date().addingTimeInterval(-3 * 86_400), started = Date().addingTimeInterval(-3600), now = Date().addingTimeInterval(-60)
        m.recordAttemptForTesting(OptOutAttempt(date: earlier, outcome: "submitted", source: OptOutAttempt.automatic), site: a)          // the last run sent a
        m.recordAttemptForTesting(OptOutAttempt(date: earlier, outcome: "challenged", detail: "a check"), site: b)
        m.recordAttemptForTesting(OptOutAttempt(date: now, outcome: "failed", detail: "no form"), site: c)          // this run: c did not go through
        m.setRunStartedForTesting(started)
        let current = Dictionary(m.activityRows(for: me).map { ($0.id, $0.group) }, uniquingKeysWith: { x, _ in x })
        XCTAssertEqual(current[c], .needsYou, "this run's result is shown")
        XCTAssertNotEqual(current[a], .sent, "the earlier run's send is not this run's")
        XCTAssertNotEqual(current[b], .needsYou, "nor its check")
        XCTAssertEqual(current.values.filter { $0 == .sent }.count, 0, "nothing was sent in this run yet")

        let all = Dictionary(m.allRunsRows(for: me).map { ($0.id, $0) }, uniquingKeysWith: { x, _ in x })
        XCTAssertEqual(all[a]?.group, .sent); XCTAssertEqual(all[b]?.group, .needsYou); XCTAssertEqual(all[c]?.group, .needsYou)
        XCTAssertTrue(all[a]?.line.contains("once") == true, "\(all[a]?.line ?? "")")
        // In the automatic page's words (decided 2026-11-24): tried and never sent is moved to semi-automatic, with how often it was tried.
        XCTAssertEqual(all[b]?.line.hasPrefix("Tried once, never sent: "), true, all[b]?.line ?? "")
        XCTAssertTrue(m.allRunsRows(for: me).allSatisfy { [.needsYou, .sent, .noAction, .notTried].contains($0.group) }, "only the four groups of every run")
        XCTAssertTrue(m.allRunsRows(for: me).contains { $0.group == .notTried }, "sites no run has reached are still to do")
    }

    /// The automatic page's counts: a row for this run and one below for every run of this period, each site once and in one count only (decided 2026-11-27:
    /// every site is sent again each period, so a send from an earlier period is not counted). Worked out from the same plain inputs away from the main
    /// thread, and the export carries them too.
    func testThePeriodsCountsHoldEverySiteOnceAndNothingSentInAnEarlierPeriod() throws {
        let m = model()
        let me = try withProfile(m)
        m.startPeriodForTesting()          // the period began yesterday
        let ids = m.automaticSites(for: me).prefix(5).map(\.id)
        XCTAssertEqual(ids.count, 5)
        let lastPeriod = Date().addingTimeInterval(-3 * 86_400), earlierRun = Date().addingTimeInterval(-12 * 3600)
        let started = Date().addingTimeInterval(-3600), now = Date().addingTimeInterval(-60)
        m.recordAttemptForTesting(OptOutAttempt(date: lastPeriod, outcome: "submitted", source: OptOutAttempt.automatic), site: ids[0])          // sent in the last period only
        m.recordAttemptForTesting(OptOutAttempt(date: earlierRun, outcome: "submitted", source: OptOutAttempt.automatic), site: ids[1])          // an earlier run this period sent it...
        m.recordAttemptForTesting(OptOutAttempt(date: earlierRun, outcome: "challenged", detail: "a check"), site: ids[2])
        m.recordAttemptForTesting(OptOutAttempt(date: earlierRun, outcome: "submitted", source: OptOutAttempt.automatic), site: ids[4])
        m.setRunStartedForTesting(started)
        m.recordAttemptForTesting(OptOutAttempt(date: now, outcome: "submitted", source: OptOutAttempt.automatic), site: ids[1])          // ...and this run sent it again
        m.recordAttemptForTesting(OptOutAttempt(date: now, outcome: "submitted", source: OptOutAttempt.automatic), site: ids[3])
        m.recordAttemptForTesting(OptOutAttempt(date: now, outcome: "challenged", detail: "a check"), site: ids[4])          // sent this period, stopped this run
        let inputs = m.activityInputs(for: me)
        let current = AppModel.groupCounts(AppModel.activityPage(inputs).rows)
        let periodRows = AppModel.periodPage(inputs), period = AppModel.groupCounts(periodRows)
        let group = Dictionary(periodRows.map { ($0.id, $0.group) }, uniquingKeysWith: { x, _ in x })
        XCTAssertEqual(current[.sent], 2, "this run sent two")
        XCTAssertEqual(current[.needsYou], 1, "and a check stopped one")
        XCTAssertEqual(period[.sent], 3, "this period sent three different sites: the one sent twice counts once")
        XCTAssertNotEqual(group[ids[0]], .sent, "a send from the last period is not this period's: it is sent again")
        XCTAssertEqual(group[ids[4]], .sent, "sent this period and stopped by a check later: sent, not needing the person as well")
        XCTAssertEqual(group[ids[2]], .needsYou, "an earlier run's check this period still needs the person")
        XCTAssertEqual(Set(periodRows.map(\.id)).count, periodRows.count, "each site once")
        XCTAssertEqual(period.values.reduce(0, +), periodRows.count, "so the groups add up to the sites")

        let files = m.runExportFiles(for: me, rows: m.activityRows(for: me))
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let export = try decoder.decode(RunExport.self, from: try XCTUnwrap(files.first?.data))
        XCTAssertEqual(export.countsThisPeriod["sent"], 3)
        XCTAssertEqual(export.counts["sent"], 2)
    }

    /// "This run" counts only what was tried since the run was last started or carried on, and each of its counts is part of the same "This period so far"
    /// count (decided 2026-11-28: after Run now carried a pass on, the top row still said 183 needing you, above the period's 168).
    func testThisRunsCountsArePartOfThePeriodsAndStartAtZeroWhenARunIsCarriedOn() throws {
        let m = model()
        let me = try withProfile(m)
        m.startPeriodForTesting()
        let ids = m.automaticSites(for: me).prefix(6).map(\.id)
        XCTAssertEqual(ids.count, 6)
        let lastPeriod = Date().addingTimeInterval(-3 * 86_400), earlier = Date().addingTimeInterval(-12 * 3600)
        m.recordAttemptForTesting(OptOutAttempt(date: lastPeriod, outcome: "challenged", detail: "a reCAPTCHA checkbox"), site: ids[0])   // an old human check
        m.recordAttemptForTesting(OptOutAttempt(date: earlier, outcome: "challenged", detail: "a reCAPTCHA checkbox"), site: ids[1])      // a check earlier this pass
        m.recordAttemptForTesting(OptOutAttempt(date: earlier, outcome: "submitted", source: OptOutAttempt.automatic), site: ids[2])                                        // sent earlier this period
        m.updateAutoForTesting { $0.passStarted = earlier.addingTimeInterval(-60); $0.passKind = .full; $0.runStarted = $0.passStarted; $0.thisRunStarted = $0.passStarted }
        XCTAssertEqual(AppModel.activityPage(m.activityInputs(for: me)).runCounts[.needsYou], 1, "the pass so far")
        m.updateAutoForTesting { $0.thisRunStarted = Date().addingTimeInterval(-600) }          // Run now carries the pass on
        func pages() -> (run: [ActivityGroup: Int], period: [ActivityGroup: Int]) {
            let i = m.activityInputs(for: me)
            return (AppModel.activityPage(i).runCounts, AppModel.groupCounts(AppModel.periodPage(i)))
        }
        XCTAssertEqual(pages().run.values.reduce(0, +), 0, "carried on, the run has tried nothing yet: every count is zero")
        let now = Date().addingTimeInterval(-60)
        m.recordAttemptForTesting(OptOutAttempt(date: now, outcome: "submitted", source: OptOutAttempt.automatic), site: ids[3])
        m.recordAttemptForTesting(OptOutAttempt(date: now, outcome: "failed", detail: "no confirmation and the form stayed"), site: ids[4])
        m.recordAttemptForTesting(OptOutAttempt(date: now, outcome: "not_listed"), site: ids[5])
        m.recordAttemptForTesting(OptOutAttempt(date: now, outcome: "failed", detail: "timed out"), site: ids[2])          // a re-test: already sent this period
        let (run, period) = pages()
        XCTAssertEqual(run, [.sent: 1, .needsYou: 1, .noAction: 1], "the earlier send's failed re-try needs nothing, so it is left out")
        for g in [ActivityGroup.needsYou, .sent, .noAction] {
            XCTAssertGreaterThanOrEqual(period[g] ?? 0, run[g] ?? 0, "this period's \(g) holds this run's")
        }
        let group = Dictionary(AppModel.periodPage(m.activityInputs(for: me)).map { ($0.id, $0.group) }, uniquingKeysWith: { x, _ in x })
        XCTAssertEqual(group[ids[2]], .sent, "sent this period stays sent")
        XCTAssertEqual(group[ids[1]], .needsYou, "the check earlier in the pass is the period's, not the run's")
    }

    /// The automatic page counts only the run's own sends (decided 2026-11-28: it said 417 sent this period, most of them the person's in Solve and send).
    /// A site the person sent themselves, in Solve and send or by marking it done, is handled, not the run's, and the run is not credited with it.
    func testSitesThePersonSentThemselvesAreNotTheRunsSends() throws {
        let m = model()
        let me = try withProfile(m)
        m.startPeriodForTesting()
        let sites = m.automaticSites(for: me).prefix(3).map { $0 }
        XCTAssertEqual(sites.count, 3)
        m.setRunStartedForTesting(Date().addingTimeInterval(-3600))
        m.recordAutoResult(sites[0], .submitted(awaitingEmail: false), pageSaid: "Thank you, your request was received", for: me.id, dryRun: false)
        m.recordAssisted(sites[1], .submitted(awaitingEmail: false), for: me)
        m.markSiteDone(sites[2].id)
        let i = m.activityInputs(for: me)
        let period = Dictionary(AppModel.periodPage(i).map { ($0.id, $0) }, uniquingKeysWith: { x, _ in x })
        XCTAssertEqual(period[sites[0].id]?.group, .sent, "the run's send")
        for s in sites.dropFirst() {
            XCTAssertEqual(period[s.id]?.group, .earlier, "the person's own: handled, not the run's")
            XCTAssertTrue(period[s.id]?.line.hasPrefix("You sent it yourself") == true, period[s.id]?.line ?? "")
        }
        XCTAssertEqual(AppModel.activityPage(i).runCounts, [.sent: 1], "this run sent one; the person's two are not its")
    }

    /// Every start of a run, a carried-on pass too, sets when "This run" begins, so the top counts are zero as the first site goes.
    func testEveryStartOfARunSetsWhenThisRunBegins() async throws {
        struct Watch: FormSubmitter {
            let box: Box
            func submit(_ form: OptOutForm, plan: FillPlan, dryRun: Bool) async -> SubmitOutcome {
                await MainActor.run {
                    if box.first == nil, let m = box.model, let p = m.selectedPerson {
                        box.first = AppModel.activityPage(m.activityInputs(for: p)).runCounts.values.reduce(0, +)
                        box.started = m.autoSettings.thisRunStarted
                        m.stopAutoOptOut()
                    }
                }
                return .failed("no confirmation")
            }
        }
        final class Box: @unchecked Sendable { var model: AppModel?; var first: Int?; var started: Date? }
        let m = model()
        let me = try withProfile(m)
        m.startPeriodForTesting()
        let earlier = Date().addingTimeInterval(-3600)
        let ids = m.automaticSites(for: me).prefix(2).map(\.id)
        for id in ids { m.recordAttemptForTesting(OptOutAttempt(date: earlier, outcome: "failed", detail: "no confirmation"), site: id) }
        m.updateAutoForTesting { $0.passStarted = earlier.addingTimeInterval(-60); $0.passKind = .full; $0.runStarted = $0.passStarted; $0.thisRunStarted = $0.passStarted }
        let box = Box(); box.model = m
        let before = Date()
        await m.runAutoOptOut(for: me, automaticOnly: false, submitter: Watch(box: box))
        XCTAssertEqual(box.first, 0, "the carried-on pass's earlier tries are not this run's")
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(box.started), before)
        XCTAssertEqual(m.autoSettings.runStarted, earlier.addingTimeInterval(-60), "the pass itself keeps its start")
    }

    /// Some sites under "Needs you" are tried again by Run now, and the page says how many and why (decided 2026-11-27): a page that did not load or a form
    /// that did not finish may go through next time; a human check, a code or a field only the person can fill is never tried again.
    func testThePageSaysWhichSitesThatNeedYouRunNowTriesAgainAndWhy() throws {
        let m = model()
        let me = try withProfile(m)
        m.startPeriodForTesting()
        let ids = m.automaticSites(for: me).prefix(4).map(\.id)
        XCTAssertEqual(ids.count, 4)
        m.setRunStartedForTesting(Date().addingTimeInterval(-3600))
        let now = Date().addingTimeInterval(-60)
        m.recordAttemptForTesting(OptOutAttempt(date: now, outcome: "failed", detail: "the page was gone (not found)"), site: ids[0])
        m.recordAttemptForTesting(OptOutAttempt(date: now, outcome: "failed", detail: "timed out loading the page"), site: ids[1])
        m.recordAttemptForTesting(OptOutAttempt(date: now, outcome: "failed", detail: "no confirmation and the form stayed"), site: ids[2])
        m.recordAttemptForTesting(OptOutAttempt(date: now, outcome: "challenged", detail: "a reCAPTCHA checkbox"), site: ids[3])
        XCTAssertEqual(m.autoSettings.nextRunKind(now: Date()), .full, "the first run of a period is a full pass")
        let full = AppModel.activityPage(m.activityInputs(for: me))
        XCTAssertEqual(full.rows.filter { $0.group == .needsYou }.count, 4, "all four need the person")
        XCTAssertEqual(full.retry, AppModel.RetryCounts(pageDidNotLoad: 2, formNotFinished: 1, fullPass: 1), "a full pass tries the check again too")
        XCTAssertLessThanOrEqual(full.retry.total, full.runNow, "they are among what Run now tries, with the sites not reached yet")
        XCTAssertEqual(AppModel.retryLine(full.retry),
                       "Run now tries 4 of these again, since a run may get through: the page did not load (2), the form did not finish (1), a full pass tries checks again, as they change (1)")
        m.updateAutoForTesting { $0.lastFullRun = Date() }
        XCTAssertEqual(m.autoSettings.nextRunKind(now: Date()), .repeatSent)
        let repeatPass = AppModel.activityPage(m.activityInputs(for: me))
        XCTAssertEqual(repeatPass.retry, AppModel.RetryCounts(pageDidNotLoad: 2, formNotFinished: 1), "a repeat pass never tries the human check again")
        XCTAssertEqual(AppModel.retryLine(repeatPass.retry),
                       "Run now tries 3 of these again, since a run may get through: the page did not load (2), the form did not finish (1)")
        XCTAssertNil(AppModel.retryLine(AppModel.RetryCounts()), "no line when Run now tries none of them")
    }

    /// The card is green once a run ended on its own, even with sites still to do (decided 2026-11-26: a site a stuck run never reached left it plain for two
    /// months), and says how many more can run. Not while a run works, waits to carry on, is paused, or was stopped by the person.
    func testTheCardIsGreenOnceARunEndedAndSaysHowManyMoreSitesCanRun() throws {
        let m = model()
        _ = try withProfile(m)
        func rows(_ left: Int) -> [AppModel.ActivityRow] {
            [AppModel.ActivityRow(id: "a", domain: "a.example", group: .sent, line: "")]
                + (0..<left).map { AppModel.ActivityRow(id: "n\($0)", domain: "n\($0).example", group: .notTried, line: "") }
        }
        XCTAssertFalse(m.autoCardComplete, "nothing worked out yet")
        m.noteActivity(rows(0))
        XCTAssertTrue(m.autoCardComplete)
        XCTAssertNil(AppModel.moreToRunLine(try XCTUnwrap(m.activityCounts)))
        m.noteActivity(rows(1))
        XCTAssertTrue(m.autoCardComplete, "a run that ended with one site still to do is complete")
        XCTAssertEqual(AppModel.moreToRunLine(try XCTUnwrap(m.activityCounts)), "1 more site can run automatically")
        m.noteActivity(rows(48))
        XCTAssertEqual(AppModel.moreToRunLine(try XCTUnwrap(m.activityCounts)), "48 more sites can run automatically")
        m.updateAutoForTesting { $0.optOutResumePending = true }
        XCTAssertFalse(m.autoCardComplete, "a run waiting to carry on is not complete")
        m.updateAutoForTesting { $0.optOutResumePending = nil; $0.pausedAt = Date() }
        XCTAssertFalse(m.autoCardComplete, "nor a paused one")
        m.updateAutoForTesting { $0.pausedAt = nil; $0.stoppedByPerson = true }
        XCTAssertFalse(m.autoCardComplete, "nor one the person stopped")
        m.noteActivity(rows(0))
        XCTAssertTrue(m.autoCardComplete, "nothing left to try is complete whatever stopped the run")
    }

    /// Before any run, both pages count the same sites still to do: every site a full pass takes on (a new person saw 490 on the automatic page and 36 on
    /// "Every site, all runs"), in the same words.
    func testBothPagesCountTheSameSitesStillToDoBeforeAnyRun() throws {
        let m = model()
        let me = try withProfile(m)
        let page = m.activityRows(for: me).filter { $0.group == .notTried }.map(\.id)
        let all = m.allRunsRows(for: me).filter { $0.group == .notTried }.map(\.id)
        XCTAssertGreaterThan(page.count, 100)
        XCTAssertEqual(Set(all), Set(page), "the same sites still to do on both pages")
        XCTAssertTrue(m.allRunsRows(for: me).allSatisfy { $0.group == .notTried && $0.line == "No run has tried it yet" })
    }

    /// Both pages count the same sites, so their totals agree (decided 2026-11-24: "Every site, all runs" showed 595 and the automatic page 503): every site
    /// the run takes on and every site any attempt has reached. A site tried before that a run no longer takes on is in the semi-automated queue on both.
    func testBothPagesCountTheSameSitesSoTheirTotalsAgree() throws {
        let m = model()
        let me = try withProfile(m)
        let automatic = m.automaticSites(for: me)
        let outside = try XCTUnwrap(m.directory.first { !AutoOptOut.backgroundAttemptable(m.resolved($0), person: me, progress: m.progress) && $0.onlyFor == nil },
                                    "a site the run does not take on")
        let earlier = Date().addingTimeInterval(-40 * 86_400), now = Date().addingTimeInterval(-60)
        m.recordAttemptForTesting(OptOutAttempt(date: earlier, outcome: "failed", detail: "no success message was shown"), site: outside.id)
        m.recordAttemptForTesting(OptOutAttempt(date: earlier, outcome: "submitted", source: OptOutAttempt.automatic), site: automatic[0].id)
        m.recordAttemptForTesting(OptOutAttempt(date: now, outcome: "challenged", detail: "a reCAPTCHA checkbox"), site: automatic[1].id)
        m.setRunStartedForTesting(Date().addingTimeInterval(-3600))
        let page = m.activityRows(for: me), all = m.allRunsRows(for: me)
        XCTAssertEqual(Set(page.map(\.id)), Set(all.map(\.id)), "the same sites on both pages")
        XCTAssertEqual(page.count, all.count, "so the totals agree")
        XCTAssertEqual(page.first { $0.id == outside.id }?.group, .needsYou, "tried before, no longer the run's: in the semi-automated queue")
        XCTAssertEqual(all.first { $0.id == outside.id }?.group, .needsYou)
    }

    /// A second run in a period puts every site in one of five groups (decided 2026-11-24: the first run's sends were among 323 "Not tried"): moved to
    /// semi-automatic (this run's failures and an earlier run's human check), sent (by this run), no action needed (set aside), handled previously (sent by an
    /// earlier run this period) and still to do.
    func testASecondRunInAPeriodSortsEverySiteIntoFiveGroups() throws {
        let m = model()
        let me = try withProfile(m)
        let ids = m.automaticSites(for: me).prefix(5).map(\.id)
        XCTAssertEqual(ids.count, 5)
        let (sentBefore, checkBefore, sentNow, setAside, untried) = (ids[0], ids[1], ids[2], ids[3], ids[4])
        let first = Date().addingTimeInterval(-3600 * 5), started = Date().addingTimeInterval(-3600), now = Date().addingTimeInterval(-60)
        m.startPeriodForTesting(); m.setLastFullRunForTesting(first)          // the first run, a full pass, finished this period: this one is a repeat
        m.recordAttemptForTesting(OptOutAttempt(date: first, outcome: "submitted", source: OptOutAttempt.automatic), site: sentBefore)
        m.recordAttemptForTesting(OptOutAttempt(date: first, outcome: "challenged", detail: "a reCAPTCHA checkbox"), site: checkBefore)
        m.setRunStartedForTesting(started)
        m.recordAttemptForTesting(OptOutAttempt(date: now, outcome: "submitted", source: OptOutAttempt.automatic), site: sentNow)
        m.skipSite(setAside)
        let rows = Dictionary(m.activityRows(for: me).map { ($0.id, $0) }, uniquingKeysWith: { x, _ in x })
        XCTAssertEqual(rows[sentBefore]?.group, .earlier, "handled previously")
        XCTAssertTrue(rows[sentBefore]?.line.hasSuffix("in an earlier run") == true, rows[sentBefore]?.line ?? "")
        XCTAssertEqual(rows[checkBefore]?.group, .needsYou, "an earlier run's human check is in the semi-automated queue")
        XCTAssertTrue(rows[checkBefore]?.line.hasPrefix("Blocked by a human check") == true, rows[checkBefore]?.line ?? "")
        XCTAssertEqual(rows[sentNow]?.group, .sent)
        XCTAssertEqual(rows[setAside]?.group, .noAction, "no action needed")
        XCTAssertEqual(rows[setAside]?.line, "You set it aside")
        XCTAssertEqual(rows[untried]?.group, .notTried, "still to do")
        XCTAssertGreaterThan(m.runNowCount(for: me), 0, "and Run now tries the ones still to do")
    }

    /// One line above the counts gives the last and next run dates (the page's other status lines were taken out, 2026-11-24).
    func testThePageHasOneLineWithTheLastAndNextRun() async throws {
        let m = model()
        let me = try withProfile(m)
        XCTAssertFalse(m.runDatesLine?.hasPrefix("Last run") ?? false, "nothing has run yet")
        m.setAuto(scan: false, optOut: true)
        await m.runAutoOptOut(for: me, submitter: CountingSubmitter(box: CallBox()))
        let line = try XCTUnwrap(m.runDatesLine)
        XCTAssertTrue(line.hasPrefix("Last run " + Loc.date(Date())), line)
        if m.autoSettings.nextOptOutDate() != nil { XCTAssertTrue(line.contains(" · Next run "), line) }
    }

    /// The Queue tab's card says only how many sites the run has looked at (decided 2026-11-25); the total below the day's work is the Sites tab's own
    /// "Done" count, so the two screens always agree.
    func testTheCardSaysWhatWasScannedAndTheTotalIsTheSitesTabsDoneCount() throws {
        XCTAssertEqual(AppModel.activityCountsLine(.init(groups: [.sent: 10, .earlier: 334, .noAction: 14, .needsYou: 240])), "Scanned 598 sites")
        XCTAssertEqual(AppModel.activityCountsLine(.init(groups: [.sent: 6, .needsYou: 1, .notTried: 61])), "Scanned 7 sites", "sites still to do were not scanned")
        XCTAssertTrue(AppModel.ActivityCounts(groups: [.sent: 10, .earlier: 334, .noAction: 14, .needsYou: 240]).complete, "nothing left to try, whatever moved to the person")
        XCTAssertFalse(AppModel.ActivityCounts(groups: [.sent: 5, .notTried: 1]).complete, "not while a site is still to do")

        let m = model()
        let me = try withProfile(m)
        XCTAssertEqual(m.doneSiteCount, m.siteRows().done.count)
        let sites = m.activityRows(for: me).map(\.id)
        XCTAssertGreaterThan(sites.count, 3)
        let site = { (id: String) in try XCTUnwrap(m.directory.first { $0.id == id }) }
        m.recordAttemptForTesting(OptOutAttempt(date: Date(), outcome: "submitted", source: OptOutAttempt.automatic), site: sites[0])                    // sent, in Solve and send
        m.recordSiteCheckForTesting(.removed, site: try site(sites[1]))                                               // no record of the person
        m.recordAttemptForTesting(OptOutAttempt(date: Date().addingTimeInterval(-400 * 86_400), outcome: "submitted", source: OptOutAttempt.automatic), site: sites[2])   // a send that ran out
        m.skipSite(sites[3], forever: true)                                                                            // set aside
        let done = Set(m.siteRows().done.compactMap { $0.entry?.id })
        XCTAssertEqual(m.doneSiteCount, done.count, "the home total is the Sites tab's Done count")
        XCTAssertTrue(done.contains(sites[0]) && done.contains(sites[1]), "a send that holds and a site with no record of the person are done")
        XCTAssertFalse(done.contains(sites[2]), "a send that ran out is due again, not done")
        XCTAssertFalse(done.contains(sites[3]), "a site set aside is skipped, not done")
    }

    /// The card's numbers are worked out again when a run ends (away from the main thread), so the Queue tab shows them without working them out as it draws.
    func testTheQueueCardsNumbersAreWorkedOutWhenARunEnds() async throws {
        let m = model()
        let me = try withProfile(m)
        m.setAuto(scan: false, optOut: true)
        XCTAssertNil(m.activityCounts, "nothing worked out yet")
        await m.runAutoOptOut(for: me, submitter: CountingSubmitter(box: CallBox()))
        var waited = 0
        while m.activityCounts == nil && waited < 200 { try await Task.sleep(nanoseconds: 20_000_000); waited += 1 }
        let counts = try XCTUnwrap(m.activityCounts, "the run's end worked the numbers out")
        XCTAssertEqual(counts.total, m.activityRows(for: me).count, "the same sites as the page")
    }

    /// A site that comes into the run while it goes (here: set aside, and brought back during the run) is tried before the run ends, so a finished run
    /// leaves nothing "still to do" (build 65 left courtcasefinder.com there, never tried, and the card never showed complete).
    func testASiteThatJoinsTheRunWhileItGoesIsTriedBeforeItEnds() async throws {
        let m = model()
        let me = try withProfile(m)
        m.setAuto(scan: false, optOut: true)
        let late = try XCTUnwrap(m.willTry(m.remainingDomains(of: m.runDomains(for: me, kind: .full), for: me), for: me).sorted().last)
        let lateID = try XCTUnwrap(m.directory.first { $0.domain == late }?.id)
        m.skipSite(lateID)
        XCTAssertFalse(m.runDomains(for: me, kind: .full).contains(late), "set aside: not in the run's list as it starts")
        final class Seen: @unchecked Sendable { var pages: [String] = []; var broughtBack = false }
        struct BringsBack: FormSubmitter {
            let seen: Seen; let model: AppModel; let site: String
            func submit(_ form: OptOutForm, plan: FillPlan, dryRun: Bool) async -> SubmitOutcome {
                seen.pages.append(form.page.host ?? "")
                if !seen.broughtBack { seen.broughtBack = true; await MainActor.run { model.bringBack(site) } }          // the person brings it back mid-run
                return .submitted(awaitingEmail: false)
            }
        }
        let seen = Seen()
        await m.runAutoOptOut(for: me, submitter: BringsBack(seen: seen, model: m, site: lateID))
        XCTAssertTrue(m.progress.optOutAttempts[lateID]?.isEmpty == false, "\(late) was tried before the run ended")
        XCTAssertFalse(m.activityRows(for: me).contains { $0.group == .notTried }, "nothing is left still to do")
        XCTAssertNil(m.autoBusy)
    }

    /// A site done in Solve and send updates the card once the person pauses: three sites in a row work the numbers out once, not three times.
    func testSitesDoneInSolveAndSendUpdateTheCardOnceThePersonPauses() async throws {
        let m = model()
        let me = try withProfile(m)
        let rows = m.activityRows(for: me)
        m.noteActivity(rows)
        let before = try XCTUnwrap(m.activityCounts)
        let semi = rows.filter { $0.group != .sent && $0.group != .earlier }.prefix(3).compactMap { r in m.directory.first { $0.id == r.id } }
        XCTAssertEqual(semi.count, 3)
        for e in semi { m.recordAssisted(e, .submitted(awaitingEmail: false), for: me) }
        var waited = 0
        let optedOut = { (c: AppModel.ActivityCounts?) in (c?[.sent] ?? 0) + (c?[.earlier] ?? 0) }          // the page's Sent and Handled previously
        while optedOut(m.activityCounts) < optedOut(before) + 3 && waited < 300 { try await Task.sleep(nanoseconds: 20_000_000); waited += 1 }
        XCTAssertEqual(optedOut(m.activityCounts), optedOut(before) + 3, "the numbers count them")
        XCTAssertEqual(m.countsRefreshes, 1, "worked out once for the three")
    }

    /// A new run starts the page afresh; a run that is stopped and carried on, or a Re-test all of a pass under way, is the same run.
    func testANewRunStartsThePageAfreshAndACarriedOnRunDoesNot() {
        var s = AutoSettings()
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        s.startFullRetest(now: t0)
        XCTAssertEqual(s.runStarted, t0)
        s.startFullRetest(now: t0.addingTimeInterval(600))
        XCTAssertEqual(s.runStarted, t0, "a full pass under way carries on")
        s.passStarted = nil; s.passKind = nil
        s.startFullRetest(now: t0.addingTimeInterval(86_400))
        XCTAssertEqual(s.runStarted, t0.addingTimeInterval(86_400), "a new pass is a new run")
    }

    func testNothingRunsUntilThePersonSaysYes() async throws {
        let m = model()
        XCTAssertFalse(m.autoSettings.hasDecided)
        await m.runDueAutomation()
        XCTAssertNil(m.autoSettings.lastScan)
        XCTAssertNil(m.autoSettings.lastOptOut, "no daily scan and no weekly opt-out before the first-run answer")
    }

    func testSayingYesTurnsOnBothAndNoTurnsBothOff() {
        let m = model()
        m.setAuto(scan: true, optOut: true)
        XCTAssertTrue(m.autoSettings.scanEnabled && m.autoSettings.optOutEnabled && m.autoSettings.hasDecided)
        m.setAuto(scan: true, optOut: false)
        XCTAssertTrue(m.autoSettings.scanEnabled); XCTAssertFalse(m.autoSettings.optOutEnabled)
        m.setAuto(scan: false, optOut: false)
        XCTAssertFalse(m.autoSettings.scanEnabled || m.autoSettings.optOutEnabled)
        XCTAssertTrue(m.autoSettings.hasDecided, "the answer is remembered, so the first-run banner does not come back")
    }

    func testOptOutRunSendsToSitesWithAFormAndRecordsOnlyWhatWasSent() async throws {
        let m = model()
        let me = try withProfile(m)
        let box = CallBox()
        await m.runAutoOptOut(for: me, automaticOnly: false, submitter: CountingSubmitter(box: box))
        let sites = m.directory.filter { $0.optOutForm != nil }
        XCTAssertGreaterThan(sites.count, 50, "the directory has many forms")
        let rows = try XCTUnwrap(m.optOutRun[me.id])
        let sent = rows.filter { if case .submitted = $0.result { return true } else { return false } }
        // Sites that share one opt-out page are sent once and each gets the result, so there are never fewer sends recorded than calls made.
        XCTAssertGreaterThanOrEqual(sent.count, box.calls)
        XCTAssertEqual(m.progress.optOutAttempts.count, sent.count, "only sends are remembered")
        XCTAssertNotNil(m.autoSettings.lastOptOut)
    }

    func testRunningAgainStraightAwaySendsNothingNew() async throws {
        let m = model()
        let me = try withProfile(m)
        let box = CallBox()
        await m.runAutoOptOut(for: me, automaticOnly: false, submitter: CountingSubmitter(box: box))
        let first = box.calls
        XCTAssertGreaterThan(first, 0)
        await m.runAutoOptOut(for: me, automaticOnly: false, submitter: CountingSubmitter(box: box))
        XCTAssertEqual(box.calls, first, "each site is sent at most once a week")
    }

    func testPreviewFillsFormsButRecordsNothingAndKeepsTheClockStopped() async throws {
        let m = model()
        let me = try withProfile(m)
        let box = CallBox()
        await m.runAutoOptOut(for: me, dryRun: true, automaticOnly: false, submitter: CountingSubmitter(box: box))
        XCTAssertGreaterThan(box.calls, 0)
        XCTAssertTrue(m.progress.optOutAttempts.isEmpty)
        XCTAssertNil(m.autoSettings.lastOptOut)
        XCTAssertTrue(m.optOutRun[me.id]!.contains { $0.result == .dryRunReady })
    }

    func testAMinorIsStillOptedOutButNeverScanned() async throws {
        let m = model()
        m.setAuto(scan: true, optOut: true)
        let kid = try XCTUnwrap(m.addPerson(named: "Kim Example"))
        var k = kid; k.isMinor = true; k.birthdate = "2015-05-01"; k.emails = ["k@example.com"]; k.addresses = [Address(street: "1 Main St", city: "Springfield", state: "IL", zip: "62701")]
        m.update(k)
        m.setContactEmail("pat@example.com")
        let box = CallBox()
        await m.runAutoOptOut(for: k, automaticOnly: false, submitter: CountingSubmitter(box: box))
        XCTAssertGreaterThan(box.calls, 0, "opt-out requests are not searches")
        XCTAssertFalse(k.canBeSearched())
    }

    func testAPersonWithNoEmailIsToldWhatToAddNotSentGuesses() async throws {
        let m = model()
        let me = try XCTUnwrap(m.selectedPerson)         // no name or email yet
        let box = CallBox()
        await m.runAutoOptOut(for: me, automaticOnly: false, submitter: CountingSubmitter(box: box))
        XCTAssertEqual(box.calls, 0)
        // The run does not start: the person is asked for their current address first, and nothing is sent or recorded.
        XCTAssertNil(m.optOutRun[me.id])
    }
}
