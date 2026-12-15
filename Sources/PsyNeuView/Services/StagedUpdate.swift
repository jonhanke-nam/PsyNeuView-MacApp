import Foundation

/// A downloaded update waiting to install when the app quits, and how a newer
/// release replaces it (#120).
///
/// The problem: rc2 downloads and waits for the app to quit; rc3 comes out;
/// on quit rc2 installs, and only after relaunching does the app find rc3 and
/// download it, again to install on quit. Two restarts to reach the newest.
///
/// What Sparkle 2.9.1 does with a downloaded update (read from its source at
/// the 2.9.1 tag, `SPUUpdater.m`, `SPUAutomaticUpdateDriver.m`,
/// `SPUInstallerDriver.m`, `Autoupdate/AppInstaller.m`):
///
/// - Once the download is prepared, Sparkle's installer (the `Autoupdate`
///   helper, a launchd job named `<bundle id>-sparkle-updater`) waits for the
///   app to quit and then installs.
/// - The app takes the "install on quit" over (so the page, not Sparkle's
///   window, says so, #79). Sparkle's documentation for that: it "stalls the
///   current update cycle and prevents future update cycles from running".
///   `sessionInProgress` stays true, and every check (`checkForUpdates`,
///   `checkForUpdatesInBackground`, `checkForUpdateInformation`) refuses to
///   run. `resetUpdateCycle` only resets Sparkle's own timer and does
///   nothing while a session is in progress.
/// - Even with the session ended, a check made while the installer is
///   waiting does not read the feed: it resumes the waiting installer and
///   reports the update already downloaded.
/// - So Sparkle never replaces a downloaded update with a newer one. The only
///   way it cancels one is Skip in its own update window.
///
/// So the app reads the feed itself while an update waits, and when a newer
/// version is out it withdraws the waiting one the way Sparkle's own launcher
/// does before starting a new installer: it removes the installer's launchd
/// job. Sparkle then sees its installer go away, ends the stalled session, and
/// the app runs a normal check, which downloads the newest version and waits
/// to install that one instead.
///
/// Everything here is pure or takes its effects as closures, so the tests
/// never touch the real Sparkle, its installer, launchd or the network.
enum StagedUpdate {

    // MARK: The feed

    /// One `<item>` of the appcast, as much as choosing the newest needs.
    struct FeedItem: Equatable {
        /// `<sparkle:shortVersionString>`, the version as people read it
        /// ("0.6.21-rc3"); falls back to `<sparkle:version>`.
        var version: String
        /// `<sparkle:channel>`, or nil for the default channel.
        var channel: String?
        /// `<sparkle:minimumSystemVersion>`, if the item has one.
        var minimumSystemVersion: String?
        var releaseNotesURL: String?
    }

    /// The items of an appcast. Unreadable data gives none.
    static func parseFeed(_ data: Data) -> [FeedItem] {
        let reader = FeedReader()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = false
        parser.delegate = reader
        guard parser.parse() else { return [] }
        return reader.items
    }

    /// The newest item this app may install: on the default channel or one it
    /// allows (release candidates only for people who asked), and for this
    /// version of macOS. The same filters Sparkle applies.
    static func newest(
        in items: [FeedItem], allowedChannels: Set<String>,
        systemVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) -> FeedItem? {
        items
            .filter { item in item.channel.map(allowedChannels.contains) ?? true }
            .filter { item in
                guard let min = item.minimumSystemVersion else { return true }
                return AppUpdateWatch.compare(osString(systemVersion), min) != .orderedAscending
            }
            .max { AppUpdateWatch.compare($0.version, $1.version) == .orderedAscending }
    }

