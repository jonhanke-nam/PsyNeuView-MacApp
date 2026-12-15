import Foundation

/// What the `pnvSettings` bridge needs from the app (#200). The app's real
/// one is `AppSettingsHost`; tests pass a fake.
@MainActor
protocol SettingsBridgeHost: AnyObject {
    var autoRestart: Bool { get }
    var launchAtLogin: Bool { get }
    var developerMode: Bool { get }
    func setAutoRestart(_ on: Bool)
    /// Nil when done, or why macOS refused.
    func setLaunchAtLogin(_ on: Bool) -> String?
    func setDeveloperMode(_ on: Bool)
    /// The app's copy of PsyNeuView's Connect to GitHub (PsyNeuView#639).
    var githubConnection: Bool { get }
    func setGitHubConnection(_ on: Bool)
    /// Whether the app update notice also offers release candidates.
    var receiveReleaseCandidates: Bool { get }
    func setReceiveReleaseCandidates(_ on: Bool)
    /// Report a Problem's two settings (#202), already checked by the bridge.
    var reportSendWith: String { get }
    var reportSendTo: String { get }
    func setReportSendWith(_ route: String)
    func setReportSendTo(_ address: String)
    func installState() -> SettingsBridge.InstallState
    func decide(_ choice: InstallSwitch.Choice) -> InstallSwitch.Decision
    /// An app update Sparkle found and that isn't installed yet (#6), as the
    /// bridge's `appUpdate` value.
    func appUpdate() -> [String: Any]
    /// Install and restart (#130): download the update if it isn't here yet,
    /// then restart, once the page has asked about unsaved work.
    func installAppUpdate()
    /// Where a download is, as the bridge's `updateProgress` value (#130).
    func updateProgress() -> [String: Any]
    /// Take back Install and restart while the update downloads (#130).
    func cancelUpdateRestart()
    /// Try again, after a download failed (#130).
    func retryUpdate()
    /// The failure was read: stop showing it (#130).
    func dismissUpdateFailure()
    /// The app's record of where PsyNeuLink comes from (#9), as
    /// `Preferences.pnlSourceDescription`: "github:devel", "pypi" or
    /// "local:<path>". The page compares it with the live install.
    var pnlRecord: String { get }
    /// Re-read the PsyNeuLink actually installed and bring the record in step
    /// (#9). The page calls this after a switch made through the backend.
    func syncPsyNeuLinkSource()
    /// Install updates automatically when the app quits (#79): Sparkle's
    /// `automaticallyDownloadsUpdates`. Nil when this app can't update itself
    /// (the test app), and the page hides the switch.
    var autoInstallUpdates: Bool? { get }
    func setAutoInstallUpdates(_ on: Bool)
    /// Check for updates automatically (#83): the app's own `checkForUpdates`
    /// record (#81), at launch and hourly. Off: no automatic checks at all;
    /// "Check for Updates…" still works. Nil when this app can't update
    /// itself (the test app), and the page hides the switch.
    var checkForUpdates: Bool? { get }
    func setCheckForUpdates(_ on: Bool)
    /// Whether the page should ask, once, "Install PsyNeuView updates
    /// automatically when you quit?" (#79).
    var autoInstallOffer: Bool { get }
    /// The answer: yes turns it on; either way it is never asked again.
    func answerAutoInstallOffer(_ yes: Bool)
    /// When the app last asked for an update (Sparkle's last check), for About.
    var lastUpdateCheck: Date? { get }
    /// Install the downloaded update and relaunch now (Restart now, #79).
    /// With nothing downloaded, the same as `installAppUpdate` (#130).
    func installAndRelaunch()
    /// The version this launch updated to, for "Updated to X" (#79), as the
    /// bridge's `justUpdated` value, or NSNull once dismissed or when none.
    func justUpdated() -> Any
    func dismissJustUpdated()
    /// Why an action can't run now (no backend, no checkout, GitHub off, an
    /// app that can't update itself), or nil when it can (#121). Checked
    /// before the reply, so the page can say why.
    func refusal(for action: SettingsBridge.Action) -> String?
    /// Run an action, exactly as its native menu item does (#121). Called
    /// after the reply is on its way: some actions close the window.
    func perform(_ action: SettingsBridge.Action)
    /// The native About's lines, for Settings ▸ About's Copy versions (#121).
    func versionReportLines() -> [String]
    /// The same report's parts as values (`VersionReport.aboutDetails`).
    func versionReportDetails() -> [String: Any]
    /// "Startup: usually 6.1 s on this Mac", from the startup-times log
    /// (#117/#118), or nil before any start finished (#121).
    func startupTimesSummary() -> String?
}

