import Foundation
import Sparkle

/// Sparkle's user driver (#130): the app's own downloads report to
/// `UpdateFlow` and open no window; Check for App Updates… without a page
/// still gets Sparkle's own windows.
///
/// Which of the two is set for each session before it starts, and holds until
/// it ends.
@MainActor
final class UpdateUserDriver: NSObject, SPUUserDriver {
    private let standard: SPUStandardUserDriver
    /// True: the page's notice speaks, through `flow`. False: Sparkle's windows.
    var quiet = true
    weak var flow: UpdateFlow?

    init(hostBundle: Bundle) {
        standard = SPUStandardUserDriver(hostBundle: hostBundle, delegate: nil)
        super.init()
    }

    private static func sparkleChoice(_ choice: UpdateFlow.Choice) -> SPUUserUpdateChoice {
        switch choice {
        case .install: return .install
        case .dismiss: return .dismiss
        case .skip: return .skip
        }
    }

    func show(_ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) {
        // Never asked: Info.plist answers it, and the app does the scheduling (#81).
        reply(SUUpdatePermissionResponse(automaticUpdateChecks: false, sendSystemProfile: false))
    }

    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {
        guard quiet else { return standard.showUserInitiatedUpdateCheck(cancellation: cancellation) }
        flow?.checkStarted(cancel: cancellation)
    }

    func showUpdateFound(
        with item: SUAppcastItem, state: SPUUserUpdateState, reply: @escaping (SPUUserUpdateChoice) -> Void
    ) {
        guard quiet else { return standard.showUpdateFound(with: item, state: state, reply: reply) }
        guard let flow else { return reply(.dismiss) }
        let stage: UpdateFlow.FoundStage
        switch state.stage {
        case .downloaded: stage = .downloaded
        case .installing: stage = .installing
        default: stage = .notDownloaded
        }
        // What Sparkle's automatic updates don't download either.
        let manual = item.isInformationOnlyUpdate || item.isMajorUpgrade
            || item.signingValidationStatus == .failed
        flow.found(item.displayVersionString, stage: stage, manual: manual) { reply(Self.sparkleChoice($0)) }
    }

    func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {
        if !quiet { standard.showUpdateReleaseNotes(with: downloadData) }
    }

    func showUpdateReleaseNotesFailedToDownloadWithError(_ error: Error) {
        if !quiet { standard.showUpdateReleaseNotesFailedToDownloadWithError(error) }
    }

    func showUpdateNotFoundWithError(_ error: Error, acknowledgement: @escaping () -> Void) {
        guard quiet else {
            return standard.showUpdateNotFoundWithError(error, acknowledgement: acknowledgement)
        }
        flow?.nothingFound()
        acknowledgement()
    }

    func showUpdaterError(_ error: Error, acknowledgement: @escaping () -> Void) {
        guard quiet else { return standard.showUpdaterError(error, acknowledgement: acknowledgement) }
        flow?.failed(error as NSError)
        acknowledgement()
    }

    func showDownloadInitiated(cancellation: @escaping () -> Void) {
        guard quiet else { return standard.showDownloadInitiated(cancellation: cancellation) }
        flow?.downloadStarted(cancel: cancellation)
    }

    func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {
        guard quiet else { return standard.showDownloadDidReceiveExpectedContentLength(expectedContentLength) }
        flow?.expects(expectedContentLength)
    }

    func showDownloadDidReceiveData(ofLength length: UInt64) {
        guard quiet else { return standard.showDownloadDidReceiveData(ofLength: length) }
        flow?.received(length)
    }

    func showDownloadDidStartExtractingUpdate() {
        guard quiet else { return standard.showDownloadDidStartExtractingUpdate() }
        flow?.unpacking()
    }

    func showExtractionReceivedProgress(_ progress: Double) {
        if !quiet { standard.showExtractionReceivedProgress(progress) }
    }

    /// Unanswered, the update stays prepared and installs when the app quits,
    /// and Sparkle's session stays open, as `StagedUpdateController` expects.
    func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        guard quiet else { return standard.showReady(toInstallAndRelaunch: reply) }
        flow?.ready { reply(Self.sparkleChoice($0)) }
    }

    func showInstallingUpdate(
        withApplicationTerminated applicationTerminated: Bool,
        retryTerminatingApplication: @escaping () -> Void
    ) {
        if !quiet {
            standard.showInstallingUpdate(
                withApplicationTerminated: applicationTerminated,
                retryTerminatingApplication: retryTerminatingApplication)
        }
    }

    func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) {
        guard quiet else {
            return standard.showUpdateInstalledAndRelaunched(relaunched, acknowledgement: acknowledgement)
        }
        acknowledgement()
    }

    func dismissUpdateInstallation() {
        if !quiet { standard.dismissUpdateInstallation() }
    }

    func showUpdateInFocus() {
        if !quiet { standard.showUpdateInFocus() }
    }
}

/// Sparkle's updater with the app's user driver: what
/// `SPUStandardUpdaterController` was, with a choice of who shows a session.
@MainActor
final class AppUpdater {
    let updater: SPUUpdater
    let driver: UpdateUserDriver
    /// Why Sparkle couldn't start, for the log.
    private(set) var startError: Error?

    init(startingUpdater: Bool, updaterDelegate: SPUUpdaterDelegate) {
        driver = UpdateUserDriver(hostBundle: .main)
        updater = SPUUpdater(
            hostBundle: .main, applicationBundle: .main, userDriver: driver, delegate: updaterDelegate)
        guard startingUpdater else { return }
        do { try updater.start() } catch { startError = error }
    }

    /// A check in Sparkle's own windows, or those windows brought forward.
    func checkForUpdates(_ sender: Any?) {
        if !updater.sessionInProgress { driver.quiet = false }
        updater.checkForUpdates()
    }

    /// A check with no window; `UpdateFlow` decides what happens next.
    func checkQuietly() {
        guard !updater.sessionInProgress else { return }
        driver.quiet = true
        updater.checkForUpdates()
    }

    /// Sparkle's own window is showing a session.
    var showsSparkleWindow: Bool { updater.sessionInProgress && !driver.quiet }
}
