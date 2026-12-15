import Foundation
import XCTest
@testable import PsyNeuView

/// The `pnvSettings` bridge's message handling (#200), over a fake host.
@MainActor
final class SettingsBridgeTests: XCTestCase {

    final class FakeHost: SettingsBridgeHost {
        var autoRestart = false
        var launchAtLogin = false
        var developerMode = false
        var reportSendWith = "ask"
        var reportSendTo = ""
        var loginRefusal: String?
        var decision: InstallSwitch.Decision = .nothingToDo
        var decidedChoices: [InstallSwitch.Choice] = []
        var install = SettingsBridge.InstallState(
            running: "PsyNeuView 0.5.8, included with this app",
            choice: .bundled, includedVersion: "0.5.8",
            recentCheckouts: ["/code/PsyNeuView"])

        func setAutoRestart(_ on: Bool) { autoRestart = on }
        func setLaunchAtLogin(_ on: Bool) -> String? {
            if let loginRefusal { return loginRefusal }
            launchAtLogin = on
            return nil
        }
        func setDeveloperMode(_ on: Bool) { developerMode = on }
        var githubConnection = true
        func setGitHubConnection(_ on: Bool) { githubConnection = on }
        var receiveReleaseCandidates = false
        func setReceiveReleaseCandidates(_ on: Bool) { receiveReleaseCandidates = on }
        func setReportSendWith(_ route: String) { reportSendWith = route }
        func setReportSendTo(_ address: String) { reportSendTo = address }
        func installState() -> SettingsBridge.InstallState { install }
        func decide(_ choice: InstallSwitch.Choice) -> InstallSwitch.Decision {
            decidedChoices.append(choice)
            return decision
        }
        var found: AppUpdateWatch.Found?
        var installRequests = 0
        func appUpdate() -> [String: Any] {
            AppUpdateWatch.bridgeValue(running: "0.5.22", found: found)
        }
        func installAppUpdate() { installRequests += 1 }
        // Downloads (#130)
        var progress = UpdateFlow.Progress()
        var cancelled = 0, retried = 0, dismissed = 0
        func updateProgress() -> [String: Any] { progress.bridgeValue }
        func cancelUpdateRestart() { cancelled += 1 }
        func retryUpdate() { retried += 1 }
        func dismissUpdateFailure() { dismissed += 1 }
        var pnlRecord = "github:devel"
        var pnlSyncRequests = 0
        func syncPsyNeuLinkSource() { pnlSyncRequests += 1; pnlRecord = "local:/checkout" }
        // Automatic install (#79): off until someone says yes.
        var autoInstallUpdates: Bool? = false
        var asked = false
        func setAutoInstallUpdates(_ on: Bool) { autoInstallUpdates = on; asked = true }
        var autoInstallOffer: Bool {
            AppUpdateWatch.shouldOfferAutoInstall(
                updatesEnabled: autoInstallUpdates != nil,
                autoInstall: autoInstallUpdates ?? false, asked: asked)
        }
        func answerAutoInstallOffer(_ yes: Bool) {
            if yes { autoInstallUpdates = true }
            asked = true
        }
        // Check for updates automatically (#83): on by default.
        var checkForUpdates: Bool? = true
        func setCheckForUpdates(_ on: Bool) { checkForUpdates = on }
        var lastUpdateCheck: Date? = nil
        var relaunchRequests = 0
        func installAndRelaunch() { relaunchRequests += 1 }
        var updatedTo: String? = nil
        func justUpdated() -> Any {
            AppUpdateWatch.justUpdatedValue(version: updatedTo, notesVersion: "", notesURL: "")
        }
        func dismissJustUpdated() { updatedTo = nil }
        // Actions (#121)
        var facts = SettingsBridge.ActionFacts()
        var performed: [SettingsBridge.Action] = []
        func refusal(for action: SettingsBridge.Action) -> String? {
            SettingsBridge.refusal(for: action, facts: facts)
        }
        func perform(_ action: SettingsBridge.Action) { performed.append(action) }
        var aboutLines = ["PsyNeuView app 0.6.21", "PsyNeuView 0.6.28, included with this app",
                          "PsyNeuLink 0.21.0.0, installed from GitHub devel"]
        func versionReportLines() -> [String] { aboutLines }
        func versionReportDetails() -> [String: Any] {
            VersionReport.aboutDetails(
                identity: .test, buildCommit: "abc1234", availableSources: ["devel", "pypi"],
                bundlePath: "/Applications/PsyNeuView Test.app", dataFolder: "~/Library/Application Support/PsyNeuView Test")
        }
        var startupSummary: String? = "Startup: usually 6.1 s on this Mac (30 starts)"
        func startupTimesSummary() -> String? { startupSummary }
    }

