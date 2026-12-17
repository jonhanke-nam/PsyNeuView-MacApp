import Foundation

/// The steps of installing and starting PsyNeuView, as the user sees them
/// (#196).
///
/// The starting window used to show a spinner and "Still starting", with no
/// idea how far along it was or how long was left. A first install plus first
/// start takes several minutes, and from outside it looked the same as a hang
/// — a real hang (#185) looked exactly like it. Each step here has a plain
/// title and a typical duration, so progress can be shown as a checklist with
/// a time-remaining range.
enum ProgressStep: String, CaseIterable, Codable, Sendable {
    case developerTools
    case githubSignIn
    case python
    case node
    case clonePsyNeuLink
    case getPsyNeuView
    case createEnvironment
    case installPackages
    /// Bytecode and the font cache, so the first start is fast (#223).
    case prepareFastStart
    case installNodePackages
    case buildFrontend
    // A checkout start (#232): what a `git pull` may make necessary.
    case pullCheckout
    case checkNodePackages
    case rebuildFrontend
    case updatePythonPackages
    // Every start (#232): the server, as it reports its own phases.
    case startServer
    /// The backend's start-time look for a ready PsyNeuLink update (#232),
    /// when it finds nothing to install: about a second (#117).
    case checkPsyNeuLinkUpdate
    /// Shown only when the backend really installs one (#232, #117): on
    /// this Mac it takes 78 to 87 s.
    case installPsyNeuLinkUpdate
    case loadPsyNeuLink
    case warmModelRunner

    var title: String {
        switch self {
        case .developerTools: return "Check developer tools"
        case .githubSignIn: return "Sign in to GitHub"
        case .python: return "Set up Python"
        case .node: return "Set up Node.js"
        case .clonePsyNeuLink: return "Clone PsyNeuLink"
        case .getPsyNeuView: return "Install PsyNeuView"
        case .createEnvironment: return "Create the Python environment"
        case .installPackages: return "Install PsyNeuLink and Python packages"
        case .prepareFastStart: return "Preparing Python for a fast first start"
        case .installNodePackages: return "Install Node.js packages"
        case .buildFrontend: return "Build the frontend"
        case .pullCheckout: return "Updating your checkout"
        case .checkNodePackages: return "Checking interface packages"
        case .rebuildFrontend: return "Rebuilding the interface"
        case .updatePythonPackages: return "Updating Python packages"
        case .startServer: return "Starting the server"
        case .checkPsyNeuLinkUpdate: return "Checking for a PsyNeuLink update"
        case .installPsyNeuLinkUpdate: return "Installing the PsyNeuLink update"
        case .loadPsyNeuLink: return "Loading PsyNeuLink"
        case .warmModelRunner: return "Warming up the model runner"
        }
    }

    /// How long a step usually takes, in seconds, before this Mac has any
    /// timings of its own. From measurements where there are some: the
    /// dependency install took 217 s cold with uv (#94), a cold start
    /// 38.67 s (#101), and the first import of PsyNeuLink 6–23 s depending
    /// on endpoint security (#215). Wide on purpose: a range that's honest
    /// beats a countdown that's wrong.
    var typical: ClosedRange<Double> {
        switch self {
        case .developerTools: return 2...300
        case .githubSignIn: return 10...120
        case .python: return 2...60
        case .node: return 5...180
        case .clonePsyNeuLink: return 15...120
        case .getPsyNeuView: return 3...30
        case .createEnvironment: return 3...20
        case .installPackages: return 120...480
        case .prepareFastStart: return 3...30
        case .installNodePackages: return 30...180
        case .buildFrontend: return 20...120
        case .pullCheckout: return 1...20
        case .checkNodePackages: return 5...120
        case .rebuildFrontend: return 8...90
        case .updatePythonPackages: return 2...300
        case .startServer: return 2...30
        case .checkPsyNeuLinkUpdate: return 1...10
        case .installPsyNeuLinkUpdate: return 60...400
        case .loadPsyNeuLink: return 2...40
        case .warmModelRunner: return 1...15
        }
    }

    /// The steps of a server start, in the order the backend reports them
    /// (#232). "Starting the server" alone covers everything until /health
    /// on a backend that doesn't report phases.
    static let serverStart: [ProgressStep] = [.startServer, .loadPsyNeuLink, .warmModelRunner]