/// The `pnvSettings` bridge between PsyNeuView's Settings and the app (#200).
///
/// There is one Settings: PsyNeuView's, in the app window. ⌘, and the gear
/// icon both open it. The settings only the Mac app can act on — which
/// PsyNeuView install runs (#195), auto-restart, launch at login — appear in
/// its "Mac app" section, shown only when this bridge is present, and are read
/// and written through it. Same pattern as `pnvFile` (#28).
///
/// JS contract (frontend half: jonhanke-nam/PsyNeuView, `macAppSettings.ts`).
/// `postMessage` returns a Promise; a malformed message rejects it.
///
///     { op: "get" }                                  -> Snapshot
///     { op: "set", key, value: boolean }             -> Snapshot
///         key: "autoRestart" | "launchAtLogin" | "developerMode"
///            | "receiveReleaseCandidates"
///     { op: "set", key, value: string }              -> Snapshot
///         key: "reportSendWith" ("ask" | "mail" | "outlook" | "gmail")
///            | "reportSendTo"   (an email address, or "" for none)
///     { op: "checkInstall",  choice: "bundled" | "checkout", path? } -> Verdict
///     { op: "switchInstall", choice: "bundled" | "checkout", path? } -> Verdict
///         (when the verdict is a switch, the app then stops, switches and
///          starts again; the page goes away with the old server)
///     { op: "installUpdate" }                        -> Snapshot
///         (Install and restart, #130: downloads the update if needed, then
///          sends `pnv:restart-to-update`, so the page asks about unsaved
///          work; `updateProgress` says where it is. Apps before #130 opened
///          Sparkle's window, or did nothing while a download ran)
///     { op: "cancelUpdateRestart" }                  -> Snapshot
///         (takes that back. The download goes on only with automatic
///          install on; #130)
///     { op: "retryUpdate" }                          -> Snapshot
///     { op: "dismissUpdateFailure" }                 -> Snapshot
///         (Try again, and OK, after a failed download; #130)
///     { op: "set", key: "autoInstallUpdates", value: boolean } -> Snapshot
///         (Sparkle's automaticallyDownloadsUpdates; also counts as the
///          answer to the one-time offer; #79)
///     { op: "set", key: "checkForUpdates", value: boolean } -> Snapshot
///         (the app's automatic checks, at launch and hourly; takes effect
///          at once; #83)
///     { op: "answerAutoInstallOffer", value: boolean } -> Snapshot
///         (the one-time "Install updates automatically?" offer; #79)
///     { op: "installAndRelaunch" }                   -> Snapshot
///         (Restart now: installs the downloaded update and relaunches; #79)
///     { op: "dismissJustUpdated" }                   -> Snapshot
///         (hides "Updated to X" in every window; #79)
///     { op: "set", key: "githubConnection", value: boolean } -> Snapshot
///         (the app's copy of PsyNeuView's Settings ▸ General ▸ GitHub ▸
///          Connect to GitHub; the backend keeps the setting and the page
///          hands it over when it loads it and when it changes. Off, the app
///          makes no update checks and no checkout pull or fetch;
///          PsyNeuView#639)
///     { op: "syncPnlSource" }                        -> Snapshot
///         (re-reads the PsyNeuLink installed in the running environment and
///          makes the app's record match; the page calls it after a switch
///          made through the backend; #9)
///
///     { op: <Action> }                               -> { op, started: true }
///         (#121; runs what the native menu item runs, after the reply.
///          Rejects with the reason when it can't run now, or when a
///          developer action is asked for outside developer mode.)
///         Action: "checkNow"           App menu ▸ Check for App Updates…
///                 "restartPsyNeuView"  Services ▸ Restart (the page reloads
///                                      with the new server; save first)
///                 "openLogs"           Development ▸ View Logs
///                 "startReport"        Help ▸ Report a Problem…
///                 "runSetupWizard"     Development ▸ Setup Wizard…
///         Developer mode only:
///                 "switchBranch"       Development ▸ Switch Branch…
///                 "pullCheckout"       App menu ▸ Update PsyNeuView checkout…
///                 "runSelfCheck"       Development ▸ Run Self-Check…
///                 "openAPIDocs"        Development ▸ Open API Docs
///                 "copyBackendURL"     Development ▸ Copy Backend URL
///                 "revealRepo"         Development ▸ Reveal Repo in Finder
///                 "openRepoInEditor"   Development ▸ Open Repo in Editor
///                 "copyDiagnostics"    Development ▸ Copy Diagnostics
///     { op: "versionReport" }        -> { text, lines, details }
///         (the native About's text, for Copy versions; details: testBuild
///          (bundle id) | null, buildCommit | null, otherPsyNeuLinkSources,
///          runningFrom | null, dataFolder | null, settingsDomain; #121)
///     { op: "startupTimesSummary" }  -> { summary: string | null }
///         ("Startup: usually 6.1 s on this Mac"; null before any start
///          finished; #118, #121)
///
///     Snapshot = { install: { running, choice, checkoutPath, includedVersion,
///                             recentCheckouts }, autoRestart, launchAtLogin,
///                  developerMode, receiveReleaseCandidates, reportSendWith, reportSendTo,
///                  reportSendToDefault, appUpdate, pnlRecord,
///                  autoInstallUpdates?, checkForUpdates?, autoInstallOffer,
///                  githubConnection,
///                  lastUpdateCheck, justUpdated, actions, updateProgress }
///         updateProgress: { state: "idle" | "checking" | "downloading" |
///           "preparing" | "failed", version | null, percent | null, slow,
///           minutesLeft | null, stalled, restartWhenReady, message | null,
///           startedOver } (#130; absent from apps before it, whose Install
///           and restart says nothing while a download runs)
///         actions: the action ops this app answers (#121), so the page
///           shows a control only when the app can do it; absent from apps
///           before it, which the page treats as none
///         autoInstallUpdates: absent when the app can't update itself (#79)
///         checkForUpdates: absent when the app can't update itself, or is
///           older than #83
///         lastUpdateCheck: ISO 8601 time of the last check, or null (#79)
///         justUpdated: { version, releaseNotesURL | null } | null (#79)
///         pnlRecord = "github:<branch>" | "pypi" | "local:<path>"
///           (#9; the app's record of the PsyNeuLink source, absent from apps
///            before it)
///         appUpdate = { available: false }
///                   | { available: true, version, releaseNotesURL | null,
///                       releasedAt | null, candidate }
///           (candidate: true for a release candidate, which the app only
///            finds when receiveReleaseCandidates is on)
///           (#6; absent from apps before it, so the page treats a missing
///            key as "no update waiting")
///         (reportSendToDefault: who reports go to when "Send to" is empty,
///          for the page's placeholder; the page never hard-codes it)
///     Verdict  = { decision: "nothingToDo" | "useBundled" | "useCheckout"
///                            | "refuse", message, path? }
///
/// Events the app sends the page, as window CustomEvents:
///   `pnv:mac-settings-changed` (detail: Snapshot) after any change, so every
///   open window shows the same values — including when Sparkle finds an app
///   update (#6); `pnv:open-settings` for ⌘,; `pnv:open-shortcuts` for
///   Help ▸ Keyboard Shortcuts (PsyNeuView#292); `pnv:open-about` for
///   PsyNeuView ▸ About PsyNeuView, whenever the server is up (#121; the
///   page sets `window.__pnvHandlesOpenAbout` so an older page falls back to
///   the native About); `pnv:restart-psyneuview`, `pnv:restart-engine` and
///   `pnv:open-tutorials` for the native menus' items that run the page's
///   commands (PageCommand; flags `__pnvMenuRequests` / `__pnvMenuHandles`);
///   `pnv:app-update-ready`
///   (detail: { version }) when an update has downloaded and installs on
///   quit (#79); `pnv:app-update-progress` (detail: updateProgress) as a
///   download moves (#130; the page sets `window.__pnvHandlesUpdateProgress`,
///   so the app answers natively for an older page); `pnv:restart-to-update`,
///   a PageCommand, when an update is ready and Install and restart was
///   chosen: the page asks about unsaved work, then calls installAndRelaunch.
///
/// All message handling is here, as a pure function over a host, so it can
/// be tested without a web view.
enum SettingsBridge {
    static let handlerName = "pnvSettings"