    private func reply(_ outcome: SettingsBridge.Outcome) -> [String: Any]? {
        if case .success(let value) = outcome.reply { return value }
        return nil
    }

    private func failure(_ outcome: SettingsBridge.Outcome) -> String? {
        if case .failure(let f) = outcome.reply { return f.message }
        return nil
    }

    func testGetDescribesEverySetting() throws {
        let host = FakeHost()
        host.autoRestart = true
        let snapshot = try XCTUnwrap(reply(SettingsBridge.handle(["op": "get"], host: host)))
        XCTAssertEqual(snapshot["autoRestart"] as? Bool, true)
        XCTAssertEqual(snapshot["launchAtLogin"] as? Bool, false)
        XCTAssertEqual(snapshot["developerMode"] as? Bool, false)
        XCTAssertEqual(snapshot["receiveReleaseCandidates"] as? Bool, false)
        XCTAssertEqual(snapshot["reportSendWith"] as? String, "ask")
        XCTAssertEqual(snapshot["reportSendTo"] as? String, "")
        XCTAssertEqual(snapshot["reportSendToDefault"] as? String, ReportDefaults.contactEmail)
        let install = try XCTUnwrap(snapshot["install"] as? [String: Any])
        XCTAssertEqual(install["choice"] as? String, "bundled")
        XCTAssertTrue(install["checkoutPath"] is NSNull)
        XCTAssertEqual(install["includedVersion"] as? String, "0.5.8")
        XCTAssertEqual(install["running"] as? String, "PsyNeuView 0.5.8, included with this app")
        XCTAssertEqual(install["recentCheckouts"] as? [String], ["/code/PsyNeuView"])
    }

    /// PsyNeuView's Connect to GitHub (PsyNeuView#639): the page hands the
    /// backend's value to the app, which reports its copy back.
    func testGitHubConnectionIsThePagesToSet() throws {
        let host = FakeHost()
        let before = try XCTUnwrap(reply(SettingsBridge.handle(["op": "get"], host: host)))
        XCTAssertEqual(before["githubConnection"] as? Bool, true)
        let after = try XCTUnwrap(reply(SettingsBridge.handle(
            ["op": "set", "key": "githubConnection", "value": false], host: host)))
        XCTAssertFalse(host.githubConnection)
        XCTAssertEqual(after["githubConnection"] as? Bool, false)
        XCTAssertTrue(SettingsBridge.pageOwnedKeys.contains("githubConnection"))
        XCTAssertFalse(SettingsBridge.macAppKeys.contains("githubConnection"))
    }

    func testACheckoutInUseIsNamed() throws {
        let host = FakeHost()
        host.install.choice = .checkout("/code/PsyNeuView")
        let snapshot = try XCTUnwrap(reply(SettingsBridge.handle(["op": "get"], host: host)))
        let install = try XCTUnwrap(snapshot["install"] as? [String: Any])
        XCTAssertEqual(install["choice"] as? String, "checkout")
        XCTAssertEqual(install["checkoutPath"] as? String, "/code/PsyNeuView")
    }

    func testSetChangesTheSettingAndRepliesWithTheNewValues() throws {
        let host = FakeHost()
        let a = try XCTUnwrap(reply(SettingsBridge.handle(
            ["op": "set", "key": "autoRestart", "value": true], host: host)))
        XCTAssertTrue(host.autoRestart)
        XCTAssertEqual(a["autoRestart"] as? Bool, true)

        _ = SettingsBridge.handle(["op": "set", "key": "launchAtLogin", "value": true], host: host)
        XCTAssertTrue(host.launchAtLogin)

        _ = SettingsBridge.handle(["op": "set", "key": "developerMode", "value": true], host: host)
        XCTAssertTrue(host.developerMode)

        let c = try XCTUnwrap(reply(SettingsBridge.handle(
            ["op": "set", "key": "receiveReleaseCandidates", "value": true], host: host)))
        XCTAssertTrue(host.receiveReleaseCandidates)
        XCTAssertEqual(c["receiveReleaseCandidates"] as? Bool, true)
    }

    func testARefusedLoginItemRejectsWithTheReason() {
        let host = FakeHost()
        host.loginRefusal = "macOS didn't change the login item: nope"
        let outcome = SettingsBridge.handle(
            ["op": "set", "key": "launchAtLogin", "value": true], host: host)
        XCTAssertEqual(failure(outcome), "macOS didn't change the login item: nope")
        XCTAssertFalse(host.launchAtLogin)
    }