    static func osString(_ v: OperatingSystemVersion) -> String {
        "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }

    // MARK: Deciding (A, B)

    /// What to do with a waiting update, once the feed has been read.
    enum Decision: Equatable {
        /// The feed could not be read: keep the waiting update.
        case unreadable
        /// The waiting update is the newest: keep it.
        case keep
        /// A newer version is out: withdraw the waiting one and get this.
        case replace(newer: String)
        /// A newer version is out, but it was already tried once and Sparkle
        /// came back with the same waiting update. Kept, so the two never
        /// take turns forever.
        case alreadyTried(newer: String)
    }

    /// `readable`: the feed was read and had items. `newest`: the newest of
    /// them this app may install, nil when none is (a candidate waiting
    /// after candidates were turned off), which keeps the waiting update.
    static func decide(staged: String, readable: Bool, newest: String?, alreadyTried: Set<String>) -> Decision {
        guard readable else { return .unreadable }
        guard let newest, AppUpdateWatch.compare(newest, staged) == .orderedDescending else { return .keep }
        return alreadyTried.contains(newest) ? .alreadyTried(newer: newest) : .replace(newer: newest)
    }

    /// How long the check before quitting may hold the quit up (B), in all:
    /// reading the feed and, if something newer is out, withdrawing the
    /// waiting update. Quitting is never held up longer.
    static let preQuitBudget: TimeInterval = 3
    /// The part of `preQuitBudget` for reading the feed; the rest is for
    /// withdrawing the waiting update.
    static let preQuitFeedTimeout: TimeInterval = 2
    /// Reading the feed during a normal check while an update waits.
    static let feedTimeout: TimeInterval = 30

    /// After withdrawing, how long to wait for Sparkle to end the stalled
    /// session before checking: polled every `sessionPollInterval`.
    static let sessionPollInterval: TimeInterval = 0.5
    static let sessionWaitLimit: TimeInterval = 20
    /// How long withdrawing may take during a normal check. Short, since a
    /// quit that comes meanwhile waits for it to finish.
    static let withdrawTimeout: TimeInterval = 3

    // MARK: The feed address (C)

    /// The feed's address with `?t=<seconds since 1970>` added, so GitHub
    /// Pages' cache (up to 10 minutes) never hands a fresh launch the feed
    /// from before a release. The release script reads the feed the same way.
    static func cacheBustedFeedURL(_ base: String, now: Date) -> String {
        let separator = base.contains("?") ? "&" : "?"
        return "\(base)\(separator)t=\(Int(now.timeIntervalSince1970))"
    }

    // MARK: Sparkle's installer

    /// The launchd job Sparkle's installer runs as (`SUInstallerLauncher.m`):
    /// the job Sparkle itself removes before it starts a new installer.
    static func installerJobLabel(bundleIdentifier: String) -> String {
        "\(bundleIdentifier)-sparkle-updater"
    }

    // MARK: Logging (E)

    /// What a check did.
    enum Action: Equatable {
        /// Started asking Sparkle.
        case checking
        /// Not checked, and why.
        case skipped(String)
        /// Nothing newer than the running version.
        case none
        /// A newer version is there (not downloaded: automatic install is off).
        case available
        /// Downloaded; installs on quit.
        case staged
        /// The waiting update is the newest.
        case kept
        /// A newer version replaces the waiting one.
        case replaced
        /// The feed could not be read.
        case unreadable
        /// The waiting update could not be withdrawn.
        case couldNotReplace(String)
    }

    /// One line per check for the Logs window and Report a Problem's logs.txt:
    ///
    ///     App update check (hourly check): running 0.6.21-rc1, waiting 0.6.21-rc2, found 0.6.21-rc3: replacing 0.6.21-rc2 with 0.6.21-rc3.
    static func logLine(reason: String, running: String, staged: String?, found: String?, action: Action) -> String {
        var s = "App update check (\(reason)): running \(running), waiting \(staged ?? "none")"
        if let found { s += ", found \(found)" }
        s += ": " + describe(action, staged: staged, found: found) + "."
        return s
    }

    private static func describe(_ action: Action, staged: String?, found: String?) -> String {
        switch action {
        case .checking: return "checking"
        case .skipped(let why): return "skipped, \(why)"
        case .none: return "nothing newer"
        case .available: return "\(found ?? "an update") is available"
        case .staged: return "\(found ?? "the update") is downloaded and installs when you quit"
        case .kept: return "kept \(staged ?? "the waiting update"), the newest"
        case .replaced: return "replacing \(staged ?? "the waiting update") with \(found ?? "the newer version")"
        case .unreadable: return "couldn't read the list of updates, kept \(staged ?? "the waiting update")"
        case .couldNotReplace(let why): return "kept \(staged ?? "the waiting update") (\(why)), so it installs when you quit"
        }
    }
}

/// Reads `<item>`s from an appcast.
private final class FeedReader: NSObject, XMLParserDelegate {
    var items: [StagedUpdate.FeedItem] = []
    private var inItem = false
    private var text = ""
    private var shortVersion: String?
    private var version: String?
    private var channel: String?
    private var minimumSystemVersion: String?
    private var notes: String?

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String] = [:]) {
        text = ""
        if name == "item" {
            inItem = true
            shortVersion = nil; version = nil; channel = nil; minimumSystemVersion = nil; notes = nil
        }
        // Sparkle 1 style: the versions as attributes of the enclosure.
        if inItem, name == "enclosure" {
            version = version ?? attributes["sparkle:version"]
            shortVersion = shortVersion ?? attributes["sparkle:shortVersionString"]
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard inItem else { return }
        switch name {
        case "sparkle:shortVersionString": shortVersion = value
        case "sparkle:version": version = value
        case "sparkle:channel": channel = value.isEmpty ? nil : value
        case "sparkle:minimumSystemVersion": minimumSystemVersion = value
        case "sparkle:releaseNotesLink": notes = value
        case "item":
            inItem = false
            if let v = shortVersion ?? version, !v.isEmpty {
                items.append(.init(version: v, channel: channel,
                                   minimumSystemVersion: minimumSystemVersion, releaseNotesURL: notes))
            }
        default: break
        }
    }
}

