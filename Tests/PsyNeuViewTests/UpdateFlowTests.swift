import Foundation
import XCTest
@testable import PsyNeuView

/// Install and restart while an update downloads, and what is said about the
/// download (#130): every state, including slow, stuck, failed and cancelled.
/// Sparkle is played by hand; nothing here reaches it, launchd or the network.
@MainActor
final class UpdateFlowTests: XCTestCase {

    /// Stands in for Sparkle and the app.
    final class World {
        var automatic = true
        var busy = false
        var refusal: String?
        var starts = 0
        var stops = 0
        var ticking = false
        var waiting = false
        var remembered: String?
        var logs: [String] = []
        var cancels = 0
        var choices: [UpdateFlow.Choice] = []
        var installs = 0
        var ready: [String] = []
        var shown: [UpdateFlow.Progress] = []
        var install: (() -> Void)?
        var release: (() -> Void)?
    }

    private func make(_ w: World, interrupted: String? = nil) -> UpdateFlow {
        let flow = UpdateFlow(interrupted: interrupted, effects: .init(
            startCheck: { w.starts += 1; w.busy = true },
            refusal: { w.refusal },
            sessionInProgress: { w.busy },
            downloadsWithoutAsking: { w.automatic },
            stopUnpacking: { w.stops += 1 },
            lostWaitingUpdate: { defer { w.waiting = false }; return w.waiting },
            rememberDownload: { w.remembered = $0 },
            setTicking: { w.ticking = $0 },
            log: { w.logs.append($0) }))
        flow.onChange = { w.shown.append($0) }
        flow.onReady = { version, install, release in
            w.ready.append(version)
            w.install = install
            w.release = release
        }
        return flow
    }

    /// Sparkle reads the list and finds `version`.
    private func find(_ version: String, _ flow: UpdateFlow, _ w: World, stage: UpdateFlow.FoundStage = .notDownloaded) {
        w.busy = true
        flow.checkStarted { w.cancels += 1 }
        flow.found(version, stage: stage, manual: false) { w.choices.append($0) }
    }

    private func startDownload(_ version: String, _ flow: UpdateFlow, _ w: World) {
        find(version, flow, w)
        flow.downloadStarted { w.cancels += 1 }
        flow.expects(1000)
    }

    private func finish(_ flow: UpdateFlow, _ w: World) {
        flow.unpacking()
        flow.ready { w.choices.append($0) }
    }

    private func tick(_ flow: UpdateFlow, _ n: Int) { for _ in 0..<n { flow.tick() } }

    private func urlError(_ code: Int) -> NSError {
        NSError(domain: UpdateCheckReport.sparkleErrorDomain, code: 2001, userInfo: [
            NSUnderlyingErrorKey: NSError(domain: NSURLErrorDomain, code: code)])
    }

    // MARK: The reported bug

    /// The owner's case: automatic install is on, the launch check is
    /// downloading, and Install and restart is clicked 7 seconds in.
    func testAClickDuringADownloadIsRememberedAndRestartsWhenItIsReady() {
        let w = World()
        let flow = make(w)
        startDownload("0.6.22", flow, w)
        flow.received(400)
        XCTAssertEqual(flow.progress.state, .downloading)
        XCTAssertEqual(flow.progress.percent, 40)
        XCTAssertFalse(flow.progress.restartWhenReady)
        flow.requestInstall()
        XCTAssertTrue(flow.progress.restartWhenReady, "the click shows at once")
        XCTAssertEqual(w.starts, 0, "the download under way is the one it waits for")
        finish(flow, w)
        XCTAssertEqual(w.ready, ["0.6.22"])
        XCTAssertTrue(flow.restartWhenReady, "the app asks for the restart now")
        XCTAssertEqual(w.choices, [.install], "nothing restarts until the app has asked about unsaved work")
        flow.restartHandled()
        XCTAssertFalse(flow.restartWhenReady)
        w.install?()
        XCTAssertEqual(w.choices, [.install, .install])
    }

