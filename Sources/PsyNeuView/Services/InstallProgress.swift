import Foundation
import Observation

/// Follows one install or start as it happens, for the progress view (#196).
///
/// Holds when each step began and how long finished ones took; the estimate
/// itself is `ProgressEstimate`, which is pure. Finished steps' times are
/// handed to `record`, so the next run's estimate is this Mac's own.
@MainActor
@Observable
final class InstallProgress {
    enum Tracked: Equatable {
        case pending
        case running(since: Date)
        case done(seconds: Double)
        /// Not needed on this path, with the reason when one was given (#232).
        case skipped(reason: String?)
        case failed(String)
    }

    /// A part of a step, timed on its own (#215): a phase of the package
    /// install read from pip's or uv's output, or the moment the server
    /// answered /health. Not shown on the checklist; carried in the boot
    /// report and Report a Problem, where "install took 240 s" needs to say
    /// which 240 s.
    struct Detail: Equatable, Codable, Sendable {
        /// Stable, for comparing runs: "psyneulink/resolveAndDownload".
        var id: String
        var title: String
        var seconds: Double
        /// Bytes downloaded, when known.
        var bytes: Int64?
    }

    /// The steps, in order. A step the backend only sometimes runs — the
    /// PsyNeuLink update — is inserted when it begins (#232).
    private(set) var steps: [ProgressStep]
    let startedAt: Date
    private(set) var statuses: [ProgressStep: Tracked]
    /// Details noted under each step, in the order they were noted.
    private(set) var details: [ProgressStep: [Detail]] = [:]
    /// Whether the backend has reported any phase of its start (#232). Nil
    /// until /health answers or a phase line arrives.
    private(set) var sawServerPhases = false
    @ObservationIgnored private let history: StepHistory
    @ObservationIgnored private let record: (ProgressStep, Double, StartContext) -> Void
    @ObservationIgnored private let onNewFiles: (StartContext) -> Void
    /// The kind of start this began as (#117): an update or a first start
    /// is known from the path; a plain start may turn into another kind.
    let baseContext: StartContext
    /// The kind of start each step began in: its time is recorded there, and
    /// compared with that kind's history while it runs.
    @ObservationIgnored private var beganIn: [ProgressStep: StartContext] = [:]
    /// Whether the window said this start was taking longer than usual, in
    /// any of its ways, for the startup log (#117): the "Taking longer than
    /// usual" note, the stalled note, or a step's row turned orange.
    @ObservationIgnored private(set) var saidLongerThanUsual = false
    /// The steps whose rows turned orange, past their usual time, in order.
    @ObservationIgnored private(set) var stepsPastUsual: [ProgressStep] = []
    /// The backend said it is installing a PsyNeuLink update (#117).
    @ObservationIgnored private(set) var psyNeuLinkInstallAnnounced = false
    /// Whether this start has been written to the startup log already.
    @ObservationIgnored var logged = false
    /// Wakes when a check has run `PsyNeuLinkUpdateOutcome.installedAtLeast`
    /// seconds, to take it for an install (#117). Kept off the view's
    /// redraw, which must not change what it is drawing.
    @ObservationIgnored private var longCheckTimer: Task<Void, Never>?

    init(
        steps: [ProgressStep],
        startedAt: Date = Date(),
        history: StepHistory = [:],
        context: StartContext = .plain,
        record: @escaping (ProgressStep, Double, StartContext) -> Void = { _, _, _ in },
        onNewFiles: @escaping (StartContext) -> Void = { _ in }
    ) {
        self.steps = steps
        self.startedAt = startedAt
        self.history = history
        self.baseContext = context
        self.record = record
        self.onNewFiles = onNewFiles
        self.statuses = Dictionary(uniqueKeysWithValues: steps.map { ($0, .pending) })
    }

    /// One backed by this Mac's stored timings. With no `context`, a start
    /// after an install that wrote packages, and no start since, is that
    /// install's kind; any other is a plain start (#117).
    static func recorded(_ steps: [ProgressStep], context: StartContext? = nil) -> InstallProgress {
        let timings = StepTimings()
        return InstallProgress(
            steps: steps, history: timings.history(),
            context: context ?? timings.pendingNewFiles ?? .plain,
            record: { step, seconds, context in timings.record(step, seconds: seconds, context: context) },
            onNewFiles: { context in timings.pendingNewFiles = context })
    }