    /// Settings whose home is the "Mac app" section (`settings:mac-app` in
    /// PsyNeuView's docs/settings-inventory.yaml). The policy test checks this
    /// list against its copy of the inventory.
    static let macAppKeys = [
        "install", "autoRestart", "launchAtLogin", "reportSendWith", "reportSendTo",
        // Shown in Developer, inside the Mac app only; Sparkle reads it.
        "receiveReleaseCandidates",
        // General ▸ Updates (#79); Sparkle's own automaticallyDownloadsUpdates.
        "autoInstallUpdates",
        // General ▸ Updates (#83); the app's own automatic checks (#81).
        "checkForUpdates",
    ]

    /// How Report a Problem may offer to send a report (#202). "ask" shows
    /// every way; the others lead with one, falling back when it's missing.
    static let reportSendWithChoices = ["ask", "mail", "outlook", "gmail"]

    /// Developer mode's one control is PsyNeuView's Preferences toggle, not
    /// the Mac app section. The app keeps the value for it because the page's
    /// own storage doesn't survive a relaunch inside the app (each launch
    /// serves the page from a new port, so a new origin), and because the app
    /// needs it before the page loads (the backend's `--reload`).
    /// Connect to GitHub (PsyNeuView#639) is the same kind: its one control is
    /// PsyNeuView's General ▸ GitHub, the backend keeps it, and the app keeps
    /// a copy because its update checks and a checkout's pull at launch come
    /// before the page.
    static let pageOwnedKeys = ["developerMode", "githubConnection"]