    /// Every step of a server start, the optional one included, for telling
    /// "how long has the server been starting" (#228).
    static let allServerSteps: Set<ProgressStep> =
        [.startServer, .checkPsyNeuLinkUpdate, .installPsyNeuLinkUpdate, .loadPsyNeuLink, .warmModelRunner]

    /// Steps that write new Python packages — the ones after which the next
    /// server start is slow on a Mac whose security software inspects each
    /// freshly written native extension as it is first loaded (#228). A
    /// rebuilt interface or a pulled source file doesn't count: the server
    /// doesn't map those.
    static let writesNewFiles: Set<ProgressStep> = [
        .getPsyNeuView, .createEnvironment, .installPackages,
        .updatePythonPackages, .installPsyNeuLinkUpdate,
    ]

    /// The matching step of the installer's own list (`Installer.stepStatuses`).
    init(_ step: InstallStep) {
        switch step {
        case .xcodeTools: self = .developerTools
        case .githubAuth: self = .githubSignIn
        case .python: self = .python
        case .node: self = .node
        case .cloneRepo: self = .getPsyNeuView
        case .createVenv: self = .createEnvironment
        case .installPythonDeps: self = .installPackages
        case .prepareFastStart: self = .prepareFastStart
        case .installNodeDeps: self = .installNodePackages
        case .buildFrontend: self = .buildFrontend
        }
    }
}

/// Which steps each way of installing or starting goes through (#196).
///
/// Only the steps a path actually runs are listed: the wizard used to show
/// all nine installer steps whatever the path, so a bundled install showed
/// Node.js and a frontend build it never does.
enum ProgressPlan {
    enum Path: Equatable {
        /// The Setup Wizard, installing the PsyNeuView included with the app.
        case bundledSetup
        /// The Setup Wizard, cloning or adopting a PsyNeuView checkout.
        case checkoutSetup
        /// Moving to the included PsyNeuView: after an app update (#186), or
        /// switching to it in Settings (#195).
        case update
        /// Rebuilding a missing Python environment (#106).
        case repair
        /// An ordinary launch of the included PsyNeuView.
        case start
        /// A launch of a git checkout (#232): it may pull, and what the pull
        /// brought in decides whether the interface or the packages need
        /// refreshing before the server starts.
        case checkoutStart
    }

    static func steps(
        for path: Path, clonesPsyNeuLink: Bool = false, thenStart: Bool = false
    ) -> [ProgressStep] {
        var steps: [ProgressStep]
        switch path {
        // Every path that writes packages prepares the first start after
        // them (#223); a checkout start adds that step only when its
        // package step installed something, like the PsyNeuLink update.
        case .bundledSetup:
            steps = [.python, .getPsyNeuView, .createEnvironment, .installPackages, .prepareFastStart]
        case .checkoutSetup:
            steps = [.developerTools, .githubSignIn, .python, .node, .getPsyNeuView,
                     .createEnvironment, .installPackages, .prepareFastStart,
                     .installNodePackages, .buildFrontend]
        case .update:
            steps = [.getPsyNeuView, .python, .createEnvironment, .installPackages, .prepareFastStart]
                + ProgressStep.serverStart
        case .repair:
            steps = [.python, .createEnvironment, .installPackages, .prepareFastStart]
                + ProgressStep.serverStart
        case .start:
            steps = ProgressStep.serverStart
        case .checkoutStart:
            steps = [.pullCheckout, .checkNodePackages, .rebuildFrontend, .updatePythonPackages]
                + ProgressStep.serverStart
        }
        // The wizard clones PsyNeuLink first, before the installer runs (#190).
        if clonesPsyNeuLink { steps.insert(.clonePsyNeuLink, at: 0) }
        if thenStart && !steps.contains(.startServer) { steps += ProgressStep.serverStart }
        return steps
    }
}

