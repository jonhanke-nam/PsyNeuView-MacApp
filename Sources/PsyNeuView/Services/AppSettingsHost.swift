import Foundation
import ServiceManagement

/// The app's side of the `pnvSettings` bridge (#200): the stored preferences,
/// the login item, and switching installs (#195).
@MainActor
final class AppSettingsHost: SettingsBridgeHost {
    let preferences: Preferences
    /// The process manager follows auto-restart as soon as it changes.
    var onAutoRestartChanged: ((Bool) -> Void)?
    /// The App menu shows or hides its developer item as soon as the mode
    /// changes (#214).
    var onDeveloperModeChanged: ((Bool) -> Void)?
    /// Connect to GitHub changed (PsyNeuView#639): the app delegate logs it
    /// and, turned on, looks for an app update if its checks are on.
    var onGitHubConnectionChanged: ((Bool) -> Void)?
    /// Asks Sparkle again, quietly, so turning release candidates on or off
    /// shows (or clears) a waiting candidate without waiting for the next
    /// scheduled check.
    var onReleaseCandidatesChanged: ((Bool) -> Void)?
    /// Stops PsyNeuView, switches to the chosen install and starts it. The
    /// services belong to the app delegate, so it does this.
    var onSwitchInstall: ((InstallSwitch.Decision) -> Void)?
    /// The app update Sparkle last found (#6); the app delegate keeps it
    /// current and posts `SettingsBridge.didChange` when it changes.
    var foundAppUpdate: AppUpdateWatch.Found?
    /// Install and restart (#130): the download and the restart belong to the
    /// app delegate.
    var onInstallAppUpdate: (() -> Void)?
    /// Re-reads the installed PsyNeuLink and updates the record (#9). The
    /// running environment belongs to the app delegate, so it does this.
    var onSyncPsyNeuLinkSource: (() -> Void)?

    /// Posted when an update has downloaded and installs on quit (#79);
    /// userInfo["version"]. Every window's page shows its quiet notice.
    static let updateReady = Notification.Name("PsyNeuView.appUpdateReady")

    /// Sparkle's `automaticallyDownloadsUpdates`, read and written through the
    /// app delegate, which owns the updater. Nil getter: this app can't update
    /// itself (the test app).
    var readAutoInstall: (() -> Bool)?
    var writeAutoInstall: ((Bool) -> Void)?
    /// The app's automatic update checks (#83), read and changed through the
    /// app delegate, which owns the hourly timer. Nil getter: this app can't
    /// update itself (the test app).
    var readCheckForUpdates: (() -> Bool)?
    var writeCheckForUpdates: ((Bool) -> Void)?
    /// Sparkle's last check, through the app delegate.
    var readLastUpdateCheck: (() -> Date?)?
    /// Where a download is (#130), for the snapshot; the app delegate keeps it.
    var progress = UpdateFlow.Progress()
    var onUpdateStep: ((UpdateMenuTitles.UpdateStep) -> Void)?
    var onDismissUpdateFailure: (() -> Void)?

    /// Posted when `progress` changes; userInfo["detail"] its bridge value.
    static let updateProgress = Notification.Name("PsyNeuView.appUpdateProgress")

    /// Installs the downloaded update and relaunches, once one is ready (#79).
    var installNow: (() -> Void)?
    /// The version this launch updated to (#79), until dismissed.
    var updatedTo: String?

    init(preferences: Preferences) {
        self.preferences = preferences
    }

    var autoRestart: Bool { preferences.autoRestart }
    var launchAtLogin: Bool { preferences.launchAtLogin }
    var developerMode: Bool { preferences.developerMode }

    func setAutoRestart(_ on: Bool) {
        preferences.autoRestart = on
        onAutoRestartChanged?(on)
    }