    static let changedEvent = "pnv:mac-settings-changed"
    /// PsyNeuView ▸ About PsyNeuView: the page's Settings ▸ About opens, the
    /// one home for About (PsyNeuView#729, #121).
    static let openAboutEvent = "pnv:open-about"
    /// Posted by About PsyNeuView; the object is the window whose page should
    /// open Settings ▸ About.
    static let openAboutRequested = Notification.Name("PsyNeuView.openWebAbout")
    /// Posted when a loaded page didn't take About (a PsyNeuView from before
    /// it): the native About window opens instead.
    static let aboutUnhandled = Notification.Name("PsyNeuView.webAboutUnhandled")

    /// Native menu items that run the page's own commands (PsyNeuView#729):
    /// the PsyNeuView menu's Restart PsyNeuView (the page asks about unsaved
    /// changes first, then calls `restartPsyNeuView`) and Restart Model
    /// Engine, and Tutorials and Walkthroughs in the Help and Tutorials menus.
    /// Each is a window event the page listens for (its
    /// `utils/macMenuCommands.ts`), delivered like ⌘,.
    enum PageCommand: String, CaseIterable, Sendable {
        case restartPsyNeuView = "pnv:restart-psyneuview"
        case restartEngine = "pnv:restart-engine"
        case openTutorials = "pnv:open-tutorials"
        /// The update is ready and the person asked to restart (#130): the
        /// page asks about unsaved work, then calls `installAndRelaunch`.
        case restartToUpdate = "pnv:restart-to-update"
    }

    /// Posted by a menu item for a page command; the object is the window,
    /// userInfo["command"] the PageCommand's raw value.
    static let pageCommandRequested = Notification.Name("PsyNeuView.pageCommand")
    /// Posted when a loaded page didn't take a page command (a PsyNeuView from
    /// before it); userInfo["command"]. The app does the native thing instead.
    static let pageCommandUnhandled = Notification.Name("PsyNeuView.pageCommandUnhandled")

    /// Sets the request flag, sends the event, and evaluates to whether the
    /// page handles it (`__pnvMenuHandles`), so an older page is noticed.
    static func pageCommandScript(_ command: PageCommand) -> String {
        let name = quoted(command.rawValue)
        return "(window.__pnvMenuRequests = window.__pnvMenuRequests || {})[\(name)] = true; "
            + eventScript(command.rawValue)
            + " !!(window.__pnvMenuHandles || {})[\(name)];"
    }

    /// Where About PsyNeuView, or a page command, goes.
    enum AboutRoute: Equatable {
        /// Settings ▸ About in this open window.
        case page
        /// Open the app window first; About opens once its page has loaded.
        case newWindow
        /// The native About window: the server isn't running, so there is no page.
        case native
    }