/// What kind of start this is, so "usual" compares like with like (#117).
///
/// One median over every start mixed kinds that take very different times:
/// a start with no PsyNeuLink update to install takes under a second for
/// that step, one that installs it about 40 s, and the first PsyNeuLink
/// import after new packages about 30 s against 3 s for a warm one. Every
/// start of the slow kind then read "longer than usual" by construction.
/// Each kind now keeps its own history.
enum StartContext: String, CaseIterable, Codable, Sendable {
    /// Nothing new on disk since the last start.
    case plain
    /// After an app or PsyNeuView update, a repair, or a pull that brought
    /// new packages: a step in `ProgressStep.writesNewFiles` ran.
    case afterUpdate
    /// The backend installed a PsyNeuLink update during this start: not
    /// merely looked for one (#117). Every start looks; most find nothing.
    case pnlUpdate
    /// The first start after installing PsyNeuView.
    case firstStart

    var title: String {
        switch self {
        case .plain: return "Plain start"
        case .afterUpdate: return "After an update"
        case .pnlUpdate: return "Installing a PsyNeuLink update"
        case .firstStart: return "First start after install"
        }
    }

    /// For "usually about 30 s after an update": nothing for a plain start.
    var usualSuffix: String {
        switch self {
        case .plain: return ""
        case .afterUpdate: return " after an update"
        case .pnlUpdate: return " with a PsyNeuLink update"
        case .firstStart: return " on a first start"
        }
    }

    /// Steps that are slow by nature in this kind of start: installing
    /// packages, and the first PsyNeuLink import after new ones, while
    /// security software checks the new files (#228). These say what they are
    /// doing instead of "longer than usual", and their time doesn't count
    /// against the rest of the start.
    static func isKnownSlow(_ step: ProgressStep, in context: StartContext) -> Bool {
        if ProgressStep.writesNewFiles.contains(step) { return true }
        return step == .loadPsyNeuLink && context != .plain
    }
}

/// Whether the backend's start-time PsyNeuLink update step installed
/// anything (#117).
///
/// The backend begins this step on every start, and most of the time finds
/// nothing to install and ends it within a second or two. The app used to
/// treat every start that began it as an install, so "usual" for an install
/// mixed 1 s checks with 80 s installs and promised "about 1 s" during an
/// 80 s install. The step now starts out as a check, and becomes an install
/// once the backend says it is installing.
enum PsyNeuLinkUpdateOutcome {
    /// What the backend logs the moment it starts installing a ready update
    /// (PsyNeuView `pnl_updates.run_at_start`), before the long part.
    static let announcement = "pnl_updates: installing the ready update before starting"

    /// A check that has run this long without the announcement is taken
    /// for an install, in case the announcement never arrives: checks on
    /// this Mac took 0.7 to 2.8 s, installs 78 to 87 s. The same line sorts
    /// the times recorded before #117 was fixed.
    static let installedAtLeast: Double = 15

    static func announcesInstall(_ line: String) -> Bool {
        line.contains(announcement)
    }

    /// Whether a step that ended installed something. "failed…" never did,
    /// announced or not: an install that fails offline ends in a second or
    /// two, and counting it would bring "usually about 1 s" back. Otherwise
    /// the announcement settles it. Without it, "…; pulled 2 checkout(s)"
    /// means only checkouts were pulled. Any other `end` is an install, as
    /// it always was before.
    static func installed(endDetail detail: String?, announced: Bool) -> Bool {
        if failed(endDetail: detail) { return false }
        if announced { return true }
        guard let detail else { return true }
        if detail.range(of: #"; pulled \d+ checkout"#, options: .regularExpression) != nil { return false }
        return true
    }

    /// Whether the step ended in failure. Its time is no one's usual: not
    /// an install's, and not a check's either (it may have run until a
    /// network timeout).
    static func failed(endDetail detail: String?) -> Bool {
        detail?.hasPrefix("failed") ?? false
    }
}

/// How long is left, as a range, from typical times and this Mac's own (#196).
///
/// Pure: steps and their times in, a range out. The view and the tracker
/// supply the clock.
enum ProgressEstimate {

    /// A step and where it stands, at one moment.
    struct StepState: Equatable {
        enum Status: Equatable {
            case pending
            /// In progress for this many seconds.
            case running(elapsed: Double)
            /// Finished, after this long.
            case done(seconds: Double)
            /// Not needed on this path, with the reason when there is one
            /// ("already up to date"); shown, not hidden (#232).
            case skipped(reason: String?)
            case failed
        }
        var step: ProgressStep
        var status: Status
    }