    func testWithoutAClickNothingAsksForARestart() {
        let w = World()
        let flow = make(w)
        startDownload("0.6.22", flow, w)
        finish(flow, w)
        XCTAssertEqual(w.ready, ["0.6.22"])
        XCTAssertFalse(flow.restartWhenReady)
        XCTAssertEqual(flow.progress.state, .idle)
    }

    func testCancelWithAutomaticInstallKeepsTheDownloadAndDropsTheRestart() {
        let w = World()
        let flow = make(w)
        startDownload("0.6.22", flow, w)
        flow.requestInstall()
        flow.cancelRestart()
        XCTAssertFalse(flow.progress.restartWhenReady)
        XCTAssertEqual(flow.progress.state, .downloading)
        XCTAssertEqual(w.cancels, 0)
        finish(flow, w)
        XCTAssertEqual(w.ready, ["0.6.22"])
        XCTAssertFalse(flow.restartWhenReady)
    }

    // MARK: Automatic install off

    func testOneClickDownloadsThenRestarts() {
        let w = World()
        w.automatic = false
        let flow = make(w)
        // The quiet check offers it and downloads nothing.
        find("0.6.22", flow, w)
        XCTAssertEqual(w.choices, [.dismiss])
        XCTAssertEqual(flow.progress.state, .idle)
        w.busy = false
        flow.sessionEnded()

        flow.requestInstall()
        XCTAssertEqual(flow.progress.state, .checking)
        XCTAssertEqual(w.starts, 1)
        startDownload("0.6.22", flow, w)
        XCTAssertEqual(flow.progress.state, .downloading)
        flow.unpacking()
        XCTAssertEqual(flow.progress.state, .preparing)
        flow.ready { w.choices.append($0) }
        XCTAssertEqual(w.ready, ["0.6.22"])
        XCTAssertTrue(flow.restartWhenReady)
    }

    func testCancelWithAutomaticInstallOffStopsTheDownload() {
        let w = World()
        w.automatic = false
        let flow = make(w)
        flow.requestInstall()
        startDownload("0.6.22", flow, w)
        flow.cancelRestart()
        XCTAssertEqual(w.cancels, 1)
        XCTAssertEqual(flow.progress.state, .idle)
        XCTAssertNil(w.remembered)
        // Sparkle ends the session without an error: not a failure.
        w.busy = false
        flow.sessionEnded()
        XCTAssertEqual(flow.progress.state, .idle)
    }

    func testCancelWhileUnpackingDoesNotLeaveItToInstallOnQuit() {
        let w = World()
        w.automatic = false
        let flow = make(w)
        flow.requestInstall()
        startDownload("0.6.22", flow, w)
        flow.unpacking()
        flow.cancelRestart()
        XCTAssertEqual(flow.progress.state, .idle)
        flow.ready { w.choices.append($0) }
        XCTAssertEqual(w.choices.last, .skip)
        XCTAssertEqual(w.ready, [])
    }

    // MARK: Clicks at awkward moments

    func testAClickWhileTheAppIsOnlyCheckingDownloadsWhatItFinds() {
        let w = World()
        w.automatic = false
        let flow = make(w)
        w.busy = true
        flow.checkStarted { w.cancels += 1 }
        XCTAssertEqual(flow.progress.state, .idle, "the app's own check is silent")
        flow.requestInstall()
        XCTAssertEqual(flow.progress.state, .checking)
        flow.found("0.6.22", stage: .notDownloaded, manual: false) { w.choices.append($0) }
        XCTAssertEqual(w.choices, [.install])
        XCTAssertEqual(w.starts, 0)
    }

    func testAClickWhileAnOlderSessionIsEndingStartsAsSoonAsItHas() {
        let w = World()
        let flow = make(w)
        w.busy = true
        flow.requestInstall()
        XCTAssertEqual(flow.progress.state, .checking)
        XCTAssertEqual(w.starts, 0)
        w.busy = false
        flow.sessionEnded()
        XCTAssertEqual(w.starts, 1)
    }