    /// The kind of start this is now (#117). A first start stays one; a
    /// start that installs a PsyNeuLink update becomes that kind once the
    /// update begins; one that has written packages is an after-update start.
    var currentContext: StartContext {
        if baseContext == .firstStart { return .firstStart }
        if let status = statuses[.installPsyNeuLinkUpdate] {
            if case .skipped = status {} else { return .pnlUpdate }
        }
        if baseContext != .plain { return baseContext }
        let wroteNewFiles = statuses.contains { step, status in
            ProgressStep.writesNewFiles.contains(step) && status.isDone
        }
        return wroteNewFiles ? .afterUpdate : .plain
    }

    /// The kind of start a step is compared within: the one it began in, or
    /// for a step not yet begun, the current one.
    func context(for step: ProgressStep) -> StartContext {
        beganIn[step] ?? currentContext
    }

    /// The runs "usual" is made of for a step, in its kind of start.
    func runs(_ step: ProgressStep) -> [Double] {
        history.runs(step, in: context(for: step))
    }

    /// Steps that are slow by nature in their kind of start (#117).
    var knownSlowSteps: Set<ProgressStep> {
        Set(steps.filter { StartContext.isKnownSlow($0, in: context(for: $0)) })
    }

    /// A warm-up shorter than this was done before it was asked for (the
    /// runner is ready once PsyNeuLink is imported): its begin and end
    /// arrive together, and its time says nothing about a real one (#117).
    static let instantWarmUp: Double = 0.1

    func begin(_ step: ProgressStep, at now: Date = Date()) {
        guard statuses[step] != nil else { return }
        // Anything earlier still pending was not needed on this path.
        for earlier in steps.prefix(while: { $0 != step }) where statuses[earlier] == .pending {
            statuses[earlier] = .skipped(reason: nil)
        }
        beganIn[step] = currentContext
        statuses[step] = .running(since: now)
    }

    /// Finish a step. `seconds`, when given, is its time by the clock that
    /// ran it (the backend's own, for a server phase) rather than the time
    /// between the two lines arriving here. With `recorded` false the step
    /// is shown done but its time is no one's usual, and it marks no new
    /// files (a PsyNeuLink update that failed, #117).
    func finish(
        _ step: ProgressStep, at now: Date = Date(), seconds measured: Double? = nil, recorded: Bool = true
    ) {
        guard let status = statuses[step] else { return }
        switch status {
        case .running(let since):
            let seconds = measured ?? now.timeIntervalSince(since)
            let kind = context(for: step)
            statuses[step] = .done(seconds: seconds)
            guard recorded else { return }
            // An instant warm-up isn't a run of the warm-up (#117).
            if !(step == .warmModelRunner && seconds < Self.instantWarmUp) {
                record(step, seconds, kind)
            }
            if ProgressStep.writesNewFiles.contains(step) {
                onNewFiles(kind == .firstStart ? .firstStart : .afterUpdate)
            }
        case .pending:
            statuses[step] = .skipped(reason: nil)
        case .done, .skipped, .failed:
            break
        }
    }

    /// The step was not needed, and this is why — "already up to date". A
    /// step that was running while that was found out (a check that came
    /// back with nothing to do) is skipped too, and its time isn't recorded
    /// as a run (#232).
    func skip(_ step: ProgressStep, reason: String?) {
        guard let status = statuses[step] else { return }
        switch status {
        case .pending, .running:
            statuses[step] = .skipped(reason: reason)
        case .done, .skipped, .failed:
            break
        }
    }

    func fail(_ step: ProgressStep, reason: String) {
        guard statuses[step] != nil else { return }
        statuses[step] = .failed(reason)
    }

    /// Fail whichever step is in progress, if any.
    func failCurrent(reason: String) {
        if let step = currentStep { fail(step, reason: reason) }
    }