    func testMalformedMessagesAreRejected() {
        let host = FakeHost()
        XCTAssertNotNil(failure(SettingsBridge.handle("get", host: host)))
        XCTAssertNotNil(failure(SettingsBridge.handle(["nope": 1], host: host)))
        XCTAssertNotNil(failure(SettingsBridge.handle(["op": "explode"], host: host)))
        XCTAssertNotNil(failure(SettingsBridge.handle(["op": "set", "value": true], host: host)))
        XCTAssertNotNil(failure(SettingsBridge.handle(
            ["op": "set", "key": "autoRestart", "value": "yes"], host: host)))
        XCTAssertNotNil(failure(SettingsBridge.handle(
            ["op": "set", "key": "pnlSource", "value": true], host: host)))
        XCTAssertFalse(host.autoRestart)
    }

    func testTheInstallIsSwitchedNotSet() {
        let host = FakeHost()
        let outcome = SettingsBridge.handle(["op": "set", "key": "install", "value": true], host: host)
        XCTAssertEqual(failure(outcome), "pnvSettings: switch installs with 'switchInstall'")
    }

    func testCheckInstallSaysWhatWouldHappenAndSwitchesNothing() throws {
        let host = FakeHost()
        host.decision = .useCheckout(path: "/code/PsyNeuView")
        let outcome = SettingsBridge.handle(
            ["op": "checkInstall", "choice": "checkout", "path": "/code/PsyNeuView/"], host: host)
        let verdict = try XCTUnwrap(reply(outcome))
        XCTAssertEqual(verdict["decision"] as? String, "useCheckout")
        XCTAssertEqual(verdict["path"] as? String, "/code/PsyNeuView")
        XCTAssertNil(outcome.switchTo)
        // The path arrives normalized: expanding `~` also drops the trailing
        // slash, so "is this checkout already running?" compares like with like.
        XCTAssertEqual(host.decidedChoices, [.checkout("/code/PsyNeuView")])
    }

    func testSwitchInstallSwitchesOnlyWhenThereIsSomethingToSwitchTo() {
        let host = FakeHost()
        host.decision = .useBundled(version: "0.5.8")
        XCTAssertEqual(
            SettingsBridge.handle(["op": "switchInstall", "choice": "bundled"], host: host).switchTo,
            .useBundled(version: "0.5.8"))

        host.decision = .refuse("There is no folder at /nope.")
        let refused = SettingsBridge.handle(
            ["op": "switchInstall", "choice": "checkout", "path": "/nope"], host: host)
        XCTAssertNil(refused.switchTo)
        XCTAssertEqual(reply(refused)?["decision"] as? String, "refuse")
        XCTAssertEqual(reply(refused)?["message"] as? String, "There is no folder at /nope.")

        host.decision = .nothingToDo
        XCTAssertNil(SettingsBridge.handle(["op": "switchInstall", "choice": "bundled"], host: host).switchTo)
    }

    func testAnUnknownChoiceIsRejected() {
        let host = FakeHost()
        XCTAssertNotNil(failure(SettingsBridge.handle(["op": "checkInstall", "choice": "other"], host: host)))
        XCTAssertTrue(host.decidedChoices.isEmpty)
    }

    func testATypedHomeFolderIsExpanded() {
        let choice = SettingsBridge.choice(from: ["choice": "checkout", "path": " ~/code/PsyNeuView "])
        XCTAssertEqual(choice, .checkout(NSHomeDirectory() + "/code/PsyNeuView"))
    }

    func testEventScriptsCarryTheirDetailAsJSON() {
        let script = SettingsBridge.eventScript("pnv:mac-settings-changed", detail: ["autoRestart": true])
        XCTAssertEqual(
            script,
            "window.dispatchEvent(new CustomEvent(\"pnv:mac-settings-changed\", { detail: {\"autoRestart\":true} }));")
        XCTAssertTrue(SettingsBridge.openSettingsScript.hasPrefix("window.__pnvOpenSettingsRequested = true;"))
        XCTAssertTrue(SettingsBridge.openSettingsScript.contains("\"pnv:open-settings\""))
    }