/// Keeps the waiting update, checks the feed while one waits, replaces it
/// with a newer one, and installs it when the person asks (#120).
///
/// The app delegate supplies the effects; the tests supply fakes.
@MainActor
final class StagedUpdateController {
    struct Effects {
        /// Read the feed (cache-busted), giving up after `timeout`. Calls back
        /// on the main actor, with nil if it could not be read.
        var fetchFeed: (_ timeout: TimeInterval, _ done: @escaping @MainActor (Data?) -> Void) -> Void
        /// Withdraw the waiting update (remove Sparkle's installer job), taking
        /// no longer than `timeout`. Calls back true once the installer is
        /// gone, false (with why) if it could not be removed.
        var withdraw: (_ timeout: TimeInterval, _ done: @escaping @MainActor (Bool, String) -> Void) -> Void
        /// Whether a check after removing the waiting update would download
        /// the newer one (Sparkle's automatic download is on). If not, the
        /// waiting update is kept: removing it would leave nothing.
        var downloadsReplacement: () -> Bool = { true }
        /// Sparkle's `sessionInProgress`.
        var sessionInProgress: () -> Bool
        /// A background check that downloads the newest and waits to install
        /// it on quit, as at launch.
        var startCheck: (_ reason: String) -> Void
        /// Run `block` after `delay` seconds.
        var after: (_ delay: TimeInterval, _ block: @escaping @MainActor () -> Void) -> Void
        var allowedChannels: () -> Set<String>
        var log: (String) -> Void
        var systemVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    }

    let running: String
    private let effects: Effects

    /// The update downloaded and waiting to install on quit.
    private(set) var staged: AppUpdateWatch.Found?
    /// Sparkle's handler that installs it and relaunches now.
    private var installHandler: (() -> Void)?
    /// Ends a Sparkle session that only found this update already waiting
    /// (#130). Removing the installer doesn't end that one.
    private var releaseSession: (() -> Void)?
    /// Restart to update was chosen: nothing may withdraw the update now.
    private(set) var installRequested = false
    /// The app is quitting: no new withdraw may start.
    private(set) var quitting = false
    /// A newer version being fetched in place of a withdrawn one.
    private(set) var replacing: String?
    /// How many withdraws are under way. Until none is, nothing may install
    /// (Restart) or quit: the installer starts when the app quits, and must
    /// never be stopped part way.
    private var activeWithdraws = 0
    var withdrawing: Bool { activeWithdraws > 0 }
    private var withdrawWaiters: [@MainActor () -> Void] = []
    /// Newer versions a waiting update was already withdrawn for.
    private var tried: Set<String> = []

    /// Called whenever what the page should show changes: the update to
    /// name, and whether it is downloaded and waiting (readyToInstall).
    var onChange: ((AppUpdateWatch.Found?, _ ready: Bool) -> Void)?

    init(running: String, effects: Effects) {
        self.running = running
        self.effects = effects
    }

    /// An update is downloaded, waiting, and not being replaced.
    var hasStaged: Bool { staged != nil && installHandler != nil && replacing == nil && !withdrawing }

    /// Sparkle says an update is downloaded and installs on quit.
    func didStage(_ found: AppUpdateWatch.Found, install: @escaping () -> Void, release: (() -> Void)? = nil) {
        staged = found
        installHandler = install
        releaseSession = release
        replacing = nil
        effects.log(StagedUpdate.logLine(
            reason: "download finished", running: running, staged: found.version,
            found: found.version, action: .staged))
        onChange?(found, true)
    }

