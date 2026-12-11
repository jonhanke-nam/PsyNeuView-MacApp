import XCTest
@testable import PsyNeuView

/// "Taking longer than usual" only when a start really is (#117): "usual"
/// per step and per kind of start, a forgiving bound, outliers left out,
/// the whole start judged, known-slow kinds explained, the warm-up timed
/// properly, and every start logged on this Mac.
@MainActor
final class StartupTimesTests: XCTestCase {

    private typealias State = ProgressEstimate.StepState
    /// Something that happens at a moment of a start.
    private typealias Event = (Double, @MainActor (InstallProgress, Date) -> Void)
    private let t0 = Date(timeIntervalSince1970: 1_000_000)
    private func at(_ seconds: Double) -> Date { t0.addingTimeInterval(seconds) }

    private func line(_ text: String) -> StartPhase {
        guard let phase = StartPhase.parse(text) else {
            XCTFail("unparseable: \(text)")
            return StartPhase(phase: .ready, event: .begin, elapsed: nil, detail: nil)
        }
        return phase
    }

    /// The step times this Mac had recorded when #117 was filed, before
    /// they were kept per kind of start: the old `progressStepTimings`.
    static let thisMacsHistory: [ProgressStep: [Double]] = [
        .installPsyNeuLinkUpdate: [0.78, 0.73, 37.5, 0.72, 48.1],
        .loadPsyNeuLink: [3.9, 2.8, 2.8, 33.1, 2.2],
        .updatePythonPackages: [15.3, 45.9, 3.7],
        .startServer: [0.9, 0.6, 2.9, 3.0, 4.1],
        .warmModelRunner: [0.00003, 0.00003, 0.00003, 0.00003, 0.00003],
    ]

    private var migrated: StepHistory { StepHistory(byContext: [:], legacy: Self.thisMacsHistory) }

    /// Play a start's events in time order and look at the window every
    /// half second, as the view does every second. Returns the times at
    /// which it would have said "Taking longer than usual".
    private func play(
        _ progress: InstallProgress, _ events: [Event]
    ) -> [Double] {
        var late: [Double] = []
        let end = events.map { $0.0 }.max() ?? 0
        var next = 0
        var t = 0.0
        while t <= end + 0.5 {
            while next < events.count, events[next].0 <= t {
                events[next].1(progress, at(events[next].0))
                next += 1
            }
            if progress.estimate(at: at(t)).overrunning { late.append(t) }
            t += 0.5
        }
        return late
    }

    /// A server start, as the backend reports it, from `t`.
    private func serverStart(
        from t: Double, server: Double, update: Double? = nil, load: Double, warm: Double = 0
    ) -> [Event] {
        var events: [Event] = [
            (t, { p, now in p.begin(.startServer, at: now) }),
            (t + 0.1, { [self] p, now in p.apply(line("PNV-START migrate begin"), at: now) }),
        ]
        var clock = t + server
        if let update {
            events.append((clock, { [self] p, now in p.apply(line("PNV-START pnl-update begin"), at: now) }))
            clock += update
            events.append((clock, { [self] p, now in
                p.apply(line("PNV-START pnl-update end elapsed=\(update)"), at: now) }))
        } else {
            events.append((clock, { [self] p, now in
                p.apply(line("PNV-START pnl-update skip detail=nothing+ready"), at: now) }))
        }
        events.append((clock, { [self] p, now in p.apply(line("PNV-START import-psyneulink begin"), at: now) }))
        clock += load
        events.append((clock, { [self] p, now in
            p.apply(line("PNV-START import-psyneulink end elapsed=\(load)"), at: now) }))
        events.append((clock, { [self] p, now in p.apply(line("PNV-START warm-worker begin"), at: now) }))
        clock += warm
        events.append((clock, { [self] p, now in
            p.apply(line("PNV-START warm-worker end elapsed=\(warm)"), at: now) }))
        events.append((clock, { p, now in p.serverAnsweredHealth(at: now) }))
        return events
    }

    // MARK: This Mac's own history

    func testThisMacsHistoryGivesNoMessageOnAPlainStart() {
        // Typical, and the slowest non-outlier runs on record.
        for (server, load) in [(2.9, 2.8), (4.1, 3.9)] {
            let progress = InstallProgress(steps: ProgressPlan.steps(for: .start), startedAt: t0, history: migrated)
            XCTAssertEqual(play(progress, serverStart(from: 0, server: server, load: load)), [],
                           "plain start, server \(server) s, load \(load) s")
            XCTAssertEqual(progress.currentContext, .plain)
            XCTAssertFalse(progress.saidLongerThanUsual)
        }
    }

