import XCTest
@testable import AssistedRunLogic

/// The debug watchdog that `FixtureJourneyUITests.testTheScreenKeepsAnsweringWhileARunWorks` reads (docs/AUTOMATION.md, "The screen keeps answering").
final class MainThreadWatchTests: XCTestCase {
    override func setUp() { MainThreadWatch.reset() }
    override func tearDown() { MainThreadWatch.reset() }

    /// Time the whole app was paused (a busy machine: the watchdog itself woke late) is not the main thread's doing.
    func testOnlyTheTimeTheMainThreadAloneHeldTheScreenCounts() {
        XCTAssertEqual(MainThreadWatch.heldMs(gap: 2.0, paused: 1.5), 500)
        XCTAssertEqual(MainThreadWatch.heldMs(gap: 2.0, paused: 0), 2000)
        XCTAssertEqual(MainThreadWatch.heldMs(gap: 0.3, paused: 0.5), 0)
    }

    /// A stall counts over 250 ms and once a run has begun; the report gives the worst first, then every one, so a failure says which pages held it.
    func testTheReportGivesTheWorstStallThenEveryOneOfTheRun() {
        MainThreadWatch.count(1700, during: "idle")                    // launching the app: not the run's doing
        MainThreadWatch.count(250, during: "filling")                  // not over 250 ms
        XCTAssertEqual(MainThreadWatch.report, "0ms ")
        MainThreadWatch.count(400, during: "loading a page")
        MainThreadWatch.count(1981, during: "making a page: the web view")
        MainThreadWatch.count(300, during: "filling")
        XCTAssertEqual(MainThreadWatch.report, "1981ms making a page: the web view | 400ms loading a page; 1981ms making a page: the web view; 300ms filling")
        XCTAssertEqual(Int(MainThreadWatch.report.split(separator: "m").first ?? ""), 1981, "the UI test reads the worst from the start")
    }

    /// The app's own work may hold the screen up to 500 ms; WebKit loading a page up to 1 s (GitHub's simulator has no graphics processor). Every stall
    /// over its limit is listed, not only the newest.
    func testEachStallIsHeldToItsStepsLimit() {
        XCTAssertEqual(MainThreadWatch.overLimits, "none")
        MainThreadWatch.count(653, during: "loading a page")
        MainThreadWatch.count(499, during: "filling")
        XCTAssertEqual(MainThreadWatch.overLimits, "none")
        MainThreadWatch.count(500, during: "making a page: the web view")
        MainThreadWatch.count(1000, during: "loading a page")
        for i in 1...25 { MainThreadWatch.count(300 + i, during: "page \(i)") }
        XCTAssertEqual(MainThreadWatch.overLimits, "500ms making a page: the web view; 1000ms loading a page")
    }

    /// Only the newest 20 are listed.
    func testTheListKeepsTheNewestTwenty() {
        for i in 1...25 { MainThreadWatch.count(300 + i, during: "page \(i)") }
        let list = MainThreadWatch.report.components(separatedBy: " | ")[1].components(separatedBy: "; ")
        XCTAssertEqual(list.count, 20)
        XCTAssertEqual(list.first, "306ms page 6")
        XCTAssertTrue(MainThreadWatch.report.hasPrefix("325ms page 25"))
    }
}