    /// Add a step the plan didn't list, right after another (#232): the
    /// backend installs a PsyNeuLink update only sometimes, and the step
    /// appears when it does rather than reading "not needed" every other day.
    func insert(_ step: ProgressStep, after anchor: ProgressStep) {
        guard statuses[step] == nil else { return }
        let index = steps.firstIndex(of: anchor).map { $0 + 1 } ?? steps.count
        steps.insert(step, at: index)
        statuses[step] = .pending
    }

    /// Record a timed part of a step (#215). Ignored for a step this path
    /// doesn't show, like the installer's own changes are.
    func note(_ detail: Detail, under step: ProgressStep) {
        guard statuses[step] != nil else { return }
        details[step, default: []].append(detail)
    }

    /// A line said under the checklist while a step waits on something
    /// outside it (#160): "GitHub refused the PsyNeuLink download; trying
    /// again in 15 s". Nil to clear it.
    private(set) var stepNote: String?

    func say(_ note: String?, on step: ProgressStep) {
        guard statuses[step] != nil else { return }
        stepNote = note
    }

    /// Whether a step is still to come: the start that follows a repair or an
    /// update continues the same checklist rather than starting a new one.
    func isPending(_ step: ProgressStep) -> Bool {
        statuses[step] == .pending
    }

    var currentStep: ProgressStep? {
        steps.first { if case .running = statuses[$0] { return true } else { return false } }
    }

    var hasFailed: Bool {
        statuses.values.contains { if case .failed = $0 { return true } else { return false } }
    }

    /// What a step usually takes on this Mac, from its previous launches, or
    /// nil before there are any (#232).
    func usual(_ step: ProgressStep) -> Double? {
        ProgressEstimate.typicalSeconds(history: runs(step))
    }

    /// Whether a step in progress has run past the top of its own range:
    /// its row says so, the start as a whole may still be on time (#117).
    ///
    /// The view colours the row orange whenever this is true, so it is
    /// noted for the startup log (#117).
    ///
    /// Never for the check: one that runs long is an install whose
    /// announcement hasn't arrived, and becomes one at
    /// `PsyNeuLinkUpdateOutcome.installedAtLeast`, judged then against
    /// installs. Until then it isn't late, only not yet sorted.
    func isPastUsual(_ step: ProgressStep, at now: Date = Date()) -> Bool {
        guard step != .checkPsyNeuLinkUpdate,
              case .running(let since) = statuses[step] ?? .pending else { return false }
        let past = now.timeIntervalSince(since) > ProgressEstimate.expected(step, history: runs(step)).upperBound
        if past {
            saidLongerThanUsual = true
            if !stepsPastUsual.contains(step) { stepsPastUsual.append(step) }
        }
        return past
    }

    /// Follow the installer's own step list (`Installer.onStepChange`).
    /// Steps this path doesn't show are ignored.
    func apply(_ step: InstallStep, _ status: InstallStepStatus, at now: Date = Date()) {
        let mapped = ProgressStep(step)
        switch status {
        case .pending: break
        case .running: begin(mapped, at: now)
        case .completed: finish(mapped, at: now)
        case .skipped(let reason): skip(mapped, reason: reason)
        case .failed(let reason): fail(mapped, reason: reason)
        }
    }

    func states(at now: Date = Date()) -> [ProgressEstimate.StepState] {
        steps.map { step in
            let status: ProgressEstimate.StepState.Status
            switch statuses[step] ?? .pending {
            case .pending: status = .pending
            case .running(let since): status = .running(elapsed: now.timeIntervalSince(since))
            case .done(let seconds): status = .done(seconds: seconds)
            case .skipped(let reason): status = .skipped(reason: reason)
            case .failed: status = .failed
            }
            return ProgressEstimate.StepState(step: step, status: status)
        }
    }

    func estimate(at now: Date = Date()) -> ProgressEstimate.Estimate {
        let runs = Dictionary(uniqueKeysWithValues: steps.map { ($0, self.runs($0)) })
        let estimate = ProgressEstimate.estimate(states(at: now), history: runs, knownSlow: knownSlowSteps)
        // The window shows its orange note whenever either is set (#117).
        if estimate.overrunning || estimate.stalled { saidLongerThanUsual = true }
        return estimate
    }