    /// One home for About (#121): the page's, whenever the server is up; the
    /// native window only as the fallback when it isn't.
    static func aboutRoute(serverRunning: Bool, hasAppWindow: Bool) -> AboutRoute {
        guard serverRunning else { return .native }
        return hasAppWindow ? .page : .newWindow
    }
    /// A download's progress (#130); detail: `updateProgress`.
    static let updateProgressEvent = "pnv:app-update-progress"

    /// Sends the progress and evaluates to whether the page shows it.
    static func updateProgressScript(_ detail: [String: Any]) -> String {
        eventScript(updateProgressEvent, detail: detail) + " !!window.__pnvHandlesUpdateProgress;"
    }

    /// Whether the page has edits that a restart would lose (#130). False for
    /// a page that doesn't say (a PsyNeuView from before it).
    static let unsavedWorkScript = "!!(window.__pnvHasUnsavedWork && window.__pnvHasUnsavedWork())"

    static let openSettingsEvent = "pnv:open-settings"
    /// Help ▸ Keyboard Shortcuts: the page's own reference opens (PsyNeuView#292).
    static let openShortcutsEvent = "pnv:open-shortcuts"

    /// Posted after any change, so every window's page hears about it.
    static let didChange = Notification.Name("PsyNeuView.settingsBridgeDidChange")
    /// Posted by ⌘,; the object is the window whose page should open Settings.
    static let openRequested = Notification.Name("PsyNeuView.openWebSettings")
    /// Posted by Help ▸ Keyboard Shortcuts; the object is the window whose
    /// page should open its Keyboard Shortcuts reference (PsyNeuView#292).
    static let openShortcutsRequested = Notification.Name("PsyNeuView.openWebShortcuts")

    struct InstallState: Equatable {
        /// "PsyNeuView 0.5.8, included with this app", or the checkout and branch.
        var running: String
        var choice: InstallSwitch.Choice
        /// The version this app carries, if this build has one.
        var includedVersion: String?
        var recentCheckouts: [String]
        /// When the included version was released (#15), once it is unpacked
        /// and its BUNDLED_VERSION says.
        var includedReleasedAt: Date? = nil
    }

    /// What the page can ask the app to do (#121): each one is a native menu
    /// item, run the same way the menu runs it.
    enum Action: String, CaseIterable, Sendable {
        case checkNow, restartPsyNeuView, openLogs, startReport, runSetupWizard
        case switchBranch, pullCheckout, runSelfCheck, openAPIDocs, copyBackendURL
        case revealRepo, openRepoInEditor, copyDiagnostics

        /// Gated like their menu items, which only developer mode shows.
        var developerOnly: Bool {
            switch self {
            case .checkNow, .restartPsyNeuView, .openLogs, .startReport, .runSetupWizard:
                return false
            case .switchBranch, .pullCheckout, .runSelfCheck, .openAPIDocs, .copyBackendURL,
                 .revealRepo, .openRepoInEditor, .copyDiagnostics:
                return true
            }
        }

        /// The native menu item it stands for, for the log.
        var menuItem: String {
            switch self {
            case .checkNow: return "Check for App Updates…"
            case .restartPsyNeuView: return "Restart"
            case .openLogs: return "View Logs"
            case .startReport: return "Report a Problem…"
            case .runSetupWizard: return "Setup Wizard…"
            case .switchBranch: return "Switch Branch…"
            case .pullCheckout: return "Update PsyNeuView checkout…"
            case .runSelfCheck: return "Run Self-Check…"
            case .openAPIDocs: return "Open API Docs"
            case .copyBackendURL: return "Copy Backend URL"
            case .revealRepo: return "Reveal Repo in Finder"
            case .openRepoInEditor: return "Open Repo in Editor"
            case .copyDiagnostics: return "Copy Diagnostics"
            }
        }
    }

    /// What decides whether an action can run now (#121), read by the app
    /// delegate when the page asks.
    struct ActionFacts: Equatable {
        var updatesEnabled = true
        var githubConnection = true
        /// A PsyNeuView folder is set (setup has run).
        var hasRepo = true
        /// It is a git checkout that can be pulled.
        var tracksGit = true
        /// It is the PsyNeuView included with the app: no branch to switch.
        var bundled = false
        var backendRunning = true
    }

