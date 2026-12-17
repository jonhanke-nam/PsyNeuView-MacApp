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
    /// half second, as the view does every second: the estimate, and each
    /// row's colour. Returns the times at which it would have said "Taking
    /// longer than usual".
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
            // The model's own timer, on the test's clock.
            progress.takeALongCheckForAnInstall(at: at(t))
            if progress.estimate(at: at(t)).overrunning { late.append(t) }
            for step in progress.steps { _ = progress.isPastUsual(step, at: at(t)) }
            t += 0.5
        }
        return late
    }

    /// A server start, as the backend reports it, from `t`. The backend
    /// always begins its PsyNeuLink update step; with `update` it installs
    /// one, announced unless `announce` is false.
    private func serverStart(
        from t: Double, server: Double, update: Double? = nil, announce: Bool = true,
        load: Double, warm: Double = 0
    ) -> [Event] {
        var events: [Event] = [
            (t, { p, now in p.begin(.startServer, at: now) }),
            (t + 0.1, { [self] p, now in p.apply(line("PNV-START migrate begin"), at: now) }),
        ]
        var clock = t + server
        events.append((clock, { [self] p, now in p.apply(line("PNV-START pnl-update begin"), at: now) }))
        if let update {
            if announce {
                events.append((clock + 0.05, { p, _ in p.backendAnnouncedPsyNeuLinkInstall() }))
            }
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
            XCTAssertEqual(progress.stepsPastUsual, [])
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
        // startServer's top is 12.9 s, the update check's 10 s (its typical
        // top: no history), loadPsyNeuLink's 12.8 s: 15 s past their sum is
        // 50.7 s into the start.
        XCTAssertEqual(late.first, 51)
        XCTAssertTrue(progress.saidLongerThanUsual)
    }

    // MARK: Checking for a PsyNeuLink update is not installing one (#117)

    /// This Mac's startup log on 2026-12-17, as written before the fix:
    /// every start filed as installing a PsyNeuLink update, and none as
    /// having said "longer than usual". The update step took 0.7 to 2.8 s
    /// when nothing was installed and 78 to 87 s when an update was.
    static let thisMacsLogBeforeTheFix: [String] = [
        #"{"app":"0.6.21-rc3","context":"pnlUpdate","date":"2026-12-11T17:12:02Z","outcome":"started","psyNeuView":"0.6.28-rc3","saidLongerThanUsual":false,"steps":{"createEnvironment":1.4985560178756714,"getPsyNeuView":0.26529204845428467,"installPackages":3.9644479751586914,"installPsyNeuLinkUpdate":0.7,"loadPsyNeuLink":25.7,"prepareFastStart":4.0473819971084595,"python":0.5893930196762085,"startServer":2.3101409673690796,"warmModelRunner":0},"total":39.6995530128479}"#,
        #"{"app":"0.6.21-rc3","context":"pnlUpdate","date":"2026-12-11T17:41:16Z","outcome":"started","psyNeuView":"0.6.28-rc3","saidLongerThanUsual":false,"steps":{"installPsyNeuLinkUpdate":0.8,"loadPsyNeuLink":2.7,"startServer":0.6284710168838501,"warmModelRunner":0},"total":4.238981008529663}"#,
        #"{"app":"0.6.21-rc4","context":"pnlUpdate","date":"2026-12-15T08:48:21Z","outcome":"started","psyNeuView":"0.6.28-rc4","saidLongerThanUsual":false,"steps":{"createEnvironment":2.343153953552246,"getPsyNeuView":0.4342759847640991,"installPackages":61.57573103904724,"installPsyNeuLinkUpdate":80.1,"loadPsyNeuLink":2.8,"prepareFastStart":7.451570987701416,"python":1.0349550247192383,"startServer":5.23811399936676,"warmModelRunner":0},"total":161.10603499412537}"#,
        #"{"app":"0.6.21-rc4","context":"pnlUpdate","date":"2026-12-15T08:54:18Z","outcome":"started","psyNeuView":"0.6.28-rc4","saidLongerThanUsual":false,"steps":{"installPsyNeuLinkUpdate":1.8,"loadPsyNeuLink":2.7,"startServer":0.5022178888320923,"warmModelRunner":0},"total":5.3101630210876465}"#,
        #"{"app":"0.6.21","context":"pnlUpdate","date":"2026-12-15T09:01:35Z","outcome":"started","psyNeuView":"0.6.28","saidLongerThanUsual":false,"steps":{"createEnvironment":2.3675390481948853,"getPsyNeuView":0.33887600898742676,"installPackages":12.703983902931213,"installPsyNeuLinkUpdate":2.8,"loadPsyNeuLink":69.4,"prepareFastStart":10.242416024208069,"python":2.879749059677124,"startServer":6.831230998039246,"warmModelRunner":0},"total":107.90090894699097}"#,
        #"{"app":"0.6.22-rc1","context":"pnlUpdate","date":"2026-12-16T09:38:46Z","outcome":"started","psyNeuView":"0.6.29-rc1","saidLongerThanUsual":false,"steps":{"createEnvironment":1.7605730295181274,"getPsyNeuView":0.3661189079284668,"installPackages":13.627640008926392,"installPsyNeuLinkUpdate":87.2,"loadPsyNeuLink":3.6,"prepareFastStart":9.331876039505005,"python":1.048213005065918,"startServer":5.400475025177002,"warmModelRunner":0},"total":122.48838305473328}"#,
        #"{"app":"0.6.22-rc3","context":"pnlUpdate","date":"2026-12-17T13:41:07Z","outcome":"started","psyNeuView":"0.6.29-rc3","saidLongerThanUsual":false,"steps":{"createEnvironment":1.689207911491394,"getPsyNeuView":0.32938098907470703,"installPackages":11.843484044075012,"installPsyNeuLinkUpdate":77.9,"loadPsyNeuLink":2.9,"prepareFastStart":5.873287081718445,"python":1.69942307472229,"startServer":6.961781978607178,"warmModelRunner":0},"total":109.5313628911972}"#,
    ]

    /// This Mac's `progressStepTimingsByContext` on the same day.
    static let thisMacsStoredTimingsBeforeTheFix: [String: [String: [Double]]] = [
        "afterUpdate": [
            "createEnvironment": [1.50, 2.34, 2.37, 1.76, 1.69],
            "getPsyNeuView": [0.27, 0.43, 0.34, 0.37, 0.33],
            "installPackages": [3.96, 61.58, 12.70, 13.63, 11.84],
            "prepareFastStart": [4.05, 7.45, 10.24, 9.33, 5.87],
            "python": [0.59, 1.03, 2.88, 1.05, 1.70],
            "startServer": [2.31, 5.24, 6.83, 5.40, 6.96],
        ],
        "plain": ["startServer": [0.63, 0.50]],
        "pnlUpdate": [
            "installPsyNeuLinkUpdate": [0.7, 0.8, 80.1, 1.8, 2.8, 87.2, 77.9],
            "loadPsyNeuLink": [25.7, 2.7, 2.8, 2.7, 69.4, 3.6, 2.9],
        ],
    ]

    func testOldLogLinesAreReadAsTheKindOfStartTheyWere() throws {
        let records = Self.thisMacsLogBeforeTheFix.compactMap(StartupTimesLog.record)
        XCTAssertEqual(records.count, 7)
        XCTAssertEqual(records.map(\.context),
                       [.afterUpdate, .plain, .pnlUpdate, .plain, .afterUpdate, .pnlUpdate, .pnlUpdate])
        // A start that installed nothing only checked.
        XCTAssertEqual(records[1].steps["checkPsyNeuLinkUpdate"], 0.8)
        XCTAssertNil(records[1].steps["installPsyNeuLinkUpdate"])
        XCTAssertEqual(records[6].steps["installPsyNeuLinkUpdate"], 77.9)

        let usual = StartupTimesLog.usual(records)
        let install = try XCTUnwrap(usual.first { $0.context == .pnlUpdate })
        XCTAssertEqual(install.starts, 3)
        XCTAssertEqual(install.steps.first { $0.step == .installPsyNeuLinkUpdate }?.seconds, 80.1)
        let plain = try XCTUnwrap(usual.first { $0.context == .plain })
        XCTAssertEqual(plain.starts, 2)
        XCTAssertNil(plain.steps.first { $0.step == .installPsyNeuLinkUpdate })
        let check = try XCTUnwrap(plain.steps.first { $0.step == .checkPsyNeuLinkUpdate })
        XCTAssertEqual(check.seconds, 1.3, accuracy: 1e-9)
        // A line written since the fix is read as it says.
        let since = StartupRecord(
            date: t0, app: "0.6.23", psyNeuView: nil, context: .pnlUpdate,
            steps: ["installPsyNeuLinkUpdate": 5], total: 9, saidLongerThanUsual: false, outcome: .started,
            version: StartupRecord.currentVersion)
        XCTAssertEqual(StartupTimesLog.line(since).flatMap(StartupTimesLog.record), since)
    }

    func testOldStoredTimingsKeepOnlyRealInstallsForTheUpdateKind() throws {
        let suite = "pnv-117-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Self.thisMacsStoredTimingsBeforeTheFix, forKey: StepTimings.byContextKey)
        let timings = StepTimings(defaults: defaults)

        let history = timings.history()
        XCTAssertEqual(history.runs(.installPsyNeuLinkUpdate, in: .pnlUpdate), [80.1, 87.2, 77.9])
        XCTAssertEqual(history.byContext[.pnlUpdate]?[.loadPsyNeuLink], nil)
        XCTAssertEqual(history.byContext[.afterUpdate]?[.startServer], [2.31, 5.24, 6.83, 5.40, 6.96])
        XCTAssertEqual(ProgressEstimate.typicalSeconds(history: history.runs(.installPsyNeuLinkUpdate, in: .pnlUpdate)),
                       80.1)

        // New times go under the new key, after the old ones; the old key
        // is left exactly as it was.
        timings.record(.installPsyNeuLinkUpdate, seconds: 79, context: .pnlUpdate)
        timings.record(.checkPsyNeuLinkUpdate, seconds: 0.9, context: .plain)
        XCTAssertEqual(timings.history().runs(.installPsyNeuLinkUpdate, in: .pnlUpdate), [80.1, 87.2, 77.9, 79])
        XCTAssertEqual(timings.history().runs(.checkPsyNeuLinkUpdate, in: .plain), [0.9])
        XCTAssertEqual(defaults.dictionary(forKey: StepTimings.byContextKey) as? [String: [String: [Double]]],
                       Self.thisMacsStoredTimingsBeforeTheFix)
    }

    /// The 2026-12-17 start, from an app update, with an update to install.
    private func todaysStart(announce: Bool = true) -> [Event] {
        var events: [Event] = []
        var t = 0.0
        for (step, seconds) in [(ProgressStep.getPsyNeuView, 0.3), (.python, 1.7), (.createEnvironment, 1.7),
                                (.installPackages, 11.8), (.prepareFastStart, 5.9)] {
            let begin = t
            events.append((begin, { p, now in p.begin(step, at: now) }))
            t += seconds
            events.append((t, { p, now in p.finish(step, at: now) }))
        }
        return events + serverStart(from: t, server: 7.0, update: 77.9, announce: announce, load: 2.9)
    }

    func testTodaysStartIsComparedWithInstallsAndSaysNothingIsLate() {
        let history = StepTimings.beforeTheFix(StepTimings.parse(Self.thisMacsStoredTimingsBeforeTheFix))
        let progress = InstallProgress(
            steps: ProgressPlan.steps(for: .update), startedAt: t0,
            history: StepHistory(byContext: history), context: .afterUpdate)
        var shownWhileInstalling: String?
        var events = todaysStart()
        events.insert((60, { p, now in
            XCTAssertEqual(p.currentStep, .installPsyNeuLinkUpdate)
            shownWhileInstalling = p.usual(.installPsyNeuLinkUpdate).map(ProgressEstimate.usualPhrase)
            XCTAssertFalse(p.isPastUsual(.installPsyNeuLinkUpdate, at: now))
        }), at: events.firstIndex { $0.0 > 60 } ?? events.count)
        XCTAssertEqual(play(progress, events), [])
        // Not "usually about 1 s" during an 80 s install.
        XCTAssertEqual(shownWhileInstalling, "usually about 80 s")
        XCTAssertFalse(progress.saidLongerThanUsual)
        let record = progress.startRecord(at: at(115), outcome: .started, appVersion: "x", psyNeuViewVersion: nil)
        XCTAssertEqual(record?.context, .pnlUpdate)
        XCTAssertEqual(record?.steps["installPsyNeuLinkUpdate"], 77.9)
    }

    func testAStartThatOnlyChecksIsNotAnUpdateStart() {
        var recorded: [(ProgressStep, StartContext)] = []
        var marked: [StartContext] = []
        let progress = InstallProgress(
            steps: ProgressPlan.steps(for: .start), startedAt: t0,
            record: { step, _, kind in recorded.append((step, kind)) },
            onNewFiles: { marked.append($0) })
        progress.begin(.startServer, at: at(0))
        progress.apply(line("PNV-START pnl-update begin"), at: at(0.5))
        progress.apply(line("PNV-START pnl-update skip detail=no+update+ready"), at: at(1.5))
        XCTAssertEqual(progress.statuses[.checkPsyNeuLinkUpdate], .done(seconds: 1))
        XCTAssertNil(progress.statuses[.installPsyNeuLinkUpdate])
        progress.apply(line("PNV-START import-psyneulink begin"), at: at(1.5))
        progress.apply(line("PNV-START import-psyneulink end elapsed=2.7"), at: at(4.2))
        XCTAssertEqual(progress.currentContext, .plain)
        XCTAssertEqual(recorded.map { $0.0 }, [.startServer, .checkPsyNeuLinkUpdate, .loadPsyNeuLink])
        XCTAssertEqual(recorded.map { $0.1 }, [.plain, .plain, .plain])
        // Nothing was written, so the next start isn't the slow kind.
        XCTAssertEqual(marked, [])
        XCTAssertEqual(progress.startRecord(at: at(5), outcome: .started, appVersion: "x",
                                            psyNeuViewVersion: nil)?.context, .plain)
    }

    func testPullingCheckoutsWithoutAnInstallIsACheck() {
        let progress = InstallProgress(steps: ProgressPlan.steps(for: .start), startedAt: t0)
        progress.begin(.startServer, at: at(0))
        progress.apply(line("PNV-START pnl-update begin"), at: at(1))
        progress.apply(line("PNV-START pnl-update end elapsed=2.8 detail=no%20update%20ready%3B%20pulled%201%20checkout(s)"),
                       at: at(3.8))
        XCTAssertEqual(progress.statuses[.checkPsyNeuLinkUpdate], .done(seconds: 2.8))
        XCTAssertEqual(progress.currentContext, .plain)
    }

    func testTheAnnouncementMayArriveBeforeTheStepBegins() {
        // Its log line and the phase line come on different pipes.
        let progress = InstallProgress(steps: ProgressPlan.steps(for: .start), startedAt: t0)
        progress.begin(.startServer, at: at(0))
        progress.backendAnnouncedPsyNeuLinkInstall()
        progress.apply(line("PNV-START pnl-update begin"), at: at(1))
        XCTAssertEqual(progress.currentStep, .installPsyNeuLinkUpdate)
        XCTAssertEqual(progress.currentContext, .pnlUpdate)
        XCTAssertEqual(progress.context(for: .installPsyNeuLinkUpdate), .pnlUpdate)
        XCTAssertFalse(progress.steps.contains(.checkPsyNeuLinkUpdate))
    }

    func testALongCheckIsTakenForAnInstallUntilItsEndSaysOtherwise() {
        let history: StepHistory = [.checkPsyNeuLinkUpdate: [0.8, 0.9, 1.0]]
        let progress = InstallProgress(steps: ProgressPlan.steps(for: .start), startedAt: t0, history: history)
        progress.begin(.startServer, at: at(0))
        progress.apply(line("PNV-START pnl-update begin"), at: at(1))
        // Drawing the window changes nothing; the model's timer does.
        _ = progress.estimate(at: at(16))
        XCTAssertEqual(progress.currentStep, .checkPsyNeuLinkUpdate)
        progress.takeALongCheckForAnInstall(at: at(15))
        XCTAssertEqual(progress.currentStep, .checkPsyNeuLinkUpdate)
        progress.takeALongCheckForAnInstall(at: at(16))
        XCTAssertEqual(progress.currentStep, .installPsyNeuLinkUpdate)
        XCTAssertEqual(progress.currentContext, .pnlUpdate)
        // The end says it only pulled a checkout: a check after all.
        progress.apply(line("PNV-START pnl-update end elapsed=40 detail=no%20update%20ready%3B%20pulled%202%20checkout(s)"),
                       at: at(41))
        XCTAssertEqual(progress.statuses[.checkPsyNeuLinkUpdate], .done(seconds: 40))
        XCTAssertNil(progress.statuses[.installPsyNeuLinkUpdate])
        XCTAssertEqual(progress.currentContext, .plain)
    }

    func testWhatCountsAsAnInstall() {
        // A failed install installed nothing, announced or not.
        XCTAssertFalse(PsyNeuLinkUpdateOutcome.installed(endDetail: "failed: no network", announced: true))
        XCTAssertTrue(PsyNeuLinkUpdateOutcome.failed(endDetail: "failed: no network"))
        XCTAssertFalse(PsyNeuLinkUpdateOutcome.failed(endDetail: nil))
        XCTAssertTrue(PsyNeuLinkUpdateOutcome.installed(endDetail: nil, announced: true))
        XCTAssertTrue(PsyNeuLinkUpdateOutcome.installed(endDetail: "Updated PrincetonUniversity/PsyNeuLink @ devel.",
                                                        announced: false))
        XCTAssertTrue(PsyNeuLinkUpdateOutcome.installed(endDetail: nil, announced: false))
        XCTAssertFalse(PsyNeuLinkUpdateOutcome.installed(endDetail: "failed: KeyError: x", announced: false))
        XCTAssertFalse(PsyNeuLinkUpdateOutcome.installed(endDetail: "automatic updates are off; pulled 1 checkout(s)",
                                                         announced: false))
        // The line from this Mac's launch log, as the backend logs it.
        XCTAssertTrue(PsyNeuLinkUpdateOutcome.announcesInstall(
            "INFO:     app.services.pnl_updates: pnl_updates: installing the ready update before starting"))
        XCTAssertFalse(PsyNeuLinkUpdateOutcome.announcesInstall(
            "INFO:     app.services.startup_phases: Installing a ready PsyNeuLink update…"))
    }

    func testFastFailedInstallsDoNotBecomeTheUsualInstall() {
        // Offline, each start announces the ready update and fails in a
        // second or two; then one start installs it in 80 s.
        var stored: [StartContext: [ProgressStep: [Double]]] = [:]
        var marked: [StartContext] = []
        func start(_ end: String, elapsed: Double) -> InstallProgress {
            let progress = InstallProgress(
                steps: ProgressPlan.steps(for: .start), startedAt: t0, history: StepHistory(byContext: stored),
                record: { step, seconds, kind in stored[kind, default: [:]][step, default: []].append(seconds) },
                onNewFiles: { marked.append($0) })
            progress.begin(.startServer, at: at(0))
            progress.apply(line("PNV-START pnl-update begin"), at: at(1))
            progress.backendAnnouncedPsyNeuLinkInstall()
            progress.apply(line("PNV-START pnl-update end elapsed=\(elapsed) detail=\(end)"), at: at(1 + elapsed))
            return progress
        }
        for elapsed in [1.2, 2.5, 1.8, 3.0] {
            let failed = start("failed%3A%20no%20network", elapsed: elapsed)
            XCTAssertEqual(failed.statuses[.checkPsyNeuLinkUpdate], .done(seconds: elapsed))
            XCTAssertNil(failed.statuses[.installPsyNeuLinkUpdate])
            XCTAssertEqual(failed.currentContext, .plain)
            XCTAssertEqual(failed.startRecord(at: at(10), outcome: .started, appVersion: "x",
                                              psyNeuViewVersion: nil)?.context, .plain)
        }
        // Not an install, not a check, no new files.
        XCTAssertNil(stored[.pnlUpdate])
        XCTAssertNil(stored[.plain]?[.checkPsyNeuLinkUpdate])
        XCTAssertEqual(marked, [])

        let installed = start("Updated%20PsyNeuLink", elapsed: 80)
        XCTAssertEqual(installed.currentContext, .pnlUpdate)
        XCTAssertEqual(stored[.pnlUpdate]?[.installPsyNeuLinkUpdate], [80])
        XCTAssertEqual(marked, [.afterUpdate])

        // The next install is told the real time, not "about 2 s".
        let next = InstallProgress(steps: ProgressPlan.steps(for: .start), startedAt: t0,
                                   history: StepHistory(byContext: stored))
        next.begin(.startServer, at: at(0))
        next.backendAnnouncedPsyNeuLinkInstall()
        next.apply(line("PNV-START pnl-update begin"), at: at(1))
        XCTAssertEqual(next.usual(.installPsyNeuLinkUpdate), 80)
        XCTAssertFalse(next.isPastUsual(.installPsyNeuLinkUpdate, at: at(60)))
    }

    func testOldFirstStartChecksAreNotKeptAsInstalls() throws {
        // Before the fix a first start filed its 1 s check as an install.
        let old: [String: [String: [Double]]] = [
            "firstStart": ["installPsyNeuLinkUpdate": [0.9, 1.1, 82.0], "loadPsyNeuLink": [40, 45]],
        ]
        let suite = "pnv-117-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(old, forKey: StepTimings.byContextKey)
        let history = StepTimings(defaults: defaults).history()
        XCTAssertEqual(history.byContext[.firstStart]?[.installPsyNeuLinkUpdate], [82.0])
        XCTAssertEqual(history.byContext[.firstStart]?[.loadPsyNeuLink], [40, 45])
        // Only checks: the step's list goes, the kind's other steps stay.
        let onlyChecks = StepTimings.beforeTheFix(StepTimings.parse(
            ["firstStart": ["installPsyNeuLinkUpdate": [0.9, 1.1]]]))
        XCTAssertNil(onlyChecks[.firstStart])

        // And the startup log's old first-start lines.
        let checked = try XCTUnwrap(StartupTimesLog.record(
            #"{"app":"0.6.21","context":"firstStart","date":"2026-12-11T17:12:02Z","outcome":"started","saidLongerThanUsual":false,"steps":{"installPackages":200,"installPsyNeuLinkUpdate":0.9,"loadPsyNeuLink":40,"startServer":3},"total":250}"#))
        XCTAssertEqual(checked.context, .firstStart)
        XCTAssertEqual(checked.steps["checkPsyNeuLinkUpdate"], 0.9)
        XCTAssertNil(checked.steps["installPsyNeuLinkUpdate"])
        let installed = try XCTUnwrap(StartupTimesLog.record(
            #"{"app":"0.6.21","context":"firstStart","date":"2026-12-11T17:12:02Z","outcome":"started","saidLongerThanUsual":false,"steps":{"installPsyNeuLinkUpdate":82,"startServer":3},"total":90}"#))
        XCTAssertEqual(installed.steps["installPsyNeuLinkUpdate"], 82)
        XCTAssertNil(installed.steps["checkPsyNeuLinkUpdate"])
    }

    func testALongCheckIsNotLateBeforeItIsSorted() throws {
        // The announcement never arrives. The check's usual top is about
        // 11 s; it becomes an install at 15 s.
        let history: StepHistory = [.checkPsyNeuLinkUpdate: [0.8, 0.9, 1.0]]
        let progress = InstallProgress(steps: ProgressPlan.steps(for: .start), startedAt: t0, history: history)
        progress.begin(.startServer, at: at(0))
        progress.apply(line("PNV-START pnl-update begin"), at: at(1))
        for t in stride(from: 1.0, through: 15.5, by: 0.5) {
            XCTAssertFalse(progress.isPastUsual(.checkPsyNeuLinkUpdate, at: at(t)), "at \(t) s")
        }
        XCTAssertFalse(progress.saidLongerThanUsual)
        XCTAssertEqual(progress.stepsPastUsual, [])
        progress.takeALongCheckForAnInstall(at: at(16))
        XCTAssertEqual(progress.currentStep, .installPsyNeuLinkUpdate)
        let record = progress.startRecord(at: at(17), outcome: .started, appVersion: "x", psyNeuViewVersion: nil)
        XCTAssertNil(record?.stepsPastUsual)
    }

    func testAnOrangeRowIsNamedAsTheStepItEndedAs() throws {
        // Taken for an install at 15 s and late against 1 s installs; its
        // end then says it only pulled checkouts.
        let history = StepHistory(byContext: [.pnlUpdate: [.installPsyNeuLinkUpdate: [1, 1, 1]]])
        let progress = InstallProgress(steps: ProgressPlan.steps(for: .start), startedAt: t0, history: history)
        progress.begin(.startServer, at: at(0))
        progress.apply(line("PNV-START pnl-update begin"), at: at(1))
        progress.takeALongCheckForAnInstall(at: at(16))
        XCTAssertTrue(progress.isPastUsual(.installPsyNeuLinkUpdate, at: at(16)))
        progress.apply(line("PNV-START pnl-update end elapsed=20 detail=no%20update%20ready%3B%20pulled%202%20checkout(s)"),
                       at: at(21))
        let record = try XCTUnwrap(
            progress.startRecord(at: at(22), outcome: .started, appVersion: "x", psyNeuViewVersion: nil))
        XCTAssertTrue(record.saidLongerThanUsual)
        XCTAssertEqual(record.stepsPastUsual, ["checkPsyNeuLinkUpdate"])
        for name in record.stepsPastUsual ?? [] { XCTAssertNotNil(record.steps[name]) }
    }

    // MARK: Saying it was longer than usual (#117)

    func testAnOrangeRowIsLoggedAsLongerThanUsual() throws {
        // Today's start as the window saw it before the fix: the update step's
        // history mixed checks and installs, so "usually about 1 s".
        let mixed = StepHistory(byContext: [
            .pnlUpdate: [.installPsyNeuLinkUpdate: [0.7, 0.8, 80.1, 1.8, 2.8, 87.2]],
        ])
        let progress = InstallProgress(
            steps: ProgressPlan.steps(for: .update), startedAt: t0, history: mixed, context: .afterUpdate)
        XCTAssertEqual(play(progress, todaysStart()), [])
        XCTAssertTrue(progress.saidLongerThanUsual)
        XCTAssertEqual(progress.stepsPastUsual, [.installPsyNeuLinkUpdate])
        let record = progress.startRecord(at: at(115), outcome: .started, appVersion: "x", psyNeuViewVersion: nil)
        XCTAssertEqual(record?.saidLongerThanUsual, true)
        XCTAssertEqual(record?.stepsPastUsual, ["installPsyNeuLinkUpdate"])
        let text = StartupTimesLog.recentLine(try XCTUnwrap(record), timeZone: TimeZone(identifier: "UTC")!)
        XCTAssertTrue(text.hasSuffix(" · said it was taking longer than usual (Installing the PsyNeuLink update)"))
    }

    func testTheStalledNoteIsLoggedAsLongerThanUsual() {
        let progress = InstallProgress(
            steps: ProgressPlan.steps(for: .start), startedAt: t0,
            history: StepHistory(byContext: [.pnlUpdate: [.installPsyNeuLinkUpdate: [80, 80, 80]]]))
        progress.begin(.startServer, at: at(0))
        progress.backendAnnouncedPsyNeuLinkInstall()
        progress.apply(line("PNV-START pnl-update begin"), at: at(1))
        // Not yet: 1200 s is the stall line for an install.
        XCTAssertFalse(progress.estimate(at: at(1100)).stalled)
        XCTAssertFalse(progress.saidLongerThanUsual)
        let estimate = progress.estimate(at: at(1202))
        XCTAssertTrue(estimate.stalled)
        XCTAssertFalse(estimate.overrunning)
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
        // Looking for an update isn't installing one (#117).
        XCTAssertEqual(progress.currentContext, .plain)
        progress.backendAnnouncedPsyNeuLinkInstall()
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
            total: total, saidLongerThanUsual: said, outcome: outcome, version: StartupRecord.currentVersion)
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
            "date", "app", "psyNeuView", "context", "steps", "total", "saidLongerThanUsual", "outcome", "version",
        ])
        XCTAssertEqual(object["version"] as? Int, StartupRecord.currentVersion)
        XCTAssertFalse(text.contains("\n"))
        XCTAssertNil(StartupTimesLog.record("not json"))
    }

    func testTheTrackerMakesARecordOfAStart() {
        let progress = InstallProgress(steps: ProgressPlan.steps(for: .start), startedAt: t0)
        _ = play(progress, serverStart(from: 0, server: 3, load: 3))
        let record = progress.startRecord(at: at(6), outcome: .started, appVersion: "0.6.28", psyNeuViewVersion: nil)
        XCTAssertEqual(record?.context, .plain)
        XCTAssertEqual(record?.steps, [
            "startServer": 3, "checkPsyNeuLinkUpdate": 0, "loadPsyNeuLink": 3, "warmModelRunner": 0,
        ])
        XCTAssertNil(record?.stepsPastUsual)
        XCTAssertEqual(record?.version, StartupRecord.currentVersion)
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
                       + "PsyNeuView 0.6.28 · said it was taking longer than usual")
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