    func testThisMacsHistoryGivesNoMessageOnAPsyNeuLinkUpdateStart() {
        // The two update installs on record, each with the slow first import.
        for update in [37.5, 48.1] {
            let progress = InstallProgress(steps: ProgressPlan.steps(for: .start), startedAt: t0, history: migrated)
            let late = play(progress, serverStart(from: 0, server: 3, update: update, load: 33.1, warm: 0))
            XCTAssertEqual(late, [], "update start, install \(update) s")
            XCTAssertEqual(progress.currentContext, .pnlUpdate)
        }
    }

    func testThisMacsHistoryGivesNoMessageOnAnAppUpdateStart() {
        let progress = InstallProgress(
            steps: ProgressPlan.steps(for: .update), startedAt: t0, history: migrated, context: .afterUpdate)
        var events: [Event] = []
        var t = 0.0
        for (step, seconds) in [(ProgressStep.getPsyNeuView, 12.0), (.python, 4), (.createEnvironment, 8),
                                (.installPackages, 230), (.prepareFastStart, 20)] {
            let begin = t
            events.append((begin, { p, now in p.begin(step, at: now) }))
            t += seconds
            events.append((t, { p, now in p.finish(step, at: now) }))
        }
        events += serverStart(from: t, server: 3, load: 33.1)
        XCTAssertEqual(play(progress, events), [])
    }

    func testThisMacsHistoryGivesNoMessageOnACheckoutStartWithNewPackages() {
        let progress = InstallProgress(
            steps: ProgressPlan.steps(for: .checkoutStart), startedAt: t0, history: migrated)
        var events: [Event] = [
            (0, { p, now in p.begin(.pullCheckout, at: now) }),
            (2, { p, now in p.finish(.pullCheckout, at: now) }),
            (2, { p, _ in p.skip(.checkNodePackages, reason: "no changes") }),
            (2, { p, _ in p.skip(.rebuildFrontend, reason: "no changes") }),
            (2, { p, now in p.begin(.updatePythonPackages, at: now) }),
            (47.9, { p, now in p.finish(.updatePythonPackages, at: now) }),
        ]
        events += serverStart(from: 47.9, server: 3, load: 30)
        XCTAssertEqual(play(progress, events), [])
        XCTAssertEqual(progress.currentContext, .afterUpdate)
    }

    func testAReallyLatePlainStartStillSaysSo() {
        let progress = InstallProgress(steps: ProgressPlan.steps(for: .start), startedAt: t0, history: migrated)
        let late = play(progress, serverStart(from: 0, server: 3, load: 60))
        // startServer's top is 12.9 s, loadPsyNeuLink's 12.8 s: 15 s past
        // their sum is 40.7 s into the start.
        XCTAssertEqual(late.first, 41)
        XCTAssertTrue(progress.saidLongerThanUsual)
    }

    // MARK: The bound and the outliers

    func testTheTopOfTheRangeIsForgiving() {
        // median + 10 s for a short step.
        XCTAssertEqual(ProgressEstimate.expected(.loadPsyNeuLink, history: [3, 3, 3]).upperBound, 13)
        // Twice the median for a longer one.
        XCTAssertEqual(ProgressEstimate.expected(.installPackages, history: [100, 100, 100]).upperBound, 200)
        // The 80th percentile when the runs spread wide.
        let spread = Array(repeating: 100.0, count: 6) + Array(repeating: 300.0, count: 4)
        XCTAssertEqual(ProgressEstimate.expected(.installPackages, history: spread).upperBound, 300)
        XCTAssertEqual(ProgressEstimate.expected(.installPackages, history: spread).lowerBound, 75)
    }

    func testOutliersAreLeftOutOfUsualButKeptInTheHistory() {
        XCTAssertEqual(ProgressEstimate.usableRuns([3, 3, 3, 3, 48]), [3, 3, 3, 3])
        XCTAssertEqual(ProgressEstimate.expected(.loadPsyNeuLink, history: [3, 3, 3, 3, 48]).upperBound, 13)
        // Exactly 5x is not an outlier.
        XCTAssertEqual(ProgressEstimate.usableRuns([2, 2, 10]), [2, 2, 10])
        XCTAssertEqual(StepTimings.appending(48, to: [3, 3, 3, 3]), [3, 3, 3, 3, 48])
    }

