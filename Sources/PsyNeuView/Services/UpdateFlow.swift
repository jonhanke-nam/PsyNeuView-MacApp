import Foundation

/// Where an app update's download is, what the person asked for, and what to
/// say about it (#130).
///
/// The problem: with automatic install on, Sparkle downloaded updates in the
/// background without a word, and Install and restart did nothing while it
/// did: the app wrote a line to its log and dropped the click.
///
/// What Sparkle 2.9.1 offers (read from its source at the 2.9.1 tag):
///
/// - Its automatic downloads (`SPUAutomaticUpdateDriver`) report no progress
///   and can't be cancelled: the driver ignores the download's byte counts,
///   and `SPUUpdater` has no public way to stop it.
/// - A download shown to a user driver (`SPUUIBasedUpdateDriver`) reports the
///   expected size and every block of bytes, and hands over a block that
///   cancels it and ends the session cleanly, until unpacking starts.
/// - A partial download is a plain `NSURLSession` temporary file. It is lost
///   when the app quits; Sparkle has no way to resume it. The request gives
///   up after 60 s with no data.
///
/// So the app runs its own downloads through `UpdateUserDriver`, which feeds
/// this class, and opens no Sparkle window. This class answers Sparkle:
/// download or not, install or wait. It never restarts by itself: the only
/// thing that asks for a restart is a click (`requestInstall`), it can be
/// taken back (`cancelRestart`), and the app still asks about unsaved work.
///
/// Everything here is pure or takes its effects as closures, so the tests
/// never touch Sparkle or the network.
@MainActor
final class UpdateFlow {

    // MARK: What the page and the menus show

    /// The bridge's `updateProgress` and the `pnv:app-update-progress` event.
    struct Progress: Equatable {
        enum State: String { case idle, checking, downloading, preparing, failed }
        var state: State = .idle
        var version: String?
        /// Nil when the size isn't known: the page then says "Downloading…"
        /// without a number.
        var percent: Int?
        /// Slow enough to mention; `minutesLeft` estimates the rest.
        var slow = false
        var minutesLeft: Int?
        /// Nothing has arrived for `stalledAfter` seconds.
        var stalled = false
        /// Install and restart was chosen: PsyNeuView restarts, after asking
        /// about unsaved work, once the download is done.
        var restartWhenReady = false
        /// What went wrong, in plain words (failed).
        var message: String?
        /// This version's download was cut off when PsyNeuView last quit, so
        /// it starts from the beginning.
        var startedOver = false

        var bridgeValue: [String: Any] {
            [
                "state": state.rawValue,
                "version": version ?? NSNull(),
                "percent": percent ?? NSNull(),
                "slow": slow,
                "minutesLeft": minutesLeft ?? NSNull(),
                "stalled": stalled,
                "restartWhenReady": restartWhenReady,
                "message": message ?? NSNull(),
                "startedOver": startedOver,
            ]
        }
    }

    // MARK: What Sparkle says

    /// The answers Sparkle takes (`SPUUserUpdateChoice`).
    enum Choice { case install, dismiss, skip }

    /// What was found, and how far along it already is.
    enum FoundStage {
        case notDownloaded
        /// Downloaded earlier; not unpacked.
        case downloaded
        /// Sparkle's installer already has it (PsyNeuView was reopened while
        /// it waited): `install` would quit the app at once.
        case installing
    }

    struct Effects {
        /// Start a session through the quiet user driver.
        var startCheck: () -> Void
        /// Why no update can be downloaded now (GitHub is off), or nil.
        var refusal: () -> String? = { nil }
        /// Sparkle's `sessionInProgress`.
        var sessionInProgress: () -> Bool
        /// Whether what a check finds downloads without a click: automatic
        /// install is on, and replacing the app needs no password.
        var downloadsWithoutAsking: () -> Bool
        /// End a session stuck unpacking, by removing Sparkle's installer
        /// job. The app itself isn't touched until it quits.
        var stopUnpacking: () -> Void
        /// The update that was waiting to install can't be any more: its
        /// installer is gone. True if there was one, and it isn't offered now.
        var lostWaitingUpdate: () -> Bool = { false }
        /// Remember (or forget, nil) the version being downloaded, so the
        /// next launch can say that it starts over.
        var rememberDownload: (String?) -> Void
        /// Call `tick()` once a second while true.
        var setTicking: (Bool) -> Void
        var log: (String) -> Void
    }