    /// Try again, then Cancel, while the failed download's session is still
    /// ending: only the restart is cancelled (PsyNeuView#767). The download
    /// used to wait for the next hourly check, though the notice said the
    /// update still installs on quit.
    func testCancelDuringARetryKeepsTheDownload() {
        let w = World()
        let flow = make(w)
        startDownload("0.6.22", flow, w)
        flow.requestInstall()
        flow.failed(urlError(NSURLErrorNetworkConnectionLost))
        XCTAssertEqual(flow.progress.state, .failed)
        flow.retry()
        XCTAssertTrue(flow.progress.restartWhenReady)
        XCTAssertEqual(w.starts, 0, "the failed session hasn't ended")
        flow.cancelRestart()
        XCTAssertFalse(flow.progress.restartWhenReady)
        w.busy = false
        flow.sessionEnded()
        XCTAssertEqual(w.starts, 1, "the download starts now, not at the next check")
        startDownload("0.6.22", flow, w)
        finish(flow, w)
        XCTAssertEqual(w.ready, ["0.6.22"])
        XCTAssertFalse(flow.restartWhenReady, "and nothing restarts")
    }

    /// With automatic install off only the click wanted it: nothing starts.
    func testCancelDuringARetryWithAutomaticInstallOffStartsNothing() {
        let w = World()
        w.automatic = false
        let flow = make(w)
        w.busy = true
        flow.requestInstall()
        flow.cancelRestart()
        w.busy = false
        flow.sessionEnded()
        flow.tick()
        XCTAssertEqual(w.starts, 0)
        XCTAssertEqual(flow.progress.state, .idle)
    }

    /// An older update was being withdrawn for a newer one (#120) when
    /// Restart was clicked, and stayed after all.
    func testARestartHandledWhileWaitingForASessionStopsWaiting() {
        let w = World()
        let flow = make(w)
        w.busy = true
        flow.requestInstall()
        flow.restartHandled()
        XCTAssertEqual(flow.progress.state, .idle)
        w.busy = false
        tick(flow, 3)
        XCTAssertEqual(w.starts, 0)
    }

    func testTheUpdateIsGoneByTheTimeItIsClicked() {
        let w = World()
        let flow = make(w)
        flow.requestInstall()
        flow.checkStarted {}
        flow.nothingFound()
        XCTAssertEqual(flow.progress.state, .failed)
        XCTAssertTrue(flow.progress.message!.contains("newest version"))
    }

    func testGitHubTurnedOffIsSaid() {
        let w = World()
        w.refusal = "App updates come from GitHub."
        let flow = make(w)
        flow.requestInstall()
        XCTAssertEqual(flow.progress.state, .failed)
        XCTAssertEqual(flow.progress.message, "App updates come from GitHub.")
        XCTAssertEqual(w.starts, 0)
    }

    /// Reopened while Sparkle's installer still held an update: answering
    /// Sparkle's question would quit the app at once.
    func testAnUpdateAlreadyWaitingIsNeverInstalledWithoutAsking() {
        let w = World()
        w.automatic = false
        let flow = make(w)
        find("0.6.22", flow, w, stage: .installing)
        XCTAssertEqual(w.choices, [])
        XCTAssertEqual(w.ready, ["0.6.22"])
        w.release?()
        XCTAssertEqual(w.choices, [.dismiss])
    }

    func testAnUpdateSparkleCannotInstallByItselfSaysSo() {
        let w = World()
        let flow = make(w)
        flow.requestInstall()
        flow.checkStarted {}
        flow.found("1.0", stage: .notDownloaded, manual: true) { w.choices.append($0) }
        XCTAssertEqual(w.choices, [.dismiss])
        XCTAssertEqual(flow.progress.state, .failed)
    }

    // MARK: How far along

    func testNoNumberIsMadeUpWhenTheSizeIsUnknown() {
        let w = World()
        let flow = make(w)
        find("0.6.22", flow, w)
        flow.downloadStarted {}
        flow.received(5000)
        XCTAssertEqual(flow.progress.state, .downloading)
        XCTAssertNil(flow.progress.percent)
    }

    func testAHundredPercentIsOnlyForAFinishedDownload() {
        let w = World()
        let flow = make(w)
        startDownload("0.6.22", flow, w)
        flow.received(1200)
        XCTAssertEqual(flow.progress.percent, 99)
    }

