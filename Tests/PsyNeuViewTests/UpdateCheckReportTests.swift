import Foundation
import XCTest
@testable import PsyNeuView

/// Check for Updates' result goes to the page's update notice (PsyNeuView#739,
/// #120): the event and its detail, the native fallback when no page takes
/// it, errors in plain words, and which Sparkle calls answer the check the
/// person asked for.
final class UpdateCheckReportTests: XCTestCase {

    // MARK: The event

    func testTheEventName() {
        XCTAssertEqual(UpdateCheckReport.event, "pnv:app-update-check")
    }

    func testEachResultsDetail() {
        let checking = UpdateCheckReport.detail(.checking(running: "0.6.21-rc4"), running: "0.6.21-rc4")
        XCTAssertEqual(checking["state"] as? String, "checking")
        XCTAssertEqual(checking["running"] as? String, "0.6.21-rc4")
        XCTAssertNil(checking["version"])

        let upToDate = UpdateCheckReport.detail(.upToDate(running: "0.6.21-rc4"), running: "0.6.21-rc4")
        XCTAssertEqual(upToDate["state"] as? String, "upToDate")

        let found = UpdateCheckReport.detail(
            .found(version: "0.6.21-rc6", readyToInstall: true, message: nil), running: "0.6.21-rc4")
        XCTAssertEqual(found["state"] as? String, "found")
        XCTAssertEqual(found["version"] as? String, "0.6.21-rc6")
        XCTAssertEqual(found["readyToInstall"] as? Bool, true)
        XCTAssertNil(found["message"])

        let said = UpdateCheckReport.detail(
            .found(version: "0.6.21-rc5", readyToInstall: true, message: "PsyNeuView 0.6.21-rc5 is the newest version."),
            running: "0.6.21-rc4")
        XCTAssertEqual(said["message"] as? String, "PsyNeuView 0.6.21-rc5 is the newest version.")

        let failed = UpdateCheckReport.detail(.failed(message: "Offline.", opensSettings: true), running: "0.6.21")
        XCTAssertEqual(failed["state"] as? String, "error")
        XCTAssertEqual(failed["message"] as? String, "Offline.")
        XCTAssertEqual(failed["opensSettings"] as? Bool, true)
    }

