import Foundation
import SwiftUI

/// Finds what makes the screen stop answering during a run (debug builds, with `-uitest-watch-main`): a background thread asks the main thread to answer
/// every 50 ms, and a gap of more than 250 ms, less any time the watchdog itself was not let run (the whole app paused), is a stall, recorded with the step the run was on (`MainThreadWatch.note`). The worst one is shown in a hidden
/// label (`main-stalls`) that `FixtureJourneyUITests.testTheScreenKeepsAnsweringWhileARunWorks` reads. Release builds compile it to nothing.
/// Reported: "the app tends to freeze while the automatic run is happening; I can't scroll; it's stuck for 5 seconds or so" (2026-11-23).
enum MainThreadWatch {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var step = "idle"
    private nonisolated(unsafe) static var worst: (ms: Int, step: String) = (0, "")
    /// Every stall counted, oldest first (the newest 20), so a failure says whether it was one page or every page.
    private nonisolated(unsafe) static var all: [String] = []
    /// Every stall over its step's limit (`limit(for:)`), all of them.
    private nonisolated(unsafe) static var over: [String] = []

    /// The longest the screen may stop answering during a step: 500 ms for the app's own work, 1 s while WebKit loads a page ("loading a page": its own
    /// drawing and navigation on the main thread, which a Mac's simulator does in under 250 ms but GitHub's simulator, without a graphics processor, in
    /// 300 to 650 ms on every run, 2026-12-06 and 07). Making the web view, the stall this was written for (1981 ms), is held to 500 ms.
    static func limit(for step: String) -> Int { step == "loading a page" ? 1000 : 500 }

    /// The stalls over their limits, or "none".
    static var overLimits: String { lock.lock(); defer { lock.unlock() }; return over.isEmpty ? "none" : over.joined(separator: "; ") }

    /// The run's current step, for a stall's report. Cheap: a lock and a string.
    static func note(_ s: String) {
        #if DEBUG
        lock.lock(); step = s; lock.unlock()
        #endif
    }

    /// The worst stall, then every one counted: "1981ms making a page: the web view | 1981ms making a page: the web view; 300ms filling".
    static var report: String { lock.lock(); defer { lock.unlock() }; return "\(worst.ms)ms \(worst.step)" + (all.isEmpty ? "" : " | " + all.joined(separator: "; ")) }

    /// How long the main thread alone held the screen: the gap less the time the whole app was paused.
    static func heldMs(gap: TimeInterval, paused: TimeInterval) -> Int { Int(max(0, gap - paused) * 1000) }

    /// Counts a stall of `ms` during `during`: over 250 ms, and only once a run has begun (launching the app stalls too, 1.7 s on GitHub's runner, and
    /// that is not the run's doing). Keeps the worst and the newest 20.
    static func count(_ ms: Int, during: String) {
        guard ms > 250, during != "idle" else { return }
        lock.lock(); defer { lock.unlock() }
        if ms > worst.ms { worst = (ms, during) }
        all = Array((all + ["\(ms)ms \(during)"]).suffix(20))
        if ms >= limit(for: during) { over.append("\(ms)ms \(during)") }
    }

    /// Forgets every stall counted (for tests).
    static func reset() { lock.lock(); worst = (0, ""); all = []; over = []; step = "idle"; lock.unlock() }

    static func startIfAsked() {
        #if DEBUG
        guard ProcessInfo.processInfo.arguments.contains("-uitest-watch-main") else { return }
        let thread = Thread {
            var answered = Date()
            let box = NSLock()
            while true {
                let asked = Date()
                lock.lock(); let during = step; lock.unlock()
                DispatchQueue.main.async { box.lock(); answered = Date(); box.unlock() }
                var paused: TimeInterval = 0
                var woke = asked
                // Sleeps, adding any lateness in waking (beyond a 10 ms allowance) to the time the whole app was paused.
                func nap(_ seconds: TimeInterval) {
                    Thread.sleep(forTimeInterval: seconds)
                    let now = Date()
                    paused += max(0, now.timeIntervalSince(woke) - seconds - 0.01)
                    woke = now
                }
                nap(0.05)
                // Wait for this question's answer, measuring how long the main thread took to get to it. The watchdog wakes every 10 ms meanwhile: when
                // it wakes late too, the whole app was paused (a busy machine: GitHub's simulator stalled 1.8 s "after recording a result" on
                // 2026-12-04 in a run whose same tests passed on another machine), and that time is not the main thread's doing.
                while true {
                    box.lock(); let a = answered; box.unlock()
                    if a >= asked { break }
                    nap(0.01)
                }
                box.lock(); let gap = answered.timeIntervalSince(asked); box.unlock()
                if Int(gap * 1000) > 250 {
                    NSLog("OOK main stall %dms during %@ (%dms of it the whole app was paused)", Int(gap * 1000), during, Int(paused * 1000))
                }
                count(heldMs(gap: gap, paused: paused), during: during)
            }
        }
        thread.qualityOfService = .userInteractive
        thread.start()
        #endif
    }
}

/// The hidden labels with the worst stall so far and those over their limits, refreshed every second (only with `-uitest-watch-main`).
struct MainStallsLabel: View {
    @State private var text = ""
    @State private var over = ""
    var body: some View {
        ZStack {
            Text(verbatim: text).font(.system(size: 1)).opacity(0.01).accessibilityIdentifier("main-stalls").accessibilityLabel(text)
            Text(verbatim: over).font(.system(size: 1)).opacity(0.01).accessibilityIdentifier("main-stalls-over").accessibilityLabel(over)
        }
        .task { while !Task.isCancelled { text = MainThreadWatch.report; over = MainThreadWatch.overLimits; try? await Task.sleep(nanoseconds: 1_000_000_000) } }
    }
}