    /// Why an action can't run now, in words for the page, or nil. The same
    /// conditions that grey out or hide the native menu items.
    static func refusal(for action: Action, facts f: ActionFacts) -> String? {
        switch action {
        case .checkNow:
            if !f.updatesEnabled { return "This test build doesn't update itself." }
            if !f.githubConnection {
                return "App updates come from GitHub, so PsyNeuView didn't check. " + AppUpdateWatch.githubOffMessage
            }
        case .restartPsyNeuView:
            if !f.hasRepo { return "PsyNeuView isn't set up yet. Run the Setup Wizard first." }
        case .switchBranch:
            if !f.hasRepo { return "No PsyNeuView folder is set." }
            if f.bundled { return "PsyNeuView is included with this app, so there is no branch to switch." }
        case .pullCheckout:
            if !f.hasRepo { return "No PsyNeuView folder is set." }
            if !f.tracksGit {
                return "PsyNeuView is included with this app, so there is no separate code update. "
                    + "Use Check now instead."
            }
        case .openAPIDocs, .copyBackendURL:
            if !f.backendRunning { return "The PsyNeuView server isn't running." }
        case .revealRepo, .openRepoInEditor:
            if !f.hasRepo { return "No PsyNeuView folder is set." }
        case .openLogs, .startReport, .runSetupWizard, .runSelfCheck, .copyDiagnostics:
            break
        }
        return nil
    }

    struct Failure: Error, Equatable {
        let message: String
    }

    /// The reply, and a switch to make once the reply is on its way.
    struct Outcome {
        var reply: Result<[String: Any], Failure>
        var switchTo: InstallSwitch.Decision? = nil
        /// An action to run once the reply is on its way (#121).
        var perform: Action? = nil
    }

    @MainActor
    static func handle(_ body: Any, host: SettingsBridgeHost) -> Outcome {
        guard let body = body as? [String: Any], let op = body["op"] as? String else {
            return fail("pnvSettings: message must be an object with an 'op' field")
        }
        switch op {
        case "get":
            return Outcome(reply: .success(snapshot(host)))

        case "set":
            guard let key = body["key"] as? String else {
                return fail("pnvSettings: 'set' needs a 'key'")
            }
            // The two report settings are text; everything else is a switch.
            switch key {
            case "reportSendWith":
                guard let value = body["value"] as? String,
                      reportSendWithChoices.contains(value) else {
                    return fail("pnvSettings: 'reportSendWith' takes "
                                + reportSendWithChoices.map { "\"\($0)\"" }.joined(separator: ", "))
                }
                host.setReportSendWith(value)
                return Outcome(reply: .success(snapshot(host)))
            case "reportSendTo":
                guard let raw = body["value"] as? String else {
                    return fail("pnvSettings: 'reportSendTo' takes an email address, or \"\" for none")
                }
                switch emailAddress(raw) {
                case .success(let address): host.setReportSendTo(address)
                case .failure(let why): return Outcome(reply: .failure(why))
                }
                return Outcome(reply: .success(snapshot(host)))
            default:
                break
            }
            guard let value = body["value"] as? Bool else {
                return fail("pnvSettings: '\(key)' takes true or false")
            }
            switch key {
            case "autoRestart":
                host.setAutoRestart(value)
            case "launchAtLogin":
                if let why = host.setLaunchAtLogin(value) { return fail(why) }
            case "developerMode":
                host.setDeveloperMode(value)
            case "githubConnection":
                host.setGitHubConnection(value)
            case "receiveReleaseCandidates":
                host.setReceiveReleaseCandidates(value)
            case "autoInstallUpdates":
                guard host.autoInstallUpdates != nil else {
                    return fail("pnvSettings: this app can't update itself")
                }
                host.setAutoInstallUpdates(value)
            case "checkForUpdates":
                guard host.checkForUpdates != nil else {
                    return fail("pnvSettings: this app can't update itself")
                }
                host.setCheckForUpdates(value)
            case "install":
                return fail("pnvSettings: switch installs with 'switchInstall'")
            default:
                return fail("pnvSettings: unknown setting '\(key)'")
            }
            return Outcome(reply: .success(snapshot(host)))

        case "installUpdate":
            host.installAppUpdate()
            return Outcome(reply: .success(snapshot(host)))

        case "cancelUpdateRestart":
            host.cancelUpdateRestart()
            return Outcome(reply: .success(snapshot(host)))

        case "retryUpdate":
            host.retryUpdate()
            return Outcome(reply: .success(snapshot(host)))

        case "dismissUpdateFailure":
            host.dismissUpdateFailure()
            return Outcome(reply: .success(snapshot(host)))

        case "syncPnlSource":
            host.syncPsyNeuLinkSource()
            return Outcome(reply: .success(snapshot(host)))

        case "answerAutoInstallOffer":
            guard let yes = body["value"] as? Bool else {
                return fail("pnvSettings: 'answerAutoInstallOffer' takes true or false")
            }
            host.answerAutoInstallOffer(yes)
            return Outcome(reply: .success(snapshot(host)))

        case "installAndRelaunch":
            host.installAndRelaunch()
            return Outcome(reply: .success(snapshot(host)))

        case "dismissJustUpdated":
            host.dismissJustUpdated()
            return Outcome(reply: .success(snapshot(host)))

        case "versionReport":
            let lines = host.versionReportLines()
            return Outcome(reply: .success([
                "text": lines.joined(separator: "\n"), "lines": lines,
                "details": host.versionReportDetails(),
            ]))

        case "startupTimesSummary":
            return Outcome(reply: .success(["summary": host.startupTimesSummary() ?? NSNull()]))

        case "checkInstall", "switchInstall":
            guard let choice = choice(from: body) else {
                return fail("pnvSettings: 'choice' must be \"bundled\" or \"checkout\"")
            }
            let decision = host.decide(choice)
            var outcome = Outcome(reply: .success(verdict(decision)))
            if op == "switchInstall" {
                switch decision {
                case .useBundled, .useCheckout: outcome.switchTo = decision
                case .nothingToDo, .refuse: break
                }
            }
            return outcome

        default:
            guard let action = Action(rawValue: op) else {
                return fail("pnvSettings: unknown op '\(op)'")
            }
            if action.developerOnly, !host.developerMode {
                return fail("pnvSettings: '\(op)' needs developer mode")
            }
            if let why = host.refusal(for: action) { return fail(why) }
            return Outcome(reply: .success(["op": op, "started": true]), perform: action)
        }
    }