    /// Why the start is slow, when there is a reason (#228, #117): what a
    /// known-slow step is doing, or that new files are being checked.
    func slowStartNotice(at now: Date = Date()) -> String? {
        let current = states(at: now)
        let kind = currentContext
        return ProgressEstimate.knownSlowNotice(current, context: kind, usual: { self.usual($0) })
            ?? ProgressEstimate.slowStartNotice(current, wroteNewFiles: kind != .plain)
    }

    func elapsed(at now: Date = Date()) -> Double {
        now.timeIntervalSince(startedAt)
    }
}

extension InstallProgress.Tracked {
    var isDone: Bool { if case .done = self { return true } else { return false } }
}

// MARK: - The server's own phases (#232)

extension InstallProgress {

    /// Follow a phase the backend reported on its standard output.
    ///
    /// `migrate` is part of "Starting the server". `pnl-update` becomes a step
    /// of its own the moment it begins — it can take minutes, and a step
    /// that reads "not needed" on every other launch would be noise. The
    /// import and the warm-up are the two steps after it. `ready` closes
    /// whatever is still running; /health follows it.
    func apply(_ phase: StartPhase, at now: Date = Date()) {
        guard statuses[.startServer] != nil else { return }
        sawServerPhases = true
        switch (phase.phase, phase.event) {
        case (.migrate, .begin):
            if statuses[.startServer] == .pending { begin(.startServer, at: now) }
        case (.migrate, .end), (.migrate, .skip):
            break
        case (.pnlUpdate, .begin):
            // A check until the backend says it is installing (#117).
            insert(.checkPsyNeuLinkUpdate, after: .startServer)
            finish(.startServer, at: now)
            begin(.checkPsyNeuLinkUpdate, at: now)
            if psyNeuLinkInstallAnnounced { becomeInstall() } else { startLongCheckTimer(since: now) }
        case (.pnlUpdate, .end):
            if PsyNeuLinkUpdateOutcome.installed(endDetail: phase.detail, announced: psyNeuLinkInstallAnnounced) {
                becomeInstall()
                finish(.installPsyNeuLinkUpdate, at: now, seconds: phase.elapsed)
            } else {
                // A failed update, announced or not, installed nothing: it
                // is shown as the check it turned out to be, and its time
                // goes into no one's usual (#117).
                becomeCheck()
                finish(.checkPsyNeuLinkUpdate, at: now, seconds: phase.elapsed,
                       recorded: !PsyNeuLinkUpdateOutcome.failed(endDetail: phase.detail))
            }
        case (.pnlUpdate, .skip):
            // Nothing to install: a check, timed like one, closed now
            // rather than left running until the import begins.
            becomeCheck()
            finish(.checkPsyNeuLinkUpdate, at: now)
        case (.importPsyNeuLink, .begin):
            finishServerStepsBefore(.loadPsyNeuLink, at: now)
            begin(.loadPsyNeuLink, at: now)
        case (.importPsyNeuLink, .end):
            finish(.loadPsyNeuLink, at: now, seconds: phase.elapsed)
        case (.importPsyNeuLink, .skip):
            finishServerStepsBefore(.loadPsyNeuLink, at: now)
            skip(.loadPsyNeuLink, reason: phase.detail ?? "already loaded")
        case (.warmWorker, .begin):
            finishServerStepsBefore(.warmModelRunner, at: now)
            begin(.warmModelRunner, at: now)
        case (.warmWorker, .end):
            // By the backend's clock: its begin and end lines can reach the
            // app together, which timed every warm-up as nothing (#117).
            finish(.warmModelRunner, at: now, seconds: phase.elapsed)
        case (.warmWorker, .skip):
            finishServerStepsBefore(.warmModelRunner, at: now)
            skip(.warmModelRunner, reason: phase.detail ?? "already warm")
        case (.ready, .begin), (.ready, .skip):
            break
        case (.ready, .end):
            for step in ProgressStep.allServerSteps where statuses[step] != nil {
                if case .running = statuses[step] { finish(step, at: now) }
            }
        }
        // The backend's own clock for the phase, for the report (#215).
        if phase.event == .end, let seconds = phase.elapsed {
            var under: ProgressStep = phase.step ?? .startServer
            if under == .installPsyNeuLinkUpdate && statuses[under] == nil { under = .checkPsyNeuLinkUpdate }
            let id = phase.phase == .ready ? "backend-total" : "backend/\(phase.phase.rawValue)"
            let title = phase.phase == .ready ? "backend: ready, total" : phase.title
            note(Detail(id: id, title: title, seconds: seconds, bytes: nil), under: under)
        }
    }