    func testTheLastTenRunsAreKept() {
        XCTAssertEqual(ProgressEstimate.historyLimit, 10)
        let old = Array(repeating: 100.0, count: 5)
        let recent = Array(repeating: 4.0, count: 10)
        XCTAssertEqual(ProgressEstimate.typicalSeconds(history: old + recent), 4)
    }

    // MARK: The whole start, not one step

    func testOneSlowStepOnAnOnTimeStartShowsNoMessage() {
        let history: StepHistory = [.startServer: [10, 10, 10], .loadPsyNeuLink: [3, 3, 3]]
        let progress = InstallProgress(steps: [.startServer, .loadPsyNeuLink], startedAt: t0, history: history)
        progress.begin(.startServer, at: at(0))
        progress.finish(.startServer, at: at(2))          // 18 s under its top of 20 s
        progress.begin(.loadPsyNeuLink, at: at(2))
        // 20 s is past this step's top of 13 s: its row says so, the window doesn't.
        XCTAssertTrue(progress.isPastUsual(.loadPsyNeuLink, at: at(22)))
        XCTAssertFalse(progress.estimate(at: at(22)).overrunning)
        XCTAssertNotEqual(ProgressEstimate.phrase(progress.estimate(at: at(22))), "Taking longer than usual")
    }

    func testTheWholeStartMustBeFifteenSecondsOver() {
        func states(_ load: Double) -> [State] {
            [State(step: .startServer, status: .done(seconds: 10)),
             State(step: .loadPsyNeuLink, status: .running(elapsed: load))]
        }
        let history: [ProgressStep: [Double]] = [.startServer: [10, 10, 10], .loadPsyNeuLink: [3, 3, 3]]
        // Tops: 20 + 13 = 33 s. Spent 10 + load.
        XCTAssertFalse(ProgressEstimate.estimate(states(37.9), history: history).overrunning)
        XCTAssertTrue(ProgressEstimate.estimate(states(38), history: history).overrunning)
        // Nothing running, nothing to say.
        XCTAssertFalse(ProgressEstimate.estimate(
            [State(step: .startServer, status: .done(seconds: 500))], history: history).overrunning)
    }

    func testAKnownSlowStepIsExplainedNotLate() {
        let states = [
            State(step: .startServer, status: .done(seconds: 3)),
            State(step: .installPsyNeuLinkUpdate, status: .running(elapsed: 120)),
        ]
        let history: [ProgressStep: [Double]] = [.installPsyNeuLinkUpdate: [40, 40, 40]]
        let estimate = ProgressEstimate.estimate(states, history: history, knownSlow: [.installPsyNeuLinkUpdate])
        XCTAssertFalse(estimate.overrunning)
        XCTAssertFalse(estimate.stalled)
        let notice = ProgressEstimate.knownSlowNotice(states, context: .pnlUpdate, usual: { _ in 40 })
        XCTAssertEqual(notice, "Installing the PsyNeuLink update that was found last time. This happens "
                       + "only when an update is ready, and on this Mac it is usually about 40 s.")
        // Far past even the typical top (400 s): the advice on what to do.
        let stuck = [State(step: .installPsyNeuLinkUpdate, status: .running(elapsed: 1201))]
        let stalled = ProgressEstimate.estimate(stuck, history: history, knownSlow: [.installPsyNeuLinkUpdate])
        XCTAssertTrue(stalled.stalled)
        XCTAssertFalse(stalled.overrunning)
    }

    func testTheFirstImportAfterNewPackagesIsExplained() {
        let states = [State(step: .loadPsyNeuLink, status: .running(elapsed: 5))]
        XCTAssertEqual(
            ProgressEstimate.knownSlowNotice(states, context: .afterUpdate, usual: { _ in 30 }),
            ProgressEstimate.slowStartExplanation + " On this Mac this first load is usually about 30 s.")
        XCTAssertEqual(ProgressEstimate.knownSlowNotice(states, context: .afterUpdate, usual: { _ in nil }),
                       ProgressEstimate.slowStartExplanation)
        // A plain start's import is not explained away.
        XCTAssertNil(ProgressEstimate.knownSlowNotice(states, context: .plain, usual: { _ in 3 }))
        XCTAssertTrue(StartContext.isKnownSlow(.loadPsyNeuLink, in: .afterUpdate))
        XCTAssertFalse(StartContext.isKnownSlow(.loadPsyNeuLink, in: .plain))
        XCTAssertTrue(StartContext.isKnownSlow(.installPsyNeuLinkUpdate, in: .plain))
    }

    // MARK: Kinds of start