    func testTheScriptKeepsTheResultSendsTheEventAndSaysWhetherThePageTookIt() {
        let js = UpdateCheckReport.script(.upToDate(running: "0.6.21-rc4"), running: "0.6.21-rc4")
        XCTAssertTrue(js.hasPrefix("window.__pnvUpdateCheck = {"), js)
        XCTAssertTrue(js.contains(#""state":"upToDate""#), js)
        XCTAssertTrue(js.contains(#"new CustomEvent("pnv:app-update-check""#), js)
        XCTAssertTrue(js.hasSuffix("!!window.__pnvHandlesUpdateCheck;"), js)
    }

    // MARK: No page: the native answer

    func testCheckingHasNoNativeAnswer() {
        XCTAssertNil(UpdateCheckReport.fallback(.checking(running: "0.6.21")))
    }

    func testTheNativeAnswers() {
        XCTAssertEqual(
            UpdateCheckReport.fallback(.upToDate(running: "0.6.21-rc4")),
            .init(title: "You're up to date", message: "PsyNeuView 0.6.21-rc4 is the newest version.", button: nil))
        XCTAssertEqual(
            UpdateCheckReport.fallback(.found(version: "0.6.21-rc6", readyToInstall: true, message: nil))?.button,
            .restart)
        XCTAssertNil(
            UpdateCheckReport.fallback(.found(version: "0.6.21-rc6", readyToInstall: false, message: nil))?.button)
        XCTAssertEqual(
            UpdateCheckReport.fallback(.found(version: "0.6.21-rc6", readyToInstall: false, message: "Said."))?.message,
            "Said.")
        XCTAssertEqual(
            UpdateCheckReport.fallback(.failed(message: "GitHub is off.", opensSettings: true))?.button, .settings)
    }

    // MARK: Errors in plain words

    private func sparkle(_ code: Int, underlying: NSError? = nil) -> NSError {
        var info: [String: Any] = [NSLocalizedDescriptionKey: "An error occurred in retrieving update information."]
        if let underlying { info[NSUnderlyingErrorKey] = underlying }
        return NSError(domain: UpdateCheckReport.sparkleErrorDomain, code: code, userInfo: info)
    }

    func testNoUpdateAndCancelAreNotFailures() {
        XCTAssertTrue(UpdateCheckReport.isQuiet(sparkle(1001)))
        XCTAssertTrue(UpdateCheckReport.isQuiet(sparkle(4007)))
        XCTAssertFalse(UpdateCheckReport.isQuiet(sparkle(1002)))
    }

    func testOfflineIsSaidAsOfflineEvenWhenSparkleWrapsIt() {
        let offline = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
        XCTAssertTrue(UpdateCheckReport.plainMessage(sparkle(1002, underlying: offline)).contains("internet connection"))
        let timedOut = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
        XCTAssertTrue(UpdateCheckReport.plainMessage(timedOut).contains("internet connection"))
    }

    func testEachKindOfErrorInPlainWords() {
        XCTAssertTrue(UpdateCheckReport.plainMessage(sparkle(1002)).contains("couldn't read the update list"))
        XCTAssertTrue(UpdateCheckReport.plainMessage(sparkle(1003)).contains("Move it to Applications"))
        XCTAssertTrue(UpdateCheckReport.plainMessage(sparkle(2001)).contains("didn't download"))
        XCTAssertTrue(UpdateCheckReport.plainMessage(sparkle(3001)).contains("safety check"))
        XCTAssertTrue(UpdateCheckReport.plainMessage(sparkle(9999)).contains("didn't finish"))
        XCTAssertTrue(UpdateCheckReport.plainMessage(NSError(domain: "Other", code: 1)).contains("didn't finish"))
        // Sparkle's own words name its internals; ours never do.
        for code in [1000, 1002, 1003, 2001, 3001, 4005, 9999] {
            let text = UpdateCheckReport.plainMessage(sparkle(code)).lowercased()
            XCTAssertFalse(text.contains("appcast"), text)
            XCTAssertFalse(text.contains("sparkle"), text)
        }
    }

    // MARK: Which Sparkle calls answer the check

    @MainActor
    private func reporter() -> (UpdateCheckReporter, () -> [UpdateCheckReport.Result]) {
        var sent: [UpdateCheckReport.Result] = []
        let r = UpdateCheckReporter { sent.append($0) }
        return (r, { sent })
    }

    private let rc6 = AppUpdateWatch.Found(version: "0.6.21-rc6", releaseNotesURL: nil)

    @MainActor
    func testNothingNewerSaysUpToDateOnce() {
        let (r, sent) = reporter()
        r.started()
        r.heard(found: nil, running: "0.6.21-rc4", downloads: false)
        r.heard(found: nil, running: "0.6.21-rc4", downloads: false)
        XCTAssertEqual(sent(), [.upToDate(running: "0.6.21-rc4")])
    }

    @MainActor
    func testAFoundUpdateThatDownloadsSaysFoundThenRestartToUpdate() {
        let (r, sent) = reporter()
        r.started()
        r.heard(found: rc6, running: "0.6.21-rc4", downloads: true)
        r.heardReady(version: "0.6.21-rc6")
        XCTAssertEqual(sent(), [
            .found(version: "0.6.21-rc6", readyToInstall: false, message: nil),
            .found(version: "0.6.21-rc6", readyToInstall: true, message: nil),
        ])
    }

    @MainActor
    func testWithAutomaticInstallOffAFoundUpdateIsTheAnswer() {
        let (r, sent) = reporter()
        r.started()
        r.heard(found: rc6, running: "0.6.21-rc4", downloads: false)
        r.heardReady(version: "0.6.21-rc6")
        XCTAssertEqual(sent(), [.found(version: "0.6.21-rc6", readyToInstall: false, message: nil)])
    }

    @MainActor
    func testTheAppsOwnChecksReportNothing() {
        let (r, sent) = reporter()
        r.heard(found: rc6, running: "0.6.21-rc4", downloads: true)
        r.heardReady(version: "0.6.21-rc6")
        r.heard(error: sparkle(1002))
        XCTAssertEqual(sent(), [])
    }

    @MainActor
    func testAnErrorSaysWhatWentWrongButNoUpdateDoesNot() {
        let (r, sent) = reporter()
        r.started()
        r.heard(error: sparkle(1001))
        XCTAssertEqual(sent(), [])
        r.heard(error: sparkle(1002))
        XCTAssertEqual(sent().count, 1)
        guard case .failed(let message, false) = sent()[0] else { return XCTFail("\(sent())") }
        XCTAssertTrue(message.contains("update list"))
    }

    @MainActor
    func testADownloadAlreadyUnderWayReportsItsReady() {
        let (r, sent) = reporter()
        r.waitForDownload(of: "0.6.21-rc6")
        r.heard(found: rc6, running: "0.6.21-rc4", downloads: true)  // not this check's finding
        r.heardReady(version: "0.6.21-rc6")
        XCTAssertEqual(sent(), [.found(version: "0.6.21-rc6", readyToInstall: true, message: nil)])
    }

    // MARK: The routing (a text check over the sources, like MenuParityTests)

    private func source(_ path: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(path)
        return try String(contentsOf: url, encoding: .utf8)
    }

    private func body(of function: String, in text: String) throws -> String {
        let start = try XCTUnwrap(text.range(of: function), "missing \(function)")
        let rest = text[start.upperBound...]
        let end = rest.range(of: "\n    }\n")?.lowerBound ?? rest.endIndex
        return String(rest[..<end])
    }

    func testCheckForAppUpdatesAsksThePageFirstAndFallsBackToTheNativeCheck() throws {
        let app = try source("Sources/PsyNeuView/AppDelegate.swift")
        let entry = try body(of: "@objc func checkForAppUpdates() {", in: app)
        XCTAssertTrue(entry.contains("deliverCheckResult(.checking(running: running), fallback: false)"), entry)
        XCTAssertTrue(entry.contains("if handled { self.checkForAppUpdatesForPage() } else { self.checkForAppUpdatesNatively() }"), entry)

        // Native: Sparkle's window, or the alert while an update waits (#122).
        let native = try body(of: "private func checkForAppUpdatesNatively() {", in: app)
        XCTAssertTrue(native.contains("sparkleUpdater.checkForUpdates(nil)"), native)
        XCTAssertTrue(native.contains("self?.showUpdateAnswer(answer)"), native)

        // With the page: no Sparkle window and no alert; the result goes to the page.
        let page = try body(of: "private func checkForAppUpdatesForPage() {", in: app)
        XCTAssertFalse(page.contains("sparkleUpdater.checkForUpdates("), page)
        XCTAssertFalse(page.contains("showUpdateAnswer"), page)
        XCTAssertFalse(page.contains("NSAlert"), page)
        XCTAssertTrue(page.contains("runUpdateCheck(reason: \"Check for App Updates\", askedByPerson: true)"), page)
        XCTAssertTrue(page.contains("deliverCheckResult(.found("), page)
    }

    func testAResultNoPageTakesShowsNatively() throws {
        let app = try source("Sources/PsyNeuView/AppDelegate.swift")
        let deliver = try body(of: "private func deliverCheckResult(", in: app)
        XCTAssertTrue(deliver.contains("if !handled, fallback { self?.showCheckResultNatively(result) }"), deliver)
        XCTAssertTrue(deliver.contains("guard serverUp, let window else { return finish(false) }"), deliver)
        XCTAssertTrue(deliver.contains("UpdateCheckReport.pageAnswerTimeout"), deliver)
    }

    func testAWindowWhosePageIsntLoadedSaysItDidntTakeIt() throws {
        let view = try source("Sources/PsyNeuView/Views/AppWindowView.swift")
        let observe = try body(of: "func observeUpdateCheck() {", in: view)
        XCTAssertTrue(observe.contains("guard self.pageLoaded, !view.isLoading else { return done(false) }"), observe)
        XCTAssertTrue(observe.contains("done((handled as? Bool) == true)"), observe)
        XCTAssertTrue(view.contains("context.coordinator.observeUpdateCheck()"))
    }
}