    func setLaunchAtLogin(_ on: Bool) -> String? {
        do {
            if on {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            // Said, not swallowed: the old window ticked the box and silently
            // did nothing when macOS refused.
            return "macOS didn't change the login item: \(error.localizedDescription)"
        }
        preferences.launchAtLogin = on
        return nil
    }

    func setDeveloperMode(_ on: Bool) {
        preferences.developerMode = on
        onDeveloperModeChanged?(on)
    }

    var githubConnection: Bool { preferences.githubConnection }

    func setGitHubConnection(_ on: Bool) {
        guard preferences.githubConnection != on else { return }
        preferences.githubConnection = on
        onGitHubConnectionChanged?(on)
    }

    var receiveReleaseCandidates: Bool { preferences.receiveReleaseCandidates }

    func setReceiveReleaseCandidates(_ on: Bool) {
        guard preferences.receiveReleaseCandidates != on else { return }
        preferences.receiveReleaseCandidates = on
        onReleaseCandidatesChanged?(on)
    }

    var reportSendWith: String { preferences.reportSendWith }
    var reportSendTo: String { preferences.reportSendTo }

    func setReportSendWith(_ route: String) {
        preferences.reportSendWith = route
    }

    func setReportSendTo(_ address: String) {
        preferences.reportSendTo = address
    }

    /// The version this app carries, if this build has one.
    private var archiveVersion: String? {
        BundledPsyNeuView.archiveURL()
            .flatMap { BundledPsyNeuView.version(fromArchiveName: $0.lastPathComponent) }
    }

    func installState() -> SettingsBridge.InstallState {
        let current = preferences.repoPath
        let choice = InstallSwitch.choice(
            currentPath: current?.path, current: current.map(InstallSwitch.facts(at:)))
        // Checkouts used before, with the one running now at the front.
        var recent = preferences.recentCheckouts
        if let current, InstallSwitch.kind(of: InstallSwitch.facts(at: current)) == .checkout {
            recent = InstallSwitch.remembering(current.path, in: recent)
        }
        return SettingsBridge.InstallState(
            running: InstallSwitch.describeRunning(current),
            choice: choice,
            includedVersion: archiveVersion,
            recentCheckouts: recent,
            includedReleasedAt: archiveVersion.flatMap {
                BundledPsyNeuView.installedReleaseDate(at: BundledPsyNeuView.installDirectory(version: $0))
            })
    }

    func decide(_ choice: InstallSwitch.Choice) -> InstallSwitch.Decision {
        let current = preferences.repoPath
        var target: InstallSwitch.Facts?
        if case .checkout(let path) = choice {
            target = InstallSwitch.facts(at: URL(fileURLWithPath: InstallSwitch.normalized(path)))
        }
        return InstallSwitch.decide(
            choice: choice,
            currentPath: current?.path,
            current: current.map(InstallSwitch.facts(at:)),
            archiveVersion: archiveVersion,
            target: target)
    }

    func appUpdate() -> [String: Any] {
        AppUpdateWatch.bridgeValue(
            running: AppUpdateWatch.runningVersion, found: foundAppUpdate, ready: readyToInstall)
    }

    func installAppUpdate() {
        onInstallAppUpdate?()
    }

    func updateProgress() -> [String: Any] { progress.bridgeValue }
    func cancelUpdateRestart() { onUpdateStep?(.cancelRestart) }
    func retryUpdate() { onUpdateStep?(.retry) }
    func dismissUpdateFailure() { onDismissUpdateFailure?() }

    var pnlRecord: String { preferences.pnlSourceDescription }

    func syncPsyNeuLinkSource() {
        onSyncPsyNeuLinkSource?()
    }

    var autoInstallUpdates: Bool? { readAutoInstall?() }

    func setAutoInstallUpdates(_ on: Bool) {
        writeAutoInstall?(on)
        // Changing the setting answers the question: it is never asked after.
        preferences.autoInstallAsked = true
    }

    var checkForUpdates: Bool? { readCheckForUpdates?() }

    func setCheckForUpdates(_ on: Bool) {
        writeCheckForUpdates?(on)
    }

    var autoInstallOffer: Bool {
        AppUpdateWatch.shouldOfferAutoInstall(
            updatesEnabled: readAutoInstall != nil,
            autoInstall: autoInstallUpdates ?? false,
            asked: preferences.autoInstallAsked)
    }

    func answerAutoInstallOffer(_ yes: Bool) {
        if yes { writeAutoInstall?(true) }
        preferences.autoInstallAsked = true
    }

    var lastUpdateCheck: Date? { readLastUpdateCheck?() }

    func installAndRelaunch() {
        if let installNow { installNow() } else { onInstallAppUpdate?() }
    }

    func justUpdated() -> Any {
        AppUpdateWatch.justUpdatedValue(
            version: updatedTo,
            notesVersion: preferences.foundUpdateVersion,
            notesURL: preferences.foundUpdateNotesURL)
    }

    func dismissJustUpdated() {
        updatedTo = nil
    }

    /// The update is ready to install on quit (#79).
    var readyToInstall: Bool { installNow != nil }

    // MARK: Actions (#121)

    /// Why an action can't run now, decided by the app delegate, which owns
    /// the services, the checkout and the updater.
    var actionRefusal: ((SettingsBridge.Action) -> String?)?
    /// Runs an action through the same method its menu item calls.
    var onAction: ((SettingsBridge.Action) -> Void)?
    /// The native About's lines.
    var readVersionReport: (() -> [String])?
    /// Lines for the app's log.
    var log: ((String) -> Void)?

    func refusal(for action: SettingsBridge.Action) -> String? {
        let why = actionRefusal?(action) ?? (onAction == nil ? "This app can't do that yet." : nil)
        if let why { log?("Settings asked for \(action.menuItem); not done: \(why)") }
        return why
    }

    func perform(_ action: SettingsBridge.Action) {
        log?("Settings asked for \(action.menuItem).")
        onAction?(action)
    }

    func versionReportLines() -> [String] { readVersionReport?() ?? [] }

    func versionReportDetails() -> [String: Any] {
        VersionReport.aboutDetails(
            identity: AppIdentity.current,
            buildCommit: VersionReport.buildCommit(),
            availableSources: VersionReport.availablePsyNeuLinkSources(),
            bundlePath: InstallSwitch.abbreviated(Bundle.main.bundlePath),
            dataFolder: InstallSwitch.abbreviated(BundledPsyNeuView.supportDirectory().path))
    }

    func startupTimesSummary() -> String? {
        StartupTimesLog.headline(StartupTimesLog.read())
    }

    func switchInstall(_ decision: InstallSwitch.Decision) {
        onSwitchInstall?(decision)
    }
}