    struct Estimate: Equatable {
        /// Seconds left, low to high.
        var remaining: ClosedRange<Double>
        /// The start as a whole has run well past its usual time (#117):
        /// worth saying "Taking longer than usual".
        var overrunning: Bool
        /// The step in progress has run past several times its usual time:
        /// worth saying what to do if it never finishes.
        var stalled: Bool
        /// How far the step in progress is through its usual time, for its
        /// bar; nil when nothing is running.
        var currentFraction: Double?
    }

    /// How many past runs of a step, per kind of start, to remember and use.
    static let historyLimit = 10
    /// A run more than this many times the median is an outlier: kept in
    /// the log, left out of "usual" (#117).
    static let outlierFactor = 5.0
    /// The top of a step's range is never closer than this to its median: a
    /// step that usually takes 3 s isn't late at 8 s (#117).
    static let minimumSpread = 10.0
    /// The whole start must be at least this many seconds past its expected
    /// top before it is "longer than usual" (#117).
    static let lateMargin = 15.0

    /// The runs "usual" is made of: the last `historyLimit`, junk removed,
    /// and outliers (over `outlierFactor` times the median) left out.
    static func usableRuns(_ history: [Double]) -> [Double] {
        let recent = history.suffix(historyLimit).filter { $0.isFinite && $0 >= 0 }
        guard let raw = median(recent.sorted()) else { return [] }
        return recent.filter { $0 <= raw * outlierFactor }
    }

    /// How long a step is expected to take: this Mac's recent times when
    /// there are some, the typical range otherwise.
    ///
    /// A Mac's own history is a much better guess than a typical figure — the
    /// same step can take 30 s on one machine and 5 min on another — but one
    /// run is not a promise, so the top of the range is forgiving (#117):
    /// the largest of the 80th percentile, twice the median, and the median
    /// plus `minimumSpread` seconds.
    static func expected(_ step: ProgressStep, history: [Double]) -> ClosedRange<Double> {
        let runs = usableRuns(history).sorted()
        guard let median = median(runs) else { return step.typical }
        let low = median * 0.75
        let high = max(percentile(runs, 0.8), median * 2, median + minimumSpread)
        return low...high
    }

    /// What a step usually takes on this Mac: the median of its recent runs,
    /// outliers left out, so one slow launch (a cold cache, a backup
    /// running) doesn't become the promise. Nil with no history: a typical
    /// figure from another machine is not "usually" on this one (#232).
    static func typicalSeconds(history: [Double]) -> Double? {
        median(usableRuns(history).sorted())
    }