    /// Restart to update to X (D): install the waiting update and relaunch.
    /// Only ever on request. Chosen while the waiting update is being
    /// removed, it waits: if the removal fails the waiting update installs
    /// as asked; if it succeeds there is nothing left to install, and Restart
    /// is offered again once the newer version has downloaded.
    @discardableResult
    func installNow() -> Bool {
        guard installHandler != nil, staged != nil else { return false }
        if withdrawing {
            effects.log("Restart to update: waiting for the older update to be removed first.")
            withdrawWaiters.append { [weak self] in _ = self?.installNow() }
            return false
        }
        guard replacing == nil, let installHandler, let staged else { return false }
        installRequested = true
        effects.log("Restarting to install app update \(staged.version) (you asked).")
        installHandler()
        return true
    }

    /// Sparkle's installer stopped, so the waiting update can't install
    /// (#130): stop offering it. False when there is none, or when the app
    /// itself is removing it for a newer one (#120).
    func lost() -> Bool {
        guard let staged, replacing == nil, !withdrawing, !quitting else { return false }
        effects.log("App update \(staged.version) was waiting to install, but its installer stopped.")
        self.staged = nil
        installHandler = nil
        releaseSession = nil
        installRequested = false
        onChange?(staged, false)
        return true
    }

    /// What a check the person asked for (Check for App Updates…) found,
    /// in words they can read, and whether Restart to update is on offer.
    struct Answer: Equatable {
        var message: String
        var offersRestart: Bool
    }

    /// A check while an update waits (A): Sparkle can't check, so read the
    /// feed and replace the waiting update if something newer is out.
    /// `answer`, for a check the person asked for, says what it found.
    func checkWhileStaged(reason: String, answer: (@MainActor (Answer) -> Void)? = nil) {
        guard !installRequested, !quitting else { return }
        guard replacing == nil, !withdrawing else {
            log(reason, found: replacing, action: .skipped("a newer version is already on its way"))
            answer?(Answer(message: "A newer version of PsyNeuView is downloading. "
                           + "You'll be offered a restart when it's ready.", offersRestart: false))
            return
        }
        guard let staged else { return }
        let keepAnswer = Answer(
            message: "PsyNeuView \(staged.version) is downloaded and installs when you quit.", offersRestart: true)
        effects.fetchFeed(StagedUpdate.feedTimeout) { [weak self] data in
            guard let self, let current = self.staged, current == staged,
                  !self.installRequested, !self.quitting, self.replacing == nil, !self.withdrawing else { return }
            let (readable, newest) = self.newest(in: data)
            switch StagedUpdate.decide(staged: staged.version, readable: readable, newest: newest?.version, alreadyTried: self.tried) {
            case .unreadable:
                self.log(reason, found: nil, action: .unreadable)
                answer?(Answer(message: "PsyNeuView couldn't reach the update list just now. "
                               + keepAnswer.message, offersRestart: true))
            case .keep:
                self.log(reason, found: newest?.version, action: .kept)
                answer?(Answer(message: "PsyNeuView \(staged.version) is the newest version. "
                               + "It's downloaded and installs when you quit.", offersRestart: true))
            case .alreadyTried(let newer):
                self.log(reason, found: newer, action: .couldNotReplace("it was tried once already since the app started"))
                answer?(Answer(message: "PsyNeuView \(newer) is out, but the app couldn't get it in place of "
                               + "\(staged.version) this time. \(keepAnswer.message)", offersRestart: true))
            case .replace(let newer):
                guard self.effects.downloadsReplacement() else {
                    // Automatic install is off: nothing would download the
                    // newer one, so removing this one would leave nothing.
                    self.log(reason, found: newer, action: .couldNotReplace(
                        "installing updates automatically is off, so the newer version wouldn't download"))
                    answer?(Answer(message: "PsyNeuView \(newer) is out. \(keepAnswer.message) "
                                   + "After the restart, PsyNeuView offers \(newer).", offersRestart: true))
                    return
                }
                answer?(Answer(message: "PsyNeuView \(newer) is out. It's downloading in place of "
                               + "\(staged.version); you'll be offered a restart when it's ready.", offersRestart: false))
                self.replace(staged, with: newest!, reason: reason, newer: newer)
            }
        }
    }