    /// Help ▸ Keyboard Shortcuts (PsyNeuView#292): the same flag-then-event
    /// delivery as ⌘,, under the names the page listens for
    /// (frontend/src/shortcuts/reference.ts).
    func testHelpKeyboardShortcutsAsksThePageForItsReference() {
        XCTAssertEqual(SettingsBridge.openShortcutsEvent, "pnv:open-shortcuts")
        XCTAssertTrue(SettingsBridge.openShortcutsScript.hasPrefix("window.__pnvOpenShortcutsRequested = true;"))
        XCTAssertTrue(SettingsBridge.openShortcutsScript.contains("\"pnv:open-shortcuts\""))
    }

    // MARK: Report a Problem's settings (#202)

    func testReportSendWithTakesOneOfItsChoices() throws {
        let host = FakeHost()
        for route in ["mail", "outlook", "gmail", "ask"] {
            let snapshot = try XCTUnwrap(reply(SettingsBridge.handle(
                ["op": "set", "key": "reportSendWith", "value": route], host: host)))
            XCTAssertEqual(host.reportSendWith, route)
            XCTAssertEqual(snapshot["reportSendWith"] as? String, route)
        }
        XCTAssertNotNil(failure(SettingsBridge.handle(
            ["op": "set", "key": "reportSendWith", "value": "carrier pigeon"], host: host)))
        XCTAssertNotNil(failure(SettingsBridge.handle(
            ["op": "set", "key": "reportSendWith", "value": true], host: host)))
        XCTAssertEqual(host.reportSendWith, "ask")
    }

    func testReportSendToIsTrimmedAndChecked() throws {
        let host = FakeHost()
        let snapshot = try XCTUnwrap(reply(SettingsBridge.handle(
            ["op": "set", "key": "reportSendTo", "value": "  help@example.org "], host: host)))
        XCTAssertEqual(host.reportSendTo, "help@example.org")
        XCTAssertEqual(snapshot["reportSendTo"] as? String, "help@example.org")

        let refused = SettingsBridge.handle(
            ["op": "set", "key": "reportSendTo", "value": "Someone at the lab"], host: host)
        XCTAssertEqual(failure(refused), "“Someone at the lab” doesn't look like an email address.")
        XCTAssertEqual(host.reportSendTo, "help@example.org")

        // Clearing it is allowed: empty means the default contact.
        _ = SettingsBridge.handle(["op": "set", "key": "reportSendTo", "value": ""], host: host)
        XCTAssertEqual(host.reportSendTo, "")
        XCTAssertNotNil(failure(SettingsBridge.handle(
            ["op": "set", "key": "reportSendTo", "value": false], host: host)))
    }

    func testEmailAddressCheck() {
        XCTAssertEqual(try? SettingsBridge.emailAddress("a@b.co").get(), "a@b.co")
        XCTAssertEqual(try? SettingsBridge.emailAddress("   ").get(), "")
        for bad in ["a@b", "a b@c.d", "a@b.c, d@e.f", "@b.c", "a@@b.c"] {
            XCTAssertNil(try? SettingsBridge.emailAddress(bad).get(), bad)
        }
    }

    // MARK: App update (#6)

    func testSnapshotSaysWhetherAnAppUpdateIsWaiting() throws {
        let host = FakeHost()
        var snapshot = try XCTUnwrap(reply(SettingsBridge.handle(["op": "get"], host: host)))
        XCTAssertEqual((snapshot["appUpdate"] as? [String: Any])?["available"] as? Bool, false)

        host.found = AppUpdateWatch.Found(version: "0.6.0", releaseNotesURL: nil)
        snapshot = try XCTUnwrap(reply(SettingsBridge.handle(["op": "get"], host: host)))
        let update = try XCTUnwrap(snapshot["appUpdate"] as? [String: Any])
        XCTAssertEqual(update["available"] as? Bool, true)
        XCTAssertEqual(update["version"] as? String, "0.6.0")
    }

    func testInstallUpdateOpensSparkleAndRepliesWithASnapshot() throws {
        let host = FakeHost()
        host.found = AppUpdateWatch.Found(version: "0.6.0", releaseNotesURL: nil)
        let snapshot = try XCTUnwrap(reply(SettingsBridge.handle(["op": "installUpdate"], host: host)))
        XCTAssertEqual(host.installRequests, 1)
        XCTAssertNotNil(snapshot["appUpdate"])
    }

    // MARK: Release dates (#15)