    @MainActor
    static func snapshot(_ host: SettingsBridgeHost) -> [String: Any] {
        let install = host.installState()
        let checkoutPath: Any
        let choiceName: String
        switch install.choice {
        case .bundled:
            choiceName = "bundled"
            checkoutPath = NSNull()
        case .checkout(let path):
            choiceName = "checkout"
            checkoutPath = path
        }
        var snap: [String: Any] = [
            "install": [
                "running": install.running,
                "choice": choiceName,
                "checkoutPath": checkoutPath,
                "includedVersion": install.includedVersion ?? NSNull(),
                "includedReleasedAt": install.includedReleasedAt.map(AppUpdateWatch.iso8601) ?? NSNull(),
                "recentCheckouts": install.recentCheckouts,
            ] as [String: Any],
            "app": appInfo(),
            "autoRestart": host.autoRestart,
            "launchAtLogin": host.launchAtLogin,
            "developerMode": host.developerMode,
            "githubConnection": host.githubConnection,
            "receiveReleaseCandidates": host.receiveReleaseCandidates,
            "reportSendWith": host.reportSendWith,
            "reportSendTo": host.reportSendTo,
            "reportSendToDefault": ReportDefaults.contactEmail,
            "appUpdate": host.appUpdate(),
            "pnlRecord": host.pnlRecord,
            "autoInstallOffer": host.autoInstallOffer,
            "lastUpdateCheck": host.lastUpdateCheck.map(AppUpdateWatch.iso8601) ?? NSNull(),
            "justUpdated": host.justUpdated(),
            "actions": Action.allCases.map(\.rawValue),
            "updateProgress": host.updateProgress(),
        ]
        if let auto = host.autoInstallUpdates { snap["autoInstallUpdates"] = auto }
        if let check = host.checkForUpdates { snap["checkForUpdates"] = check }
        return snap
    }

    /// Ops after which every open window hears the new values, not only the
    /// one that asked.
    static let broadcastOps: Set<String> = ["set", "answerAutoInstallOffer", "dismissJustUpdated"]