    /// The server answered /health: everything is up. Server steps still
    /// running finish now; ones never begun were covered by "Starting the
    /// server" on a backend that reports no phases, and are said to be —
    /// skipped with that reason, not hidden (#232).
    func serverAnsweredHealth(at now: Date = Date()) {
        guard statuses[.startServer] != nil else { return }
        for step in steps where ProgressStep.allServerSteps.contains(step) {
            switch statuses[step] ?? .pending {
            case .running:
                finish(step, at: now)
            case .pending:
                skip(step, reason: sawServerPhases ? nil : "counted in Starting the server")
            case .done, .skipped, .failed:
                break
            }
        }
    }

    /// The backend said it is installing a PsyNeuLink update (#117): the
    /// check in progress is an install, and is compared with installs.
    /// Its log line and the phase lines come on different pipes, so this
    /// can arrive before the check begins; the check then begins as one.
    func backendAnnouncedPsyNeuLinkInstall() {
        psyNeuLinkInstallAnnounced = true
        if case .running = statuses[.checkPsyNeuLinkUpdate] { becomeInstall() }
    }

    /// A check that runs past `PsyNeuLinkUpdateOutcome.installedAtLeast`
    /// is an install whose announcement hasn't arrived. Its `end` line
    /// still decides in the end. Called by `longCheckTimer`, not by the
    /// view.
    func takeALongCheckForAnInstall(at now: Date = Date()) {
        guard case .running(let since) = statuses[.checkPsyNeuLinkUpdate],
              now.timeIntervalSince(since) >= PsyNeuLinkUpdateOutcome.installedAtLeast else { return }
        becomeInstall()
    }

    /// Look again when the check that began at `since` has run long enough
    /// to be an install. The wait is on the real clock, from now: `since`
    /// is the moment the phase line arrived, a moment ago.
    private func startLongCheckTimer(since: Date) {
        longCheckTimer?.cancel()
        let wait = PsyNeuLinkUpdateOutcome.installedAtLeast
        longCheckTimer = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.takeALongCheckForAnInstall(at: since.addingTimeInterval(wait))
        }
    }

    /// Turn the check, wherever it stands, into the install step, in the
    /// install kind of start.
    private func becomeInstall() {
        guard let status = statuses[.checkPsyNeuLinkUpdate] else { return }
        replace(.checkPsyNeuLinkUpdate, with: .installPsyNeuLinkUpdate, status: status)
        beganIn[.installPsyNeuLinkUpdate] = baseContext == .firstStart ? .firstStart : .pnlUpdate
    }

    /// Turn an install that installed nothing back into the check, in the
    /// kind of start it began in.
    private func becomeCheck() {
        guard let status = statuses[.installPsyNeuLinkUpdate] else { return }
        replace(.installPsyNeuLinkUpdate, with: .checkPsyNeuLinkUpdate, status: status)
        beganIn[.checkPsyNeuLinkUpdate] = currentContext
    }

    private func replace(_ old: ProgressStep, with new: ProgressStep, status: Tracked) {
        // Sorted now, one way or the other: nothing left to wait for.
        longCheckTimer?.cancel()
        longCheckTimer = nil
        if let index = steps.firstIndex(of: old) { steps[index] = new }
        // An orange row keeps its colour under the step's new name.
        if let index = stepsPastUsual.firstIndex(of: old) {
            if stepsPastUsual.contains(new) { stepsPastUsual.remove(at: index) } else { stepsPastUsual[index] = new }
        }
        statuses[old] = nil
        statuses[new] = status
        if let notes = details.removeValue(forKey: old) { details[new, default: []] += notes }
        beganIn[old] = nil
    }

    /// Close the server steps that come before `step` in the list and are
    /// still running: a phase that begins ends the one before it even when
    /// the backend's `end` line was lost.
    private func finishServerStepsBefore(_ step: ProgressStep, at now: Date) {
        for earlier in steps.prefix(while: { $0 != step })
        where ProgressStep.allServerSteps.contains(earlier) {
            if case .running = statuses[earlier] { finish(earlier, at: now) }
        }
    }
}