    static func median(_ sorted: [Double]) -> Double? {
        guard !sorted.isEmpty else { return nil }
        return sorted.count % 2 == 1
            ? sorted[sorted.count / 2]
            : (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2
    }

    /// The `p`th percentile (0–1) of sorted values, interpolating between
    /// neighbours.
    static func percentile(_ sorted: [Double], _ p: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let rank = min(max(p, 0), 1) * Double(sorted.count - 1)
        let lower = Int(rank.rounded(.down)), upper = Int(rank.rounded(.up))
        return sorted[lower] + (sorted[upper] - sorted[lower]) * (rank - Double(lower))
    }

    /// "usually about 25 s", "usually about 2 min", "usually under a second".
    static func usualPhrase(seconds: Double) -> String {
        if seconds < 1 { return "usually under a second" }
        if seconds < 90 { return "usually about \(Int(seconds.rounded())) s" }
        let minutes = Int((seconds / 60).rounded())
        return minutes == 1 ? "usually about 1 min" : "usually about \(minutes) min"
    }

    /// Time left, and whether the start is late.
    ///
    /// The whole start is judged, not one step (#117): it is "longer than
    /// usual" only when the time its steps have taken so far passes the sum
    /// of their expected tops by `lateMargin` seconds or more. A step that
    /// ran over on an otherwise on-time start changes only its own row. A
    /// step in `knownSlow` (an install, the first import after one) is
    /// never late: its extra time is explained instead, and doesn't count
    /// against the steps after it. A step far over its own range is
    /// `stalled`, for the advice on what to do if it never finishes.
    static func estimate(
        _ steps: [StepState], history: [ProgressStep: [Double]] = [:],
        knownSlow: Set<ProgressStep> = []
    ) -> Estimate {
        var low = 0.0, high = 0.0
        var spent = 0.0, allowed = 0.0
        var running = false, runningIsKnownSlow = false, stalled = false
        var fraction: Double?
        for state in steps {
            let range = expected(state.step, history: history[state.step] ?? [])
            let slow = knownSlow.contains(state.step)
            switch state.status {
            case .pending:
                low += range.lowerBound
                high += range.upperBound
            case .running(let elapsed):
                low += max(0, range.lowerBound - elapsed)
                high += max(0, range.upperBound - elapsed)
                spent += elapsed
                allowed += slow ? max(range.upperBound, elapsed) : range.upperBound
                running = true
                runningIsKnownSlow = slow
                // An install's own history can be short and fast (a small
                // update); its stall line is never below the typical top.
                let stallTop = slow ? max(range.upperBound, state.step.typical.upperBound) : range.upperBound
                if elapsed > stallTop * 3 { stalled = true }
                let middle = (range.lowerBound + range.upperBound) / 2
                fraction = middle > 0 ? min(elapsed / middle, 0.95) : 0.95
            case .done(let seconds):
                spent += seconds
                allowed += slow ? max(range.upperBound, seconds) : range.upperBound
            case .skipped, .failed:
                break
            }
        }
        let overrunning = running && !runningIsKnownSlow && spent - allowed >= lateMargin
        return Estimate(
            remaining: low...high, overrunning: overrunning,
            stalled: stalled && (overrunning || runningIsKnownSlow),
            currentFraction: fraction)
    }

    // MARK: The slow first start (#228)

    /// After this many seconds of server start, following an install that
    /// wrote new packages, say why it is slow.
    static let slowStartAfter: Double = 15

    static let slowStartExplanation =
        "The first start after an update is slower on Macs with security software, "
        + "which checks the newly installed files. Later starts take a few seconds."

    /// The plain line to show while a server start runs long, or nil.
    ///
    /// Shown only when both hold: this launch wrote new Python packages (a
    /// step in `ProgressStep.writesNewFiles` ran, not skipped, or
    /// `wroteNewFiles` says an earlier launch did), and the server steps
    /// have been going for `slowStartAfter` seconds or more with one still
    /// in progress. A long start with no new files isn't explained by
    /// security software, and saying so would mislead; a finished start
    /// needs no explaining.
    static func slowStartNotice(
        _ steps: [StepState], after threshold: Double = slowStartAfter, wroteNewFiles earlier: Bool = false
    ) -> String? {
        var wroteNewFiles = earlier
        var serverSeconds = 0.0
        var serverRunning = false
        for state in steps {
            switch state.status {
            case .done(let seconds):
                if ProgressStep.writesNewFiles.contains(state.step) { wroteNewFiles = true }
                if ProgressStep.allServerSteps.contains(state.step) { serverSeconds += seconds }
            case .running(let elapsed):
                if ProgressStep.allServerSteps.contains(state.step) {
                    serverSeconds += elapsed
                    serverRunning = true
                }
            case .pending, .skipped, .failed:
                break
            }
        }
        guard wroteNewFiles, serverRunning, serverSeconds >= threshold else { return nil }
        return slowStartExplanation
    }

    /// What a known-slow step is doing, said while it runs, in place of an
    /// apology (#117): installing a PsyNeuLink update, or the first import
    /// of PsyNeuLink after new packages. With this Mac's usual time for it
    /// in this kind of start, when there is one.
    static func knownSlowNotice(
        _ steps: [StepState], context: StartContext, usual: (ProgressStep) -> Double?
    ) -> String? {
        guard let state = steps.first(where: {
            if case .running = $0.status { return true } else { return false }
        }) else { return nil }
        switch state.step {
        case .installPsyNeuLinkUpdate:
            var text = "Installing the PsyNeuLink update that was found last time. "
                + "This happens only when an update is ready"
            if let seconds = usual(.installPsyNeuLinkUpdate) {
                text += ", and on this Mac it is \(usualPhrase(seconds: seconds))"
            }
            return text + "."
        case .loadPsyNeuLink where context != .plain:
            var text = slowStartExplanation
            if let seconds = usual(.loadPsyNeuLink) {
                text += " On this Mac this first load is \(usualPhrase(seconds: seconds))."
            }
            return text
        default:
            return nil
        }
    }

    /// "About 3–8 minutes left", never a countdown to the second.
    static func phrase(_ estimate: Estimate) -> String {
        let low = estimate.remaining.lowerBound
        let high = estimate.remaining.upperBound
        if estimate.overrunning && high < 30 {
            return "Taking longer than usual"
        }
        if high < 60 { return "Less than a minute left" }
        let lowMinutes = max(1, Int((low / 60).rounded()))
        let highMinutes = max(lowMinutes, Int((high / 60).rounded(.up)))
        if lowMinutes == highMinutes {
            return lowMinutes == 1 ? "About a minute left" : "About \(lowMinutes) minutes left"
        }
        return "About \(lowMinutes)–\(highMinutes) minutes left"
    }

    /// `0:42`, `12:03`, `1:02:03`.
    static func clock(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0
            ? String(format: "%d:%02d:%02d", h, m, s)
            : String(format: "%d:%02d", m, s)
    }
}

/// This Mac's recorded step times, per kind of start (#117).
///
/// `byContext` is what is recorded now. `legacy` is what the app kept before
/// (#196): one list per step with no kind of start, read but never written
/// again. A step's old runs fill in until it has `legacyUntil` runs of its
/// own in a kind — except where the old list mixed kinds that take very
/// different times (the PsyNeuLink update step, and the import after new
/// packages), where its median would promise the fast kind's time.
struct StepHistory: Equatable, ExpressibleByDictionaryLiteral {
    var byContext: [StartContext: [ProgressStep: [Double]]] = [:]
    var legacy: [ProgressStep: [Double]] = [:]