    func testEachKindOfStartUsesOnlyItsOwnHistory() {
        let history = StepHistory(byContext: [
            .plain: [.loadPsyNeuLink: [3, 3, 3]],
            .afterUpdate: [.loadPsyNeuLink: [30, 30, 30]],
        ])
        XCTAssertEqual(history.runs(.loadPsyNeuLink, in: .plain), [3, 3, 3])
        XCTAssertEqual(history.runs(.loadPsyNeuLink, in: .afterUpdate), [30, 30, 30])
        XCTAssertEqual(history.runs(.loadPsyNeuLink, in: .pnlUpdate), [])
        // With no history of its own, a kind falls back to the typical range.
        XCTAssertEqual(ProgressEstimate.expected(.loadPsyNeuLink, history: history.runs(.loadPsyNeuLink, in: .firstStart)),
                       ProgressStep.loadPsyNeuLink.typical)

        let plain = InstallProgress(steps: [.loadPsyNeuLink], startedAt: t0, history: history)
        XCTAssertEqual(plain.usual(.loadPsyNeuLink), 3)
        let after = InstallProgress(steps: [.loadPsyNeuLink], startedAt: t0, history: history, context: .afterUpdate)
        XCTAssertEqual(after.usual(.loadPsyNeuLink), 30)
    }

    func testAStartTurnsIntoTheKindItIsAndRecordsEachStepThere() {
        var recorded: [(ProgressStep, StartContext)] = []
        var marked: [StartContext] = []
        let progress = InstallProgress(
            steps: ProgressPlan.steps(for: .start), startedAt: t0,
            record: { step, _, kind in recorded.append((step, kind)) },
            onNewFiles: { marked.append($0) })
        XCTAssertEqual(progress.currentContext, .plain)
        progress.begin(.startServer, at: at(0))
        progress.apply(line("PNV-START pnl-update begin"), at: at(3))
        XCTAssertEqual(progress.currentContext, .pnlUpdate)
        progress.apply(line("PNV-START pnl-update end elapsed=40"), at: at(43))
        progress.apply(line("PNV-START import-psyneulink begin"), at: at(43))
        progress.apply(line("PNV-START import-psyneulink end elapsed=30"), at: at(73))
        XCTAssertEqual(recorded.map { $0.0 }, [.startServer, .installPsyNeuLinkUpdate, .loadPsyNeuLink])
        // The server step began as a plain start; the rest after the update began.
        XCTAssertEqual(recorded.map { $0.1 }, [.plain, .pnlUpdate, .pnlUpdate])
        XCTAssertEqual(marked, [.afterUpdate])
        XCTAssertEqual(progress.knownSlowSteps, [.installPsyNeuLinkUpdate, .loadPsyNeuLink])
    }

    func testAFirstStartStaysOne() {
        let progress = InstallProgress(
            steps: ProgressPlan.steps(for: .bundledSetup, thenStart: true), startedAt: t0, context: .firstStart)
        progress.begin(.installPackages, at: at(0))
        progress.finish(.installPackages, at: at(200))
        XCTAssertEqual(progress.currentContext, .firstStart)
        XCTAssertEqual(progress.context(for: .loadPsyNeuLink), .firstStart)
    }

    // MARK: Migrating the old timings

    func testOldTimingsFillInUntilThreeOfTheKindsOwnExist() {
        var history = StepHistory(byContext: [:], legacy: [.startServer: [1, 1, 1, 1, 1]])
        XCTAssertEqual(history.runs(.startServer, in: .plain), [1, 1, 1, 1, 1])
        history.byContext[.plain] = [.startServer: [2, 2]]
        XCTAssertEqual(history.runs(.startServer, in: .plain), [1, 1, 1, 1, 1, 2, 2])
        history.byContext[.plain] = [.startServer: [2, 2, 2]]
        XCTAssertEqual(history.runs(.startServer, in: .plain), [2, 2, 2])
        // Old lists that mixed fast and slow kinds aren't used where they'd
        // promise the fast kind's time.
        let mixed = StepHistory(byContext: [:], legacy: Self.thisMacsHistory)
        XCTAssertEqual(mixed.runs(.installPsyNeuLinkUpdate, in: .pnlUpdate), [])
        XCTAssertEqual(mixed.runs(.loadPsyNeuLink, in: .afterUpdate), [])
        XCTAssertEqual(mixed.runs(.loadPsyNeuLink, in: .plain), [3.9, 2.8, 2.8, 33.1, 2.2])
    }