    private func replace(_ staged: AppUpdateWatch.Found, with item: StagedUpdate.FeedItem, reason: String, newer: String) {
        tried.insert(newer)
        replacing = newer
        withdrawStaged(timeout: StagedUpdate.withdrawTimeout) { [weak self] ok, why in
            guard let self else { return }
            guard ok else {
                self.replacing = nil
                self.log(reason, found: newer, action: .couldNotReplace(why))
                // Still there: a restart asked for meanwhile can go ahead (#130).
                self.onChange?(staged, true)
                return
            }
            self.log(reason, found: newer, action: .replaced)
            self.staged = nil
            self.installHandler = nil
            self.releaseSession?()
            self.releaseSession = nil
            // The page names the newer version, not yet downloaded.
            self.onChange?(AppUpdateWatch.Found(
                version: item.version, releaseNotesURL: item.releaseNotesURL,
                isCandidate: item.channel == AppUpdateWatch.candidatesChannel), false)
            guard !self.quitting else { return }
            self.checkOnceSparkleIsFree(reason: "getting \(newer) in place of \(staged.version)", waited: 0)
        }
    }

    /// Withdraw through the effect, counted as under way so a quit or a
    /// Restart that comes meanwhile waits for it.
    private func withdrawStaged(timeout: TimeInterval, done: @escaping @MainActor (Bool, String) -> Void) {
        activeWithdraws += 1
        effects.withdraw(timeout) { [weak self] ok, why in
            guard let self else { return }
            self.activeWithdraws -= 1
            done(ok, why)
            guard !self.withdrawing else { return }
            let waiters = self.withdrawWaiters
            self.withdrawWaiters.removeAll()
            for w in waiters { w() }
        }
    }

    private func checkOnceSparkleIsFree(reason: String, waited: TimeInterval) {
        if !effects.sessionInProgress() {
            effects.startCheck(reason)
            return
        }
        guard waited < StagedUpdate.sessionWaitLimit else {
            replacing = nil
            effects.log("App update: the updater is still busy with the older update after "
                        + "\(Int(StagedUpdate.sessionWaitLimit)) s; the next check downloads the newest.")
            return
        }
        effects.after(StagedUpdate.sessionPollInterval) { [weak self] in
            self?.checkOnceSparkleIsFree(reason: reason, waited: waited + StagedUpdate.sessionPollInterval)
        }
    }

    /// Before quitting with an update waiting (B): a quick look at the feed,
    /// so a waiting update older than the newest is not installed. `done` is
    /// called exactly once, and the app then quits. It waits for any removal
    /// under way, which has its own time limit; otherwise it comes within
    /// `StagedUpdate.preQuitBudget` seconds.
    ///
    /// If something newer is out, the waiting update is removed and nothing
    /// installs on this quit; the next launch's check downloads the newest.
    /// Never removed once the time is up or Restart was chosen: the installer
    /// starts when the app quits, and it must not be stopped part way.
    func checkBeforeQuit(enabled: Bool, done: @escaping @MainActor () -> Void) {
        quitting = true
        var finished = false
        var withdrawStarted = false
        let finish: @MainActor () -> Void = { [weak self] in
            guard !finished else { return }
            finished = true
            if let self, self.withdrawing { self.withdrawWaiters.append(done) } else { done() }
        }
        guard enabled, let staged, hasStaged, !installRequested else { finish(); return }
        let reason = "before quitting"
        effects.after(StagedUpdate.preQuitBudget) { [weak self] in
            // Once removing has begun, its own time limit ends it.
            guard !finished, !withdrawStarted else { return }
            self?.log(reason, found: nil, action: .skipped("the update list didn't answer in time; \(staged.version) installs now"))
            finish()
        }
        effects.fetchFeed(StagedUpdate.preQuitFeedTimeout) { [weak self] data in
            guard let self, !finished else { return }
            // Restart was chosen meanwhile: it is installing; touch nothing.
            if self.installRequested { finish(); return }
            let (readable, newest) = self.newest(in: data)
            switch StagedUpdate.decide(staged: staged.version, readable: readable, newest: newest?.version, alreadyTried: []) {
            case .unreadable:
                self.log(reason, found: nil, action: .unreadable)
                finish()
            case .keep, .alreadyTried:
                self.log(reason, found: newest?.version, action: .kept)
                finish()
            case .replace(let newer):
                guard self.effects.downloadsReplacement() else {
                    self.log(reason, found: newer, action: .couldNotReplace(
                        "installing updates automatically is off, so the newer version wouldn't download"))
                    finish()
                    return
                }
                withdrawStarted = true
                let left = StagedUpdate.preQuitBudget - StagedUpdate.preQuitFeedTimeout
                self.withdrawStaged(timeout: left) { [weak self] ok, why in
                    if ok {
                        self?.staged = nil
                        self?.installHandler = nil
                        self?.effects.log(StagedUpdate.logLine(
                            reason: reason, running: self?.running ?? "", staged: staged.version, found: newer,
                            action: .skipped("\(newer) is newer, so \(staged.version) won't install; the next launch downloads \(newer)")))
                    } else {
                        self?.log(reason, found: newer, action: .couldNotReplace(why))
                    }
                    finish()
                }
            }
        }
    }