    static let legacyUntil = 3

    init(byContext: [StartContext: [ProgressStep: [Double]]] = [:], legacy: [ProgressStep: [Double]] = [:]) {
        self.byContext = byContext
        self.legacy = legacy
    }

    /// A plain start's history, for tests and previews.
    init(dictionaryLiteral elements: (ProgressStep, [Double])...) {
        self.init(byContext: [.plain: Dictionary(elements, uniquingKeysWith: { $1 })])
    }

    /// The runs that make "usual" for a step in a kind of start.
    func runs(_ step: ProgressStep, in context: StartContext) -> [Double] {
        let own = byContext[context]?[step] ?? []
        if own.count >= Self.legacyUntil || Self.legacyMixesKinds(step, in: context) { return own }
        return Array(((legacy[step] ?? []) + own).suffix(ProgressEstimate.historyLimit))
    }

    static func legacyMixesKinds(_ step: ProgressStep, in context: StartContext) -> Bool {
        step == .installPsyNeuLinkUpdate || (step == .loadPsyNeuLink && context != .plain)
    }
}

/// This Mac's recorded step times, kept between runs (#196, #117).
///
/// Under its own key, `progressStepTimingsByContext`: kind of start -> step
/// name -> the last few durations in seconds. The older key,
/// `progressStepTimings`, is read for migration and left as it was.
/// Nothing else in the app's settings is touched.
struct StepTimings {
    /// Written from the fix for #117 on: the same shape as `byContextKey`.
    static let key = "progressStepTimingsByStartKind"
    /// Before that fix: every start that looked for a PsyNeuLink update
    /// was filed as installing one. Read, filtered (`beforeTheFix`), never
    /// written again.
    static let byContextKey = "progressStepTimingsByContext"
    /// Before #117: step name -> durations, with no kind of start.
    static let legacyKey = "progressStepTimings"
    /// Set when packages were written and no start has finished since, so
    /// the next start knows it is the slow kind even after a relaunch.
    static let newFilesKey = "startupNewFilesPending"