    func testStoredTimingsMigrateWithoutRewritingTheOldKey() throws {
        let suite = "pnv-117-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let old = ["loadPsyNeuLink": [3.9, 2.8, 2.8], "noSuchStep": [1.0]]
        defaults.set(old, forKey: StepTimings.legacyKey)
        let timings = StepTimings(defaults: defaults)

        XCTAssertEqual(timings.history().legacy[.loadPsyNeuLink], [3.9, 2.8, 2.8])
        timings.record(.loadPsyNeuLink, seconds: 30, context: .afterUpdate)
        timings.record(.loadPsyNeuLink, seconds: 2.5, context: .plain)
        let history = timings.history()
        XCTAssertEqual(history.byContext[.afterUpdate]?[.loadPsyNeuLink], [30])
        XCTAssertEqual(history.runs(.loadPsyNeuLink, in: .plain), [3.9, 2.8, 2.8, 2.5])
        // The old key is left exactly as it was.
        XCTAssertEqual(defaults.dictionary(forKey: StepTimings.legacyKey) as? [String: [Double]], old)

        XCTAssertNil(timings.pendingNewFiles)
        timings.pendingNewFiles = .firstStart
        XCTAssertEqual(timings.pendingNewFiles, .firstStart)
        timings.pendingNewFiles = nil
        XCTAssertNil(defaults.object(forKey: StepTimings.newFilesKey))
    }

    // MARK: The warm-up

    func testAnInstantWarmUpIsShownButNotRecorded() {
        var recorded: [ProgressStep: Double] = [:]
        let progress = InstallProgress(
            steps: ProgressPlan.steps(for: .start), startedAt: t0,
            record: { step, seconds, _ in recorded[step] = seconds })
        progress.begin(.startServer, at: at(0))
        progress.apply(line("PNV-START import-psyneulink begin"), at: at(1))
        progress.apply(line("PNV-START import-psyneulink end elapsed=2.8"), at: at(4))
        progress.apply(line("PNV-START warm-worker begin"), at: at(4))
        progress.apply(line("PNV-START warm-worker end elapsed=0.0"), at: at(4.00003))
        XCTAssertEqual(progress.statuses[.warmModelRunner], .done(seconds: 0))
        XCTAssertNil(recorded[.warmModelRunner])
        // The import is timed by the backend's clock, not by when lines arrived.
        XCTAssertEqual(recorded[.loadPsyNeuLink], 2.8)
    }

    func testARealWarmUpIsTimedByTheBackendsClock() {
        var recorded: [ProgressStep: Double] = [:]
        let progress = InstallProgress(
            steps: ProgressPlan.steps(for: .start), startedAt: t0,
            record: { step, seconds, _ in recorded[step] = seconds })
        progress.begin(.startServer, at: at(0))
        progress.apply(line("PNV-START warm-worker begin"), at: at(5))
        // Both lines reach the app at once, but the backend says 2.5 s.
        progress.apply(line("PNV-START warm-worker end elapsed=2.5"), at: at(5))
        XCTAssertEqual(recorded[.warmModelRunner], 2.5)
    }

    // MARK: The log on this Mac

    private func temporaryDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pnv-117-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func sample(_ n: Int, context: StartContext = .plain, total: Double = 6, said: Bool = false,
                        outcome: StartupRecord.Outcome = .started) -> StartupRecord {
        StartupRecord(
            date: t0.addingTimeInterval(Double(n) * 3600), app: "0.6.28", psyNeuView: "0.6.28",
            context: context, steps: ["startServer": 3, "loadPsyNeuLink": total - 3],
            total: total, saidLongerThanUsual: said, outcome: outcome)
    }

    func testEachStartIsAppendedAndTheLogKeepsTheLast200() throws {
        let dir = try temporaryDirectory()
        XCTAssertEqual(StartupTimesLog.read(in: dir), [])
        for n in 0..<205 { try StartupTimesLog.append(sample(n), in: dir) }
        let records = StartupTimesLog.read(in: dir)
        XCTAssertEqual(records.count, StartupTimesLog.keep)
        XCTAssertEqual(records.first, sample(5))
        XCTAssertEqual(records.last, sample(204))
        let text = try String(contentsOf: StartupTimesLog.fileURL(in: dir), encoding: .utf8)
        XCTAssertEqual(text.components(separatedBy: "\n").filter { !$0.isEmpty }.count, 200)
        XCTAssertEqual(StartupTimesLog.fileURL(in: dir).lastPathComponent, "startup-times.jsonl")
    }