    // MARK: Limits, in seconds

    /// Say that nothing is arriving.
    static let stalledAfter = 10
    /// Give up on a download that receives nothing. Sparkle's own request
    /// gives up after 60 s; this is the backstop, so a stuck session can't
    /// block updates until the next launch.
    static let stuckDownload = 90
    /// Give up on the update list (its request gives up after 60 s too).
    static let stuckCheck = 75
    /// Give up on unpacking, which takes seconds.
    static let stuckUnpacking = 300
    /// Slow: this long in, with this many minutes still to go.
    static let slowAfter = 20
    static let slowMinutesLeft = 3

    // MARK: State

    private enum Phase: Equatable { case idle, checking, downloading, preparing, failed(String) }

    private let effects: Effects
    private var phase: Phase = .idle
    private var version: String?
    private(set) var restartWhenReady = false
    /// The failed attempt was going to restart, so Try again does too. Kept
    /// apart, so the app's next hourly check can't act on an old click.
    private var retryRestarts = false
    /// A click that came while an earlier session was still ending.
    private var startPending = false
    private var received: UInt64 = 0
    private var expected: UInt64 = 0
    private var cancelSession: (() -> Void)?
    /// Seconds in this phase, and since the last byte. Counted in ticks, not
    /// from the clock, so a Mac that slept isn't taken for a stuck download.
    private var seconds = 0
    private var secondsWithoutData = 0
    /// The version whose download the last quit cut off.
    private var interrupted: String?

    /// Called when `progress` changes.
    var onChange: ((Progress) -> Void)?
    /// The update is unpacked and installs when the app quits; `install`
    /// quits, installs and reopens now. `release`, when there is one, ends a
    /// session that only found the update already waiting; removing that
    /// update's installer doesn't end it by itself.
    var onReady: ((_ version: String, _ install: @escaping () -> Void, _ release: (() -> Void)?) -> Void)?

    private(set) var progress = Progress()