// MARK: - The startup log (#117)

extension InstallProgress {
    /// This start, for `StartupTimesLog`: each step that ran and its time,
    /// the whole start, its kind, and whether it said "longer than usual".
    /// Nil for an install with no server start.
    func startRecord(
        at now: Date = Date(), outcome: StartupRecord.Outcome, appVersion: String, psyNeuViewVersion: String?
    ) -> StartupRecord? {
        guard statuses[.startServer] != nil else { return nil }
        var times: [String: Double] = [:]
        for step in steps {
            switch statuses[step] ?? .pending {
            case .done(let seconds): times[step.rawValue] = seconds
            case .running(let since): times[step.rawValue] = now.timeIntervalSince(since)
            case .pending, .skipped, .failed: break
            }
        }
        let pastUsual = stepsPastUsual.map(\.rawValue).filter { times[$0] != nil }
        return StartupRecord(
            date: startedAt, app: appVersion, psyNeuView: psyNeuViewVersion, context: currentContext,
            steps: times, total: elapsed(at: now), saidLongerThanUsual: saidLongerThanUsual, outcome: outcome,
            // Only steps the record holds: an orange row it can't name
            // would point at nothing.
            stepsPastUsual: pastUsual.isEmpty ? nil : pastUsual,
            version: StartupRecord.currentVersion)
    }
}

// MARK: - For the report

extension InstallProgress {
    /// The checklist in words, for Report a Problem (#202), each step followed
    /// by its timed parts (#215), so a user's real timings reach us.
    func reportSteps(at now: Date = Date()) -> [ProblemReport.Step] {
        steps.flatMap { step -> [ProblemReport.Step] in
            let status: String
            switch statuses[step] ?? .pending {
            case .pending: status = "not reached"
            case .running(let since):
                status = String(format: "running for %.1f s", now.timeIntervalSince(since))
            case .skipped(let reason):
                status = reason.map { "not needed (\($0))" } ?? "not needed"
            case .done(let seconds): status = String(format: "done in %.1f s", seconds)
            case .failed(let reason): status = "failed: \(reason)"
            }
            let parts = (details[step] ?? []).map { d in
                ProblemReport.Step(title: "    \(d.title)", status: Self.describe(d))
            }
            return [ProblemReport.Step(title: step.title, status: status)] + parts
        }
    }

    /// "12.3 s", or "95.0 s, 310.2 MB downloaded".
    static func describe(_ d: Detail) -> String {
        var text = String(format: "%.1f s", d.seconds)
        if let bytes = d.bytes {
            text += ", \(InstallTimeline.format(bytes: bytes)) downloaded"
        }
        return text
    }

    /// Every step and detail with a time, for the boot report (#215): a step
    /// still running counts up to `now`, so a report written the moment the
    /// server answers still carries that step.
    func bootTimings(at now: Date = Date()) -> [BootReport.StepTiming] {
        var out: [BootReport.StepTiming] = []
        for step in steps {
            let seconds: Double?
            switch statuses[step] ?? .pending {
            case .running(let since): seconds = now.timeIntervalSince(since)
            case .done(let s): seconds = s
            case .pending, .skipped, .failed: seconds = nil
            }
            out.append(BootReport.StepTiming(id: step.rawValue, title: step.title, seconds: seconds, bytes: nil))
            for d in details[step] ?? [] {
                out.append(BootReport.StepTiming(
                    id: "\(step.rawValue)/\(d.id)", title: d.title, seconds: d.seconds, bytes: d.bytes))
            }
        }
        return out
    }
}