    func testALogLineHoldsTimesAndVersionsOnly() throws {
        let text = try XCTUnwrap(StartupTimesLog.line(sample(0, said: true)))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        XCTAssertEqual(Set(object.keys), [
            "date", "app", "psyNeuView", "context", "steps", "total", "saidLongerThanUsual", "outcome",
        ])
        XCTAssertFalse(text.contains("\n"))
        XCTAssertNil(StartupTimesLog.record("not json"))
    }

    func testTheTrackerMakesARecordOfAStart() {
        let progress = InstallProgress(steps: ProgressPlan.steps(for: .start), startedAt: t0)
        _ = play(progress, serverStart(from: 0, server: 3, load: 3))
        let record = progress.startRecord(at: at(6), outcome: .started, appVersion: "0.6.28", psyNeuViewVersion: nil)
        XCTAssertEqual(record?.context, .plain)
        XCTAssertEqual(record?.steps, ["startServer": 3, "loadPsyNeuLink": 3, "warmModelRunner": 0])
        XCTAssertEqual(record?.total, 6)
        XCTAssertEqual(record?.saidLongerThanUsual, false)
        // An install with no server start isn't a start.
        XCTAssertNil(InstallProgress(steps: ProgressPlan.steps(for: .bundledSetup), startedAt: t0)
            .startRecord(outcome: .started, appVersion: "x", psyNeuViewVersion: nil))
    }

    // MARK: Report a Problem

    func testTheDiagnosticsSummary() {
        let utc = TimeZone(identifier: "UTC")!
        var records = (0..<25).map { sample($0) }
        records.append(sample(25, context: .pnlUpdate, total: 80, said: false))
        records.append(sample(26, total: 60, said: true, outcome: .failed))
        let lines = StartupTimesLog.summaryLines(records, timeZone: utc)
        XCTAssertEqual(lines.first, "27 starts logged in ~/Library/Logs/…/startup-times.jsonl")
        XCTAssertTrue(lines.contains(
            "Usual, Plain start (25 starts): whole start 6.0 s; Starting the server 3.0 s, Loading PsyNeuLink 3.0 s"))
        XCTAssertTrue(lines.contains { $0.hasPrefix("Usual, Installing a PsyNeuLink update (1 start): whole start 80.0 s") })
        let recent = lines.filter { $0.hasPrefix("Recent: ") }
        XCTAssertEqual(recent.count, StartupTimesLog.recentShown)
        // Newest first.
        XCTAssertEqual(recent.first, "Recent: 1970-01-13 15:46 · Plain start · 60.0 s · failed · app 0.6.28, "
                       + "PsyNeuView 0.6.28 · said \"Taking longer than usual\"")
        XCTAssertEqual(StartupTimesLog.summaryLines([]), ["No starts logged yet"])
    }

    func testTheReportCarriesTheSummary() {
        var request = ReportSamples.request()
        request.facts.startupTimes = ["3 starts logged in ~/Library/Logs/…/startup-times.jsonl"]
        let files = ReportSamples.build(request)
        XCTAssertTrue(files.markdown.contains("- Startup times on this Mac:\n  - 3 starts logged"))
        let startup = ReportSamples.diagnostics(files)["startup"] as? [String: Any]
        XCTAssertEqual(startup?["startupTimes"] as? [String], request.facts.startupTimes)
        XCTAssertTrue(ProblemReport.preview(.startup, of: request, home: ReportSamples.home)
            .contains("Startup times on this Mac:"))
    }

    // MARK: Settings ▸ About's startup line (#121)

    func testHeadlineIsTheUsualStartOfTheMostCommonKind() {
        XCTAssertNil(StartupTimesLog.headline([]))
        XCTAssertNil(StartupTimesLog.headline([sample(0, outcome: .failed)]))
        let records = [sample(0, total: 5), sample(1, total: 6), sample(2, total: 7),
                       sample(3, context: .afterUpdate, total: 40)]
        XCTAssertEqual(StartupTimesLog.headline(records), "Startup: usually 6.0 s on this Mac (3 starts)")
        XCTAssertEqual(StartupTimesLog.headline([sample(0, context: .afterUpdate, total: 30)]),
                       "Startup: usually 30.0 s after an update on this Mac (1 start)")
        // A tie goes to the plain start.
        XCTAssertEqual(StartupTimesLog.headline([sample(0, total: 6), sample(1, context: .afterUpdate, total: 30)]),
                       "Startup: usually 6.0 s on this Mac (1 start)")
    }
}