    func testSnapshotSaysWhenTheIncludedPsyNeuViewWasReleased() throws {
        let host = FakeHost()
        var snapshot = try XCTUnwrap(reply(SettingsBridge.handle(["op": "get"], host: host)))
        XCTAssertTrue((snapshot["install"] as? [String: Any])?["includedReleasedAt"] is NSNull)

        host.install.includedReleasedAt = Date(timeIntervalSince1970: 1_792_173_776)
        snapshot = try XCTUnwrap(reply(SettingsBridge.handle(["op": "get"], host: host)))
        XCTAssertEqual((snapshot["install"] as? [String: Any])?["includedReleasedAt"] as? String,
                       "2026-10-16T18:02:56Z")
    }

    func testSnapshotDescribesTheApp() throws {
        let snapshot = try XCTUnwrap(reply(SettingsBridge.handle(["op": "get"], host: FakeHost())))
        let app = try XCTUnwrap(snapshot["app"] as? [String: Any])
        XCTAssertNotNil(app["name"] as? String)
        // The test bundle has no PNVBuildDate: null, not a made-up date.
        XCTAssertTrue(app["builtAt"] is NSNull)
    }

    func testSnapshotCarriesThePsyNeuLinkRecord() throws {
        let host = FakeHost()
        let snapshot = try XCTUnwrap(reply(SettingsBridge.handle(["op": "get"], host: host)))
        XCTAssertEqual(snapshot["pnlRecord"] as? String, "github:devel")
    }

    func testSyncPnlSourceRereadsAndRepliesWithTheNewRecord() throws {
        let host = FakeHost()
        let snapshot = try XCTUnwrap(reply(SettingsBridge.handle(["op": "syncPnlSource"], host: host)))
        XCTAssertEqual(host.pnlSyncRequests, 1)
        XCTAssertEqual(snapshot["pnlRecord"] as? String, "local:/checkout")
    }

    // MARK: Install updates automatically (#79)

    func testAutoInstallIsOffAndOfferedUntilAnswered() throws {
        let host = FakeHost()
        let snap = try XCTUnwrap(reply(SettingsBridge.handle(["op": "get"], host: host)))
        XCTAssertEqual(snap["autoInstallUpdates"] as? Bool, false)
        XCTAssertEqual(snap["autoInstallOffer"] as? Bool, true)
        XCTAssertTrue(snap["lastUpdateCheck"] is NSNull)
        XCTAssertTrue(snap["justUpdated"] is NSNull)
    }

    func testYesTurnsItOnAndIsNeverAskedAgain() throws {
        let host = FakeHost()
        let c = try XCTUnwrap(reply(SettingsBridge.handle(
            ["op": "answerAutoInstallOffer", "value": true], host: host)))
        XCTAssertEqual(c["autoInstallUpdates"] as? Bool, true)
        XCTAssertEqual(c["autoInstallOffer"] as? Bool, false)
    }

    func testNotNowLeavesItOffAndIsNeverAskedAgain() throws {
        let host = FakeHost()
        let c = try XCTUnwrap(reply(SettingsBridge.handle(
            ["op": "answerAutoInstallOffer", "value": false], host: host)))
        XCTAssertEqual(c["autoInstallUpdates"] as? Bool, false)
        XCTAssertEqual(c["autoInstallOffer"] as? Bool, false)
        XCTAssertNotNil(failure(SettingsBridge.handle(["op": "answerAutoInstallOffer"], host: host)))
    }

    func testTheSettingSetsItAndCountsAsTheAnswer() throws {
        let host = FakeHost()
        let c = try XCTUnwrap(reply(SettingsBridge.handle(
            ["op": "set", "key": "autoInstallUpdates", "value": true], host: host)))
        XCTAssertEqual(c["autoInstallUpdates"] as? Bool, true)
        XCTAssertEqual(c["autoInstallOffer"] as? Bool, false)
    }

    func testAnAppThatCantUpdateItselfHasNoSwitchAndNoOffer() throws {
        let host = FakeHost()
        host.autoInstallUpdates = nil
        let snap = try XCTUnwrap(reply(SettingsBridge.handle(["op": "get"], host: host)))
        XCTAssertNil(snap["autoInstallUpdates"])
        XCTAssertEqual(snap["autoInstallOffer"] as? Bool, false)
        XCTAssertNotNil(failure(SettingsBridge.handle(
            ["op": "set", "key": "autoInstallUpdates", "value": true], host: host)))
    }

    // MARK: Check for updates automatically (#83)

    func testCheckForUpdatesIsOnByDefaultInTheSnapshot() throws {
        let host = FakeHost()
        let snap = try XCTUnwrap(reply(SettingsBridge.handle(["op": "get"], host: host)))
        XCTAssertEqual(snap["checkForUpdates"] as? Bool, true)
    }