    /// Whether the feed was read, and its newest item this app may install.
    private func newest(in data: Data?) -> (Bool, StagedUpdate.FeedItem?) {
        let items = data.map(StagedUpdate.parseFeed) ?? []
        guard !items.isEmpty else { return (false, nil) }
        return (true, StagedUpdate.newest(
            in: items, allowedChannels: effects.allowedChannels(), systemVersion: effects.systemVersion))
    }

    private func log(_ reason: String, found: String?, action: StagedUpdate.Action) {
        effects.log(StagedUpdate.logLine(
            reason: reason, running: running, staged: staged?.version, found: found, action: action))
    }
}

/// The real effects: the network and Sparkle's launchd job. Kept apart from
/// the controller so tests never reach either.
enum StagedUpdateSystem {
    /// Read the feed, never from a cache, giving up after `timeout`.
    static func fetchFeed(_ url: URL, timeout: TimeInterval, done: @escaping @MainActor (Data?) -> Void) {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: config)
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: timeout)
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        session.dataTask(with: request) { data, response, _ in
            let ok = (response as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } ?? false
            let result = ok ? data : nil
            DispatchQueue.main.async { MainActor.assumeIsolated { done(result) } }
            session.finishTasksAndInvalidate()
        }.resume()
    }

    /// Remove Sparkle's installer job from this user's launchd, as Sparkle's
    /// own launcher does before starting a new installer, then wait (up to
    /// `timeout`) until launchd no longer lists it. The installer exits on
    /// SIGTERM straight away while it is only waiting for the app to quit.
    ///
    /// An installer that needed an administrator's password runs in the
    /// system domain, which this can't touch: it reports false and the
    /// waiting update stays.
    static func withdrawInstaller(label: String, timeout: TimeInterval, done: @escaping @MainActor (Bool, String) -> Void) {
        // The whole of it, launchctl calls included, ends by the deadline.
        let deadline = Date().addingTimeInterval(timeout)
        DispatchQueue.global(qos: .userInitiated).async {
            let finish: (Bool, String) -> Void = { ok, why in
                DispatchQueue.main.async { MainActor.assumeIsolated { done(ok, why) } }
            }
            let cantRemove = "the app couldn't remove the waiting update"
            switch launchctl(["list", label], deadline: deadline) {
            case .some(0): break
            case .some: return finish(false, "the waiting update is held where the app can't change it")
            case .none: return finish(false, cantRemove)
            }
            guard launchctl(["remove", label], deadline: deadline) == 0 else {
                return finish(false, cantRemove)
            }
            while Date() < deadline {
                switch launchctl(["list", label], deadline: deadline) {
                case .some(0): Thread.sleep(forTimeInterval: 0.05)  // still there
                case .some: return finish(true, "")                 // gone
                case .none: return finish(false, cantRemove)        // couldn't ask
                }
            }
            finish(false, "removing the waiting update took too long")
        }
    }

    /// `launchctl` with these arguments: its exit status, or nil if it
    /// couldn't be started or hadn't finished by `deadline` (then it is
    /// stopped).
    private static func launchctl(_ arguments: [String], deadline: Date) -> Int32? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = arguments
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in exited.signal() }
        do { try p.run() } catch { return nil }
        let wait = max(0, deadline.timeIntervalSinceNow)
        guard exited.wait(timeout: .now() + wait) == .success else {
            p.terminate()
            return nil
        }
        return p.terminationStatus
    }
}