    let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func history() -> StepHistory {
        var result = StepHistory(byContext: [:])
        if let stored = defaults.dictionary(forKey: Self.legacyKey) as? [String: [Double]] {
            for (name, times) in stored {
                if let step = ProgressStep(rawValue: name) { result.legacy[step] = times }
            }
        }
        // The times from before the fix first, then the ones since: the
        // most recent `historyLimit` of the two make "usual".
        let before = Self.beforeTheFix(Self.parse(defaults.dictionary(forKey: Self.byContextKey)))
        let since = Self.parse(defaults.dictionary(forKey: Self.key))
        for context in StartContext.allCases {
            for step in ProgressStep.allCases {
                let runs = (before[context]?[step] ?? []) + (since[context]?[step] ?? [])
                if !runs.isEmpty {
                    result.byContext[context, default: [:]][step] = Array(runs.suffix(ProgressEstimate.historyLimit))
                }
            }
        }
        return result
    }

    /// Stored times by kind of start and step name, as typed values; names
    /// this app doesn't know are passed over.
    static func parse(_ stored: [String: Any]?) -> [StartContext: [ProgressStep: [Double]]] {
        guard let stored = stored as? [String: [String: [Double]]] else { return [:] }
        var result: [StartContext: [ProgressStep: [Double]]] = [:]
        for (contextName, steps) in stored {
            guard let context = StartContext(rawValue: contextName) else { continue }
            for (name, times) in steps {
                if let step = ProgressStep(rawValue: name) { result[context, default: [:]][step] = times }
            }
        }
        return result
    }

    /// The times recorded before #117 was fixed, with what they got wrong
    /// left out. Every start went into the PsyNeuLink-update kind, so that
    /// kind's lists mixed starts that installed nothing with ones that
    /// installed an update. Kept from it: only the update step's runs of
    /// `PsyNeuLinkUpdateOutcome.installedAtLeast` or more, which were real
    /// installs. Its short runs and its PsyNeuLink loads can't be told
    /// apart by kind, and are dropped: a few starts relearn them.
    ///
    /// A first start stayed a first start, but its update step was filed
    /// as an install whether it installed or only checked, so its short
    /// runs of that step are dropped the same way; its other steps are
    /// kept. The other kinds were filed correctly and are kept as they are.
    static func beforeTheFix(
        _ old: [StartContext: [ProgressStep: [Double]]]
    ) -> [StartContext: [ProgressStep: [Double]]] {
        var kept = old
        kept[.pnlUpdate] = nil
        let installs = realInstalls(old[.pnlUpdate]?[.installPsyNeuLinkUpdate])
        if !installs.isEmpty { kept[.pnlUpdate] = [.installPsyNeuLinkUpdate: installs] }
        if var first = kept[.firstStart] {
            let firstInstalls = realInstalls(first[.installPsyNeuLinkUpdate])
            first[.installPsyNeuLinkUpdate] = firstInstalls.isEmpty ? nil : firstInstalls
            kept[.firstStart] = first.isEmpty ? nil : first
        }
        return kept
    }

    /// The runs long enough to have installed something.
    private static func realInstalls(_ runs: [Double]?) -> [Double] {
        (runs ?? []).filter { $0 >= PsyNeuLinkUpdateOutcome.installedAtLeast }
    }

    func record(_ step: ProgressStep, seconds: Double, context: StartContext = .plain) {
        var stored = defaults.dictionary(forKey: Self.key) as? [String: [String: [Double]]] ?? [:]
        var steps = stored[context.rawValue] ?? [:]
        steps[step.rawValue] = Self.appending(seconds, to: steps[step.rawValue] ?? [])
        stored[context.rawValue] = steps
        defaults.set(stored, forKey: Self.key)
    }

    /// The kind of start the next one is, when an install wrote packages
    /// and no start has finished since; nil otherwise.
    var pendingNewFiles: StartContext? {
        get { defaults.string(forKey: Self.newFilesKey).flatMap(StartContext.init(rawValue:)) }
        nonmutating set {
            if let newValue { defaults.set(newValue.rawValue, forKey: Self.newFilesKey) }
            else { defaults.removeObject(forKey: Self.newFilesKey) }
        }
    }

    /// Keep the most recent few, oldest first. Outliers are kept here: they
    /// are left out only when "usual" is worked out.
    static func appending(_ seconds: Double, to list: [Double]) -> [Double] {
        guard seconds.isFinite, seconds >= 0 else { return list }
        return Array((list + [seconds]).suffix(ProgressEstimate.historyLimit))
    }
}