    func testTurningCheckForUpdatesOffAndOnAgain() throws {
        let host = FakeHost()
        var c = try XCTUnwrap(reply(SettingsBridge.handle(
            ["op": "set", "key": "checkForUpdates", "value": false], host: host)))
        XCTAssertEqual(host.checkForUpdates, false)
        XCTAssertEqual(c["checkForUpdates"] as? Bool, false)
        // Turning checks off leaves automatic install as it was.
        XCTAssertEqual(c["autoInstallUpdates"] as? Bool, false)
        c = try XCTUnwrap(reply(SettingsBridge.handle(
            ["op": "set", "key": "checkForUpdates", "value": true], host: host)))
        XCTAssertEqual(c["checkForUpdates"] as? Bool, true)
        XCTAssertNotNil(failure(SettingsBridge.handle(
            ["op": "set", "key": "checkForUpdates", "value": "yes"], host: host)))
        XCTAssertTrue(SettingsBridge.broadcastOps.contains("set"), "every window hears the change")
    }

    func testAnAppThatCantUpdateItselfHasNoCheckSwitch() throws {
        let host = FakeHost()
        host.checkForUpdates = nil
        let snap = try XCTUnwrap(reply(SettingsBridge.handle(["op": "get"], host: host)))
        XCTAssertNil(snap["checkForUpdates"])
        XCTAssertNotNil(failure(SettingsBridge.handle(
            ["op": "set", "key": "checkForUpdates", "value": true], host: host)))
    }

    func testRestartNowAndDismissingUpdatedTo() throws {
        let host = FakeHost()
        host.updatedTo = "0.6.15"
        var snap = try XCTUnwrap(reply(SettingsBridge.handle(["op": "get"], host: host)))
        XCTAssertEqual((snap["justUpdated"] as? [String: Any])?["version"] as? String, "0.6.15")
        _ = SettingsBridge.handle(["op": "installAndRelaunch"], host: host)
        XCTAssertEqual(host.relaunchRequests, 1)
        snap = try XCTUnwrap(reply(SettingsBridge.handle(["op": "dismissJustUpdated"], host: host)))
        XCTAssertTrue(snap["justUpdated"] is NSNull)
        XCTAssertTrue(SettingsBridge.broadcastOps.isSuperset(of: ["set", "answerAutoInstallOffer", "dismissJustUpdated"]))
    }

    // MARK: Actions for the page's own controls (#121)

    func testEveryActionIsAdvertisedInTheSnapshot() throws {
        let snap = try XCTUnwrap(reply(SettingsBridge.handle(["op": "get"], host: FakeHost())))
        XCTAssertEqual(snap["actions"] as? [String], SettingsBridge.Action.allCases.map(\.rawValue))
        XCTAssertEqual(Set(SettingsBridge.Action.allCases.map(\.rawValue)), [
            "checkNow", "restartPsyNeuView", "openLogs", "startReport", "runSetupWizard",
            "switchBranch", "pullCheckout", "runSelfCheck", "openAPIDocs", "copyBackendURL",
            "revealRepo", "openRepoInEditor", "copyDiagnostics",
        ])
    }

    /// An action is handed back to run after the reply, never run inside it:
    /// restarting closes the window that asked.
    func testAnActionRunsAfterTheReply() throws {
        let host = FakeHost()
        for op in ["checkNow", "restartPsyNeuView", "openLogs", "startReport", "runSetupWizard"] {
            let outcome = SettingsBridge.handle(["op": op], host: host)
            let r = try XCTUnwrap(reply(outcome), op)
            XCTAssertEqual(r["op"] as? String, op)
            XCTAssertEqual(r["started"] as? Bool, true)
            XCTAssertEqual(outcome.perform?.rawValue, op)
        }
        XCTAssertTrue(host.performed.isEmpty, "the routing runs it, after replying")
    }

    func testDeveloperActionsNeedDeveloperMode() throws {
        let host = FakeHost()
        let developer = SettingsBridge.Action.allCases.filter(\.developerOnly)
        XCTAssertEqual(developer.count, 8)
        for action in developer {
            let outcome = SettingsBridge.handle(["op": action.rawValue], host: host)
            XCTAssertEqual(failure(outcome), "pnvSettings: '\(action.rawValue)' needs developer mode")
            XCTAssertNil(outcome.perform)
        }
        host.developerMode = true
        for action in developer {
            XCTAssertEqual(SettingsBridge.handle(["op": action.rawValue], host: host).perform, action)
        }
    }