    init(interrupted: String? = nil, effects: Effects) {
        self.effects = effects
        self.interrupted = interrupted.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// A download the person would lose by quitting now.
    var downloadUnderWay: Bool {
        switch phase {
        case .downloading: return true
        case .preparing: return wanted
        default: return false
        }
    }

    /// Whether this update is still wanted: by a click, or by automatic install.
    private var wanted: Bool { restartWhenReady || effects.downloadsWithoutAsking() }
    var downloadsWhatItFinds: Bool { wanted }

    // MARK: What the person asks for

    /// Install and restart, from the notice, Settings or a menu. Always does
    /// something visible: joins the download under way, or starts one.
    func requestInstall() {
        effects.log("Install and restart: \(phase == .downloading || phase == .preparing ? "restarting when \(version ?? "the update") has downloaded" : "getting the update") (you asked).")
        restartWhenReady = true
        switch phase {
        case .checking, .downloading, .preparing: emit()
        case .idle, .failed: begin()
        }
    }

    /// Try again, after a failure. Restarts afterwards only if that was asked.
    func retry() {
        guard case .failed = phase else { return }
        effects.log("Trying the app update again (you asked).")
        // Whoever presses Try again wants it downloaded; without automatic
        // install the only way there was Install and restart.
        restartWhenReady = retryRestarts || !effects.downloadsWithoutAsking()
        begin()
    }

    /// Cancel the restart. With automatic install on, the download goes on
    /// and installs on quit; otherwise only the click wanted it, so it stops.
    func cancelRestart() {
        guard restartWhenReady else { return }
        restartWhenReady = false
        if effects.downloadsWithoutAsking() {
            // A start still waiting for an earlier session stays: without it
            // the download would wait for the next hourly check (PsyNeuView#767).
            effects.log("Restart cancelled (you asked). The update still installs when you quit.")
            emit()
            return
        }
        effects.log("Install and restart cancelled (you asked).")
        switch phase {
        case .checking, .downloading:
            end(.idle, cancelling: true)
        case .idle, .failed, .preparing:
            // Unpacking can't be cancelled; `ready` turns it down.
            emit()
        }
    }

    /// The failure was read (OK).
    func dismissFailure() {
        guard case .failed = phase else { return }
        end(.idle)
    }

    /// The restart was handed over to be confirmed, or the update installs:
    /// the click has been used.
    func restartHandled() {
        restartWhenReady = false
        // The older update stayed after all (#120): no new session is coming.
        if startPending { return end(.idle) }
        emit()
    }

    private func begin() {
        if let why = effects.refusal() { return fail(why) }
        enter(.checking)
        startOrWait()
    }

    private func startOrWait() {
        if effects.sessionInProgress() {
            startPending = true  // `sessionEnded` or `tick` starts it
        } else {
            startPending = false
            effects.startCheck()
        }
    }

    // MARK: What Sparkle reports

    /// The update list is being read. `cancel` stops that.
    func checkStarted(cancel: @escaping () -> Void) {
        enter(.checking)
        cancelSession = cancel
    }

    /// Found an update: download it, or leave it for the notice to offer.
    /// `manual`: one Sparkle can't install by itself.
    func found(_ version: String, stage: FoundStage, manual: Bool, reply: @escaping (Choice) -> Void) {
        self.version = version
        cancelSession = nil
        if stage == .installing {
            // Already waiting to install on quit. Answering now would quit.
            return ready(resumed: true, reply: reply)
        }
        guard wanted else {
            reply(.dismiss)
            return end(.idle)
        }
        guard !manual else {
            reply(.dismiss)
            return fail("PsyNeuView \(version) can't be installed from here. Download it from the PsyNeuView releases page.")
        }
        reply(.install)
        if stage == .downloaded { enter(.preparing) }
    }

    func nothingFound() {
        guard restartWhenReady else { return end(.idle) }
        fail("That update is no longer offered. You have the newest version.")
    }

    func downloadStarted(cancel: @escaping () -> Void) {
        // Cancelled between Sparkle's question and its download.
        guard wanted else { return cancel() }
        received = 0
        expected = 0
        enter(.downloading)
        cancelSession = cancel
        effects.rememberDownload(version)
        effects.log("Downloading app update \(version ?? "").")
    }

    func expects(_ bytes: UInt64) {
        expected = bytes
        emit()
    }

    func received(_ bytes: UInt64) {
        guard phase == .downloading else { return }
        received += bytes
        if bytes > 0 { secondsWithoutData = 0 }
        emit()
    }

    func unpacking() {
        guard phase == .downloading || phase == .checking else { return }
        // From here Sparkle can't cancel; only its installer can be stopped.
        cancelSession = nil
        enter(.preparing)
    }

    func ready(resumed: Bool = false, reply: @escaping (Choice) -> Void) {
        guard wanted || resumed else {
            // Cancelled, or automatic install was turned off, while it was
            // unpacking: nobody wants it installed on quit.
            effects.log("App update \(version ?? "") isn't wanted any more; not installing it.")
            reply(.skip)
            return end(.idle)
        }
        end(.idle)
        onReady?(version ?? "", { reply(.install) }, resumed ? { reply(.dismiss) } : nil)
    }

    /// The session stopped with an error. `offline`/wording is the caller's.
    func failed(_ error: NSError) {
        switch phase {
        case .downloading, .preparing:
            fail(UpdateCheckReport.downloadMessage(error, version: version))
        case .checking:
            if restartWhenReady { fail(UpdateCheckReport.plainMessage(error)) } else { end(.idle) }
        case .idle:
            // Installing failed after the update was ready: its Restart
            // button would do nothing. A replaced update's session also ends
            // with an error (#120); that one wasn't lost.
            if effects.lostWaitingUpdate() {
                fail("PsyNeuView \(version ?? "") had downloaded, but it can't be installed now. Try again to download it.")
            }
        case .failed:
            break  // already said
        }
    }

    /// Sparkle is free again.
    func sessionEnded() {
        cancelSession = nil
        if startPending { return startOrWait() }
        // A session that ended without an answer must not leave "Downloading…".
        switch phase {
        case .idle, .failed: break
        case .checking, .downloading, .preparing:
            if restartWhenReady || (wanted && phase != .checking) {
                fail("The update stopped before it finished. Try again.")
            } else {
                end(.idle)
            }
        }
    }

    // MARK: The clock

    /// Once a second, while something is under way.
    func tick() {
        seconds += 1
        secondsWithoutData += 1
        if startPending, !effects.sessionInProgress() { startOrWait() }
        switch phase {
        case .checking where seconds >= Self.stuckCheck:
            if restartWhenReady {
                fail("PsyNeuView couldn't reach the update list. Check your internet connection, then try again.", cancelling: true)
            } else {
                end(.idle, cancelling: true)
            }
        case .downloading where secondsWithoutData >= Self.stuckDownload:
            fail("The download of PsyNeuView \(version ?? "") stopped: nothing arrived for \(Self.stuckDownload) seconds. "
                 + "Check your internet connection, then try again.", cancelling: true)
        case .preparing where seconds >= Self.stuckUnpacking:
            effects.stopUnpacking()
            fail("PsyNeuView \(version ?? "") downloaded, but unpacking it didn't finish. Try again.")
        default:
            emit()
        }
    }

    // MARK: Moving between phases

    private func enter(_ next: Phase) {
        if next != phase { seconds = 0; secondsWithoutData = 0 }
        phase = next
        emit()
    }

    private func fail(_ message: String, cancelling: Bool = false) {
        effects.log("App update \(version ?? ""): \(message)")
        retryRestarts = restartWhenReady
        restartWhenReady = false
        end(.failed(message), cancelling: cancelling)
    }

    private func end(_ next: Phase, cancelling: Bool = false) {
        let cancel = cancelSession
        cancelSession = nil
        startPending = false
        if phase == .downloading || phase == .preparing {
            effects.rememberDownload(nil)
            interrupted = nil
        }
        enter(next)
        // Last: Sparkle's reports that follow must find the phase settled.
        if cancelling { cancel?() }
    }

    private func emit() {
        let next = describe()
        switch phase {
        case .checking, .downloading, .preparing: effects.setTicking(true)
        case .idle, .failed: effects.setTicking(false)
        }
        guard next != progress else { return }
        progress = next
        onChange?(next)
    }

    private func describe() -> Progress {
        var p = Progress()
        p.restartWhenReady = restartWhenReady
        p.version = version
        p.startedOver = interrupted != nil && interrupted == version
        switch phase {
        case .idle:
            p.state = .idle
        case .checking:
            // The app's own checks are silent; a click's isn't.
            p.state = restartWhenReady ? .checking : .idle
        case .downloading:
            p.state = .downloading
            if expected > 0 {
                // 100 is for a finished download.
                p.percent = min(99, Int(Double(received) / Double(expected) * 100))
            }
            p.stalled = secondsWithoutData >= Self.stalledAfter
            if !p.stalled, seconds >= Self.slowAfter, received > 0, expected > received {
                let left = Double(expected - received) / (Double(received) / Double(seconds)) / 60
                if left >= Double(Self.slowMinutesLeft) {
                    p.slow = true
                    p.minutesLeft = Int(left.rounded())
                }
            }
        case .preparing:
            p.state = wanted ? .preparing : .idle
        case .failed(let message):
            p.state = .failed
            p.message = message
        }
        return p
    }
}

/// Whether macOS would ask for an administrator's password to replace the app
/// (#130). Sparkle asks for it as soon as unpacking starts, so a download
/// nobody clicked for must not begin: the notice offers it instead.
/// The same test Sparkle makes (`SPUSystemNeedsAuthorizationAccessForBundlePath`):
/// the app and its folder are writable, and the new copy could be given the
/// same owner and group.
enum AppReplacement {
    static func needsPassword(
        bundlePath: String = Bundle.main.bundlePath, files: FileManager = .default,
        user: uid_t = geteuid(), groups: Set<gid_t> = currentGroups()
    ) -> Bool {
        let folder = (bundlePath as NSString).deletingLastPathComponent
        guard files.isWritableFile(atPath: bundlePath), files.isWritableFile(atPath: folder),
              let attributes = try? files.attributesOfItem(atPath: bundlePath),
              let owner = attributes[.ownerAccountID] as? NSNumber,
              let group = attributes[.groupOwnerAccountID] as? NSNumber
        else { return true }
        return owner.uint32Value != user || !groups.contains(group.uint32Value)
    }

    static func currentGroups() -> Set<gid_t> {
        let count = getgroups(0, nil)
        guard count > 0 else { return [getegid()] }
        var ids = [gid_t](repeating: 0, count: Int(count))
        let n = getgroups(count, &ids)
        return Set(ids.prefix(Int(max(0, n)))).union([getegid()])
    }
}