    func testASlowDownloadSaysHowLongIsLeft() {
        let w = World()
        let flow = make(w)
        startDownload("0.6.22", flow, w)
        for _ in 0..<30 { flow.tick(); flow.received(1) }
        XCTAssertTrue(flow.progress.slow)
        XCTAssertEqual(flow.progress.minutesLeft, 16)  // 970 more at 1 a second
        for _ in 0..<10 { flow.tick(); flow.received(80) }
        XCTAssertFalse(flow.progress.slow)
    }

    func testTheClockRunsOnlyWhileSomethingIsUnderWay() {
        let w = World()
        let flow = make(w)
        startDownload("0.6.22", flow, w)
        XCTAssertTrue(w.ticking)
        finish(flow, w)
        XCTAssertFalse(w.ticking)
    }

    // MARK: Stuck

    func testAStuckDownloadSaysSoThenEndsAndCanBeTriedAgain() {
        let w = World()
        let flow = make(w)
        startDownload("0.6.22", flow, w)
        flow.requestInstall()
        flow.received(400)
        tick(flow, UpdateFlow.stalledAfter)
        XCTAssertTrue(flow.progress.stalled)
        flow.received(1)
        XCTAssertFalse(flow.progress.stalled)
        tick(flow, UpdateFlow.stuckDownload)
        XCTAssertEqual(flow.progress.state, .failed)
        XCTAssertTrue(flow.progress.message!.contains("nothing arrived"))
        XCTAssertEqual(w.cancels, 1, "Sparkle's session is ended, so it can't block the next")
        w.busy = false
        flow.sessionEnded()
        XCTAssertEqual(flow.progress.state, .failed)

        flow.retry()
        XCTAssertEqual(w.starts, 1)
        XCTAssertTrue(flow.progress.restartWhenReady, "the click still stands for Try again")
        startDownload("0.6.22", flow, w)
        XCTAssertEqual(flow.progress.percent, 0)
    }

    func testAStuckCheckEnds() {
        let w = World()
        let flow = make(w)
        flow.requestInstall()
        flow.checkStarted { w.cancels += 1 }
        tick(flow, UpdateFlow.stuckCheck)
        XCTAssertEqual(flow.progress.state, .failed)
        XCTAssertEqual(w.cancels, 1)
    }

    func testTheAppsOwnStuckCheckEndsQuietly() {
        let w = World()
        let flow = make(w)
        flow.checkStarted { w.cancels += 1 }
        tick(flow, UpdateFlow.stuckCheck)
        XCTAssertEqual(flow.progress.state, .idle)
        XCTAssertEqual(w.cancels, 1)
    }

    func testStuckUnpackingIsStopped() {
        let w = World()
        let flow = make(w)
        startDownload("0.6.22", flow, w)
        flow.unpacking()
        tick(flow, UpdateFlow.stuckUnpacking)
        XCTAssertEqual(w.stops, 1)
        XCTAssertEqual(flow.progress.state, .failed)
    }

    func testASessionThatEndsWithoutAWordIsNotLeftDownloading() {
        let w = World()
        let flow = make(w)
        startDownload("0.6.22", flow, w)
        w.busy = false
        flow.sessionEnded()
        XCTAssertEqual(flow.progress.state, .failed)
    }

    // MARK: Failed