    func testAnActionThatCantRunSaysWhyAndRunsNothing() {
        let host = FakeHost()
        host.developerMode = true
        host.facts.githubConnection = false
        var outcome = SettingsBridge.handle(["op": "checkNow"], host: host)
        XCTAssertEqual(failure(outcome)?.contains("Connect to GitHub"), true)
        XCTAssertNil(outcome.perform)

        host.facts = .init(updatesEnabled: false)
        XCTAssertEqual(failure(SettingsBridge.handle(["op": "checkNow"], host: host)),
                       "This test build doesn't update itself.")

        host.facts = .init(bundled: true)
        outcome = SettingsBridge.handle(["op": "switchBranch"], host: host)
        XCTAssertEqual(failure(outcome)?.hasPrefix("PsyNeuView is included with this app"), true)

        host.facts = .init(tracksGit: false)
        XCTAssertNotNil(failure(SettingsBridge.handle(["op": "pullCheckout"], host: host)))

        host.facts = .init(backendRunning: false)
        XCTAssertNotNil(failure(SettingsBridge.handle(["op": "openAPIDocs"], host: host)))
        XCTAssertNotNil(failure(SettingsBridge.handle(["op": "copyBackendURL"], host: host)))

        host.facts = .init(hasRepo: false)
        for op in ["restartPsyNeuView", "revealRepo", "openRepoInEditor", "switchBranch", "pullCheckout"] {
            XCTAssertNotNil(failure(SettingsBridge.handle(["op": op], host: host)), op)
        }
        // These work with no checkout and no server, as their menu items do.
        for op in ["openLogs", "startReport", "runSetupWizard", "runSelfCheck", "copyDiagnostics"] {
            XCTAssertNotNil(SettingsBridge.handle(["op": op], host: host).perform, op)
        }
    }

    func testVersionReportIsTheNativeAboutText() throws {
        let host = FakeHost()
        let r = try XCTUnwrap(reply(SettingsBridge.handle(["op": "versionReport"], host: host)))
        XCTAssertEqual(r["lines"] as? [String], host.aboutLines)
        XCTAssertEqual(r["text"] as? String, host.aboutLines.joined(separator: "\n"))
        // Its parts as values, so Settings ▸ About has everything the native
        // About has: the test-build marker, other sources, the data folder.
        let details = try XCTUnwrap(r["details"] as? [String: Any])
        XCTAssertEqual(details["testBuild"] as? String, AppIdentity.test.bundleIdentifier)
        XCTAssertEqual(details["buildCommit"] as? String, "abc1234")
        XCTAssertEqual(details["otherPsyNeuLinkSources"] as? [String], ["devel", "pypi"])
        XCTAssertEqual(details["runningFrom"] as? String, "/Applications/PsyNeuView Test.app")
        XCTAssertEqual(details["dataFolder"] as? String, "~/Library/Application Support/PsyNeuView Test")
        let release = VersionReport.aboutDetails(
            identity: .release, buildCommit: "", availableSources: [], bundlePath: nil, dataFolder: "")
        XCTAssertTrue(release["testBuild"] is NSNull)
        XCTAssertTrue(release["buildCommit"] is NSNull)
        XCTAssertTrue(release["dataFolder"] is NSNull)
    }

    func testStartupTimesSummaryIsALineOrNull() throws {
        let host = FakeHost()
        var r = try XCTUnwrap(reply(SettingsBridge.handle(["op": "startupTimesSummary"], host: host)))
        XCTAssertEqual(r["summary"] as? String, "Startup: usually 6.1 s on this Mac (30 starts)")
        host.startupSummary = nil
        r = try XCTUnwrap(reply(SettingsBridge.handle(["op": "startupTimesSummary"], host: host)))
        XCTAssertTrue(r["summary"] is NSNull)
    }

    func testActionsAreNotBroadcast() {
        for action in SettingsBridge.Action.allCases {
            XCTAssertFalse(SettingsBridge.broadcastOps.contains(action.rawValue))
        }
    }

    // MARK: One home for About (#121)

    /// About PsyNeuView opens the page's Settings ▸ About whenever the server
    /// is up; the native window only when it isn't.
    func testAboutGoesToThePageWhenTheServerIsUp() {
        XCTAssertEqual(SettingsBridge.aboutRoute(serverRunning: true, hasAppWindow: true), .page)
        XCTAssertEqual(SettingsBridge.aboutRoute(serverRunning: true, hasAppWindow: false), .newWindow)
    }