    /// This app's version, build and build date, for Settings ▸ About (#15).
    /// `builtAt` is an ISO 8601 time in UTC, or null for a build with no
    /// PNVBuildDate (`swift run`, or from before #15).
    static func appInfo(bundle: Bundle = .main) -> [String: Any] {
        let info = bundle.infoDictionary ?? [:]
        return [
            "name": AppIdentity.current.displayName,
            "version": info["CFBundleShortVersionString"] as? String ?? NSNull(),
            "build": info["CFBundleVersion"] as? String ?? NSNull(),
            "builtAt": VersionReport.buildDate(in: bundle).map(AppUpdateWatch.iso8601) ?? NSNull(),
        ]
    }

    /// "Send to", trimmed: empty, or one plausible address. Not a full RFC
    /// check — just enough to catch a name or a typo with no `@` before it
    /// lands in every report's email.
    static func emailAddress(_ raw: String) -> Result<String, Failure> {
        let address = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if address.isEmpty { return .success("") }
        guard address.range(of: #"^[^@\s,;<>]+@[^@\s,;<>]+\.[^@\s,;<>]+$"#, options: .regularExpression) != nil else {
            return .failure(Failure(message: "“\(address)” doesn't look like an email address."))
        }
        return .success(address)
    }

    /// What Apply & Restart would do, in words for the Settings row.
    static func verdict(_ decision: InstallSwitch.Decision) -> [String: Any] {
        switch decision {
        case .nothingToDo:
            return ["decision": "nothingToDo", "message": "This is the PsyNeuView running now."]
        case .useBundled(let version):
            return [
                "decision": "useBundled",
                "message": "Apply & Restart switches to PsyNeuView \(version), included with this app.",
            ]
        case .useCheckout(let path):
            return [
                "decision": "useCheckout",
                "message": "Looks like a PsyNeuView checkout. Apply & Restart switches to it.",
                "path": path,
            ]
        case .refuse(let why):
            return ["decision": "refuse", "message": why]
        }
    }

    /// `{choice: "bundled"}` or `{choice: "checkout", path}`. A leading `~`
    /// is the home folder, as people type paths.
    static func choice(from body: [String: Any]) -> InstallSwitch.Choice? {
        switch body["choice"] as? String {
        case "bundled":
            return .bundled
        case "checkout":
            let raw = (body["path"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return .checkout((raw as NSString).expandingTildeInPath)
        default:
            return nil
        }
    }

    /// JS that delivers an event to the page. JSON is valid JS, so the detail
    /// is inlined as a literal.
    static func eventScript(_ name: String, detail: [String: Any]? = nil) -> String {
        var detailJS = "null"
        if let detail,
           let data = try? JSONSerialization.data(withJSONObject: detail, options: [.sortedKeys]),
           let json = String(data: data, encoding: .utf8) {
            detailJS = json
        }
        return "window.dispatchEvent(new CustomEvent(\(quoted(name)), { detail: \(detailJS) }));"
    }

    /// ⌘,. The flag covers a page that hasn't attached its listener yet: the
    /// page checks it when it mounts, and clears it when it opens Settings.
    static var openSettingsScript: String {
        "window.__pnvOpenSettingsRequested = true; " + eventScript(openSettingsEvent)
    }

    /// About PsyNeuView (#121). Delivered like ⌘,, and evaluates to whether
    /// the page handles it: a page that does sets `__pnvHandlesOpenAbout`
    /// when it mounts, so an older page that ignores the event is noticed and
    /// the native About opens instead.
    static var openAboutScript: String {
        "window.__pnvOpenAboutRequested = true; " + eventScript(openAboutEvent)
            + " !!window.__pnvHandlesOpenAbout;"
    }

    /// Help ▸ Keyboard Shortcuts (PsyNeuView#292). Delivered like ⌘,: the flag
    /// covers a page that hasn't attached its listener yet. A page from before
    /// the reference existed ignores both, harmlessly.
    static var openShortcutsScript: String {
        "window.__pnvOpenShortcutsRequested = true; " + eventScript(openShortcutsEvent)
    }

    private static func quoted(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    private static func fail(_ message: String) -> Outcome {
        Outcome(reply: .failure(Failure(message: message)))
    }
}