    func testEachFailureInPlainWords() {
        func message(_ error: NSError) -> String { UpdateCheckReport.downloadMessage(error, version: "0.6.22") }
        XCTAssertTrue(message(urlError(NSURLErrorNotConnectedToInternet)).contains("offline"))
        XCTAssertTrue(message(urlError(NSURLErrorTimedOut)).contains("nothing arrived"))
        XCTAssertTrue(message(urlError(NSURLErrorNetworkConnectionLost)).contains("cut off"))
        XCTAssertTrue(message(NSError(domain: UpdateCheckReport.sparkleErrorDomain, code: 2001)).contains("server"))
        XCTAssertTrue(message(NSError(domain: UpdateCheckReport.sparkleErrorDomain, code: 3001)).contains("safety check"))
        XCTAssertTrue(message(NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError)).contains("full"))
        for code in [1000, 2000, 2001, 3001, 4000, 4005, 4007, 9999] {
            let text = message(NSError(domain: UpdateCheckReport.sparkleErrorDomain, code: code))
            XCTAssertFalse(text.contains("Sparkle") || text.contains("appcast"), text)
        }
    }

    func testAFailedDownloadIsShownEvenWithoutAClickAndOKClearsIt() {
        let w = World()
        let flow = make(w)
        startDownload("0.6.22", flow, w)
        flow.failed(urlError(NSURLErrorNetworkConnectionLost))
        w.busy = false
        flow.sessionEnded()
        XCTAssertEqual(flow.progress.state, .failed)
        XCTAssertNil(w.remembered)
        flow.dismissFailure()
        XCTAssertEqual(flow.progress.state, .idle)
    }

    /// Try again after an automatic download restarts nothing by itself.
    func testTryAgainDoesNotAddARestartNobodyAskedFor() {
        let w = World()
        let flow = make(w)
        startDownload("0.6.22", flow, w)
        flow.failed(urlError(NSURLErrorTimedOut))
        w.busy = false
        flow.sessionEnded()
        flow.retry()
        XCTAssertEqual(w.starts, 1)
        XCTAssertFalse(flow.restartWhenReady)
    }

    /// A click whose download failed must not restart the app an hour later,
    /// when the next check tries again.
    func testAnOldClickDoesNotOutliveItsFailure() {
        let w = World()
        let flow = make(w)
        startDownload("0.6.22", flow, w)
        flow.requestInstall()
        flow.failed(urlError(NSURLErrorTimedOut))
        w.busy = false
        flow.sessionEnded()
        startDownload("0.6.22", flow, w)  // the hourly check
        finish(flow, w)
        XCTAssertFalse(flow.restartWhenReady)
    }

    func testTheAppsOwnCheckFailingOfflineSaysNothing() {
        let w = World()
        let flow = make(w)
        flow.checkStarted {}
        flow.failed(urlError(NSURLErrorNotConnectedToInternet))
        XCTAssertEqual(flow.progress.state, .idle)
    }

    /// A replaced update's session ends with an error (#120): not a failure.
    func testAnErrorAfterTheUpdateWasReadyIsNotShown() {
        let w = World()
        let flow = make(w)
        startDownload("0.6.22", flow, w)
        finish(flow, w)
        flow.failed(NSError(domain: UpdateCheckReport.sparkleErrorDomain, code: 4005))
        XCTAssertEqual(flow.progress.state, .idle)
    }

    /// The installer stopped after the update was ready: Restart to update
    /// would do nothing, so say so and offer to download it again.
    func testAnUpdateThatCanNoLongerInstallSaysSo() {
        let w = World()
        let flow = make(w)
        startDownload("0.6.22", flow, w)
        finish(flow, w)
        w.waiting = true
        flow.failed(NSError(domain: UpdateCheckReport.sparkleErrorDomain, code: 4005))
        XCTAssertEqual(flow.progress.state, .failed)
        XCTAssertTrue(flow.progress.message!.contains("can't be installed"))
        w.busy = false
        flow.sessionEnded()
        flow.retry()
        XCTAssertEqual(w.starts, 1)
    }

    /// Cancel landing between Sparkle's question and its download.
    func testACancelJustBeforeTheDownloadStartsStopsIt() {
        let w = World()
        w.automatic = false
        let flow = make(w)
        flow.requestInstall()
        find("0.6.22", flow, w)
        XCTAssertEqual(w.choices, [.install])
        flow.cancelRestart()
        flow.downloadStarted { w.cancels += 1 }
        XCTAssertEqual(w.cancels, 1)
        XCTAssertEqual(flow.progress.state, .idle)
        XCTAssertNil(w.remembered)
    }

    // MARK: Quitting

    /// Keep downloading leaves the app running, so quitting must not have
    /// stopped the server already (a text check, like MenuParityTests).
    func testTheServerStopsOnlyOnceQuittingIsCertain() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/PsyNeuView/AppDelegate.swift")
        let app = try String(contentsOf: url, encoding: .utf8)
        XCTAssertEqual(app.components(separatedBy: "stopAllSync()").count - 1, 1)
        let end = try XCTUnwrap(app.range(of: "func applicationWillTerminate("))
        XCTAssertTrue(app[end.upperBound...].prefix(200).contains("processManager.stopAllSync()"))
    }

    func testTheDownloadIsRememberedUntilItIsDone() {
        let w = World()
        let flow = make(w)
        XCTAssertFalse(flow.downloadUnderWay)
        startDownload("0.6.22", flow, w)
        XCTAssertTrue(flow.downloadUnderWay)
        XCTAssertEqual(w.remembered, "0.6.22")
        finish(flow, w)
        XCTAssertFalse(flow.downloadUnderWay)
        XCTAssertNil(w.remembered)
    }

    func testTheNextLaunchSaysTheDownloadStartsOver() {
        let w = World()
        let flow = make(w, interrupted: "0.6.22")
        startDownload("0.6.22", flow, w)
        XCTAssertTrue(flow.progress.startedOver)
        let other = make(World(), interrupted: "0.6.22")
        startDownload("0.6.23", other, World())
        XCTAssertFalse(other.progress.startedOver)
        XCTAssertFalse(make(World(), interrupted: "").progress.startedOver)
    }

    // MARK: The bridge and the menu

    func testTheBridgeValue() {
        var p = UpdateFlow.Progress()
        p.state = .downloading
        p.version = "0.6.22"
        p.percent = 40
        p.restartWhenReady = true
        let v = p.bridgeValue
        XCTAssertEqual(v["state"] as? String, "downloading")
        XCTAssertEqual(v["version"] as? String, "0.6.22")
        XCTAssertEqual(v["percent"] as? Int, 40)
        XCTAssertEqual(v["restartWhenReady"] as? Bool, true)
        XCTAssertTrue(v["message"] is NSNull)
        let js = SettingsBridge.updateProgressScript(v)
        XCTAssertTrue(js.contains(#"new CustomEvent("pnv:app-update-progress""#), js)
        XCTAssertTrue(js.hasSuffix("!!window.__pnvHandlesUpdateProgress;"), js)
    }

    func testTheMenuItemFollowsTheUpdate() {
        func step(_ state: UpdateFlow.Progress.State, armed: Bool = false, ready: String? = nil) -> (String, UpdateMenuTitles.UpdateStep)? {
            var p = UpdateFlow.Progress()
            p.state = state
            p.restartWhenReady = armed
            if state == .downloading { p.percent = 40 }
            return UpdateMenuTitles.updateStep(ready: ready, available: "0.6.22", progress: p).map { ($0.title, $0.step) }
        }
        XCTAssertNil(UpdateMenuTitles.updateStep(ready: nil, available: nil, progress: .init()))
        XCTAssertEqual(step(.idle)?.0, "Install 0.6.22 and restart")
        XCTAssertEqual(step(.idle, ready: "0.6.22")?.0, "Restart to update to 0.6.22")
        XCTAssertEqual(step(.downloading)?.0, "Restart when 0.6.22 has downloaded (40% downloaded)")
        XCTAssertEqual(step(.downloading, armed: true)?.0, "Cancel the restart to update to 0.6.22 (40% downloaded)")
        XCTAssertEqual(step(.downloading, armed: true)?.1, .cancelRestart)
        XCTAssertEqual(step(.failed)?.1, .retry)
    }

    // MARK: A password

    func testAnAppSomeoneElseOwnsNeedsAPassword() throws {
        let app = FileManager.default.temporaryDirectory.appendingPathComponent("pnv-\(UUID().uuidString)/X.app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: app.deletingLastPathComponent()) }
        XCTAssertFalse(AppReplacement.needsPassword(bundlePath: app.path))
        XCTAssertTrue(AppReplacement.needsPassword(bundlePath: app.path, user: geteuid() + 1))
        XCTAssertTrue(AppReplacement.needsPassword(bundlePath: app.path, groups: []))
        XCTAssertTrue(AppReplacement.needsPassword(bundlePath: "/System/Applications/Calculator.app"))
    }
}