    func testAboutIsNativeWhenTheServerIsDown() {
        XCTAssertEqual(SettingsBridge.aboutRoute(serverRunning: false, hasAppWindow: true), .native)
        XCTAssertEqual(SettingsBridge.aboutRoute(serverRunning: false, hasAppWindow: false), .native)
    }

    func testAboutIsDeliveredLikeSettingsAndAsksWhetherThePageTookIt() {
        XCTAssertEqual(SettingsBridge.openAboutEvent, "pnv:open-about")
        let script = SettingsBridge.openAboutScript
        XCTAssertTrue(script.hasPrefix("window.__pnvOpenAboutRequested = true;"))
        XCTAssertTrue(script.contains("\"pnv:open-about\""))
        // Evaluates to whether the page handles it, so an older page falls
        // back to the native window.
        XCTAssertTrue(script.hasSuffix("!!window.__pnvHandlesOpenAbout;"))
    }

    // MARK: Downloading an update (#130)

    func testTheSnapshotSaysWhereTheDownloadIsAndTheOpsReachTheApp() throws {
        let host = FakeHost()
        host.progress.state = .downloading
        host.progress.percent = 40
        let snapshot = try XCTUnwrap(reply(SettingsBridge.handle(["op": "get"], host: host)))
        let progress = try XCTUnwrap(snapshot["updateProgress"] as? [String: Any])
        XCTAssertEqual(progress["state"] as? String, "downloading")
        XCTAssertEqual(progress["percent"] as? Int, 40)
        XCTAssertTrue(JSONSerialization.isValidJSONObject(progress))
        for op in ["cancelUpdateRestart", "retryUpdate", "dismissUpdateFailure"] {
            XCTAssertNotNil(reply(SettingsBridge.handle(["op": op], host: host)), op)
        }
        XCTAssertEqual([host.cancelled, host.retried, host.dismissed], [1, 1, 1])
    }

    // MARK: The native menus' page commands (PsyNeuView#729)

    /// The event names the page listens for (utils/macMenuCommands.ts).
    func testPageCommandsUseThePagesEventNames() {
        let names = SettingsBridge.PageCommand.allCases.map(\.rawValue)
        XCTAssertEqual(Array(names.prefix(4)),
                       ["pnv:restart-psyneuview", "pnv:restart-engine", "pnv:open-tutorials",
                        "pnv:restart-to-update"])
        // The File, Edit, View and Tutorials menus' (#110).
        XCTAssertTrue(names.dropFirst(4).allSatisfy { $0.hasPrefix("pnv:menu-") }, "\(names)")
    }

    func testAPageCommandSetsItsFlagSendsItsEventAndAsksWhetherThePageTookIt() {
        let script = SettingsBridge.pageCommandScript(.init(command: .restartEngine))
        XCTAssertTrue(script.hasPrefix(
            "(window.__pnvMenuRequests = window.__pnvMenuRequests || {})[\"pnv:restart-engine\"] = true;"))
        XCTAssertTrue(script.contains("new CustomEvent(\"pnv:restart-engine\""))
        XCTAssertTrue(script.hasSuffix(
            "!!(window.__pnvMenuHandles || {})[\"pnv:restart-engine\"]"
                + " && !(window.__pnvMenuDeclined || {})[\"pnv:restart-engine\"];"))
    }

    /// How the page's menu items look now (#110): kept for the window that said it.
    func testMenuStateIsTakenAndAMalformedOneIsRefused() throws {
        let host = FakeHost()
        let taken = SettingsBridge.handle(
            ["op": "menuState", "state": ["items": ["pnv:menu-save": ["enabled": true]], "unsaved": "a.py"]] as [String: Any],
            host: host)
        XCTAssertEqual(taken.menuState?.items[.save]?.enabled, true)
        XCTAssertEqual(taken.menuState?.unsaved, "a.py")
        XCTAssertEqual(try taken.reply.get()["ok"] as? Bool, true)
        let refused = SettingsBridge.handle(["op": "menuState"], host: host)
        XCTAssertNil(refused.menuState)
        XCTAssertThrowsError(try refused.reply.get())
    }

    /// Page commands route like About: the page when the server is up, a new
    /// window when none is open, and the native fallback when it is down.
    func testPageCommandsRouteLikeAbout() {
        XCTAssertEqual(SettingsBridge.aboutRoute(serverRunning: true, hasAppWindow: true), .page)
        XCTAssertEqual(SettingsBridge.aboutRoute(serverRunning: true, hasAppWindow: false), .newWindow)
        XCTAssertEqual(SettingsBridge.aboutRoute(serverRunning: false, hasAppWindow: true), .native)
    }
}
