import XCTest
@testable import PsyNeuView

/// A downloaded update waiting to install on quit, and a newer one replacing
/// it (#120). Every effect is a fake: these tests never reach Sparkle, its
/// installer, launchd, the network or the user's defaults.
@MainActor
final class StagedUpdateTests: XCTestCase {

    // MARK: A fake world

    /// Records what the controller asks for; the test answers by hand.
    final class World {
        var feedRequests: [(timeout: TimeInterval, done: @MainActor (Data?) -> Void)] = []
        var withdrawRequests: [(timeout: TimeInterval, done: @MainActor (Bool, String) -> Void)] = []
        var timers: [(delay: TimeInterval, block: @MainActor () -> Void)] = []
        var checks: [String] = []
        var logs: [String] = []
        var sessionInProgress = true
        var downloads = true
        var channels: Set<String> = ["candidates"]

        func effects() -> StagedUpdateController.Effects {
            StagedUpdateController.Effects(
                fetchFeed: { [unowned self] t, done in self.feedRequests.append((t, done)) },
                withdraw: { [unowned self] t, done in self.withdrawRequests.append((t, done)) },
                downloadsReplacement: { [unowned self] in self.downloads },
                sessionInProgress: { [unowned self] in self.sessionInProgress },
                startCheck: { [unowned self] reason in self.checks.append(reason) },
                after: { [unowned self] d, block in self.timers.append((d, block)) },
                allowedChannels: { [unowned self] in self.channels },
                log: { [unowned self] line in self.logs.append(line) },
                systemVersion: OperatingSystemVersion(majorVersion: 14, minorVersion: 5, patchVersion: 0))
        }

        /// Fire the timers due so far (in order), as the run loop would.
        @MainActor func fireTimers() {
            let due = timers
            timers.removeAll()
            for t in due { t.block() }
        }
    }

    static func feed(_ items: [(String, String?)]) -> Data {
        let body = items.map { v, channel in
            """
            <item>
              <title>Version \(v)</title>
              \(channel.map { "<sparkle:channel>\($0)</sparkle:channel>" } ?? "")
              <sparkle:version>\(AppUpdateWatch.sparkleVersion(v))</sparkle:version>
              <sparkle:shortVersionString>\(v)</sparkle:shortVersionString>
              <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>
              <sparkle:releaseNotesLink>https://example.org/notes/\(v)</sparkle:releaseNotesLink>
              <enclosure url="https://example.org/PsyNeuView-\(v).dmg" sparkle:edSignature="x" />
            </item>
            """
        }.joined(separator: "\n")
        return Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
          <channel><title>PsyNeuView</title>
          \(body)
          </channel>
        </rss>
        """.utf8)
    }

    private func found(_ v: String) -> AppUpdateWatch.Found {
        AppUpdateWatch.Found(version: v, releaseNotesURL: nil, isCandidate: v.contains("rc"))
    }

    /// A controller whose onChange keeps an `AppSettingsHost`-like record:
    /// the update the page names, and the handler Restart to update calls.
    private final class PageRecord {
        var found: AppUpdateWatch.Found?
        var ready = false
    }

    private func make(_ world: World, running: String = "0.6.21-rc1") -> (StagedUpdateController, PageRecord) {
        let c = StagedUpdateController(running: running, effects: world.effects())
        let page = PageRecord()
        c.onChange = { found, ready in page.found = found; page.ready = ready }
        return (c, page)
    }

    // MARK: A: a newer version replaces the waiting one

    func testANewerVersionReplacesTheWaitingOneAndIsTheOneInstalled() throws {
        let world = World()
        let (c, page) = make(world)
        var installed: [String] = []
        c.didStage(found("0.6.21-rc2")) { installed.append("0.6.21-rc2") }
        XCTAssertTrue(c.hasStaged)
        XCTAssertEqual(page.found?.version, "0.6.21-rc2")
        XCTAssertTrue(page.ready)

        // rc3 comes out; the hourly check reads the feed.
        c.checkWhileStaged(reason: "hourly check")
        XCTAssertEqual(world.feedRequests.count, 1)
        world.feedRequests[0].done(Self.feed([("0.6.21-rc3", "candidates"), ("0.6.21-rc2", "candidates"), ("0.6.20", nil)]))

        // The waiting rc2 is withdrawn...
        XCTAssertEqual(world.withdrawRequests.count, 1)
        world.withdrawRequests[0].done(true, "")
        XCTAssertFalse(c.hasStaged)
        XCTAssertEqual(c.replacing, "0.6.21-rc3")
        // ...the page names rc3, not yet downloaded...
        XCTAssertEqual(page.found?.version, "0.6.21-rc3")
        XCTAssertFalse(page.ready)
        XCTAssertEqual(page.found?.releaseNotesURL, "https://example.org/notes/0.6.21-rc3")
        // ...and once Sparkle lets go of rc2, a normal check gets rc3.
        XCTAssertTrue(world.checks.isEmpty)
        world.fireTimers()
        world.sessionInProgress = false
        world.fireTimers()
        XCTAssertEqual(world.checks, ["getting 0.6.21-rc3 in place of 0.6.21-rc2"])

        // Sparkle downloads rc3: that is what Restart to update installs.
        c.didStage(found("0.6.21-rc3")) { installed.append("0.6.21-rc3") }
        XCTAssertEqual(page.found?.version, "0.6.21-rc3")
        XCTAssertTrue(page.ready)
        XCTAssertNil(c.replacing)
        XCTAssertTrue(c.installNow())
        XCTAssertEqual(installed, ["0.6.21-rc3"])
        XCTAssertTrue(world.logs.contains {
            $0.contains("found 0.6.21-rc3: replacing 0.6.21-rc2 with 0.6.21-rc3.")
        }, "\(world.logs)")
    }

    func testTheWaitingUpdateIsKeptWhenItIsTheNewest() {
        let world = World()
        let (c, page) = make(world)
        c.didStage(found("0.6.21-rc3")) {}
        c.checkWhileStaged(reason: "hourly check")
        world.feedRequests[0].done(Self.feed([("0.6.21-rc3", "candidates"), ("0.6.20", nil)]))
        XCTAssertTrue(world.withdrawRequests.isEmpty)
        XCTAssertTrue(c.hasStaged)
        XCTAssertTrue(page.ready)
        XCTAssertEqual(world.logs.last,
            "App update check (hourly check): running 0.6.21-rc1, waiting 0.6.21-rc3, found 0.6.21-rc3: kept 0.6.21-rc3, the newest.")
    }

    func testAnUnreadableFeedKeepsTheWaitingUpdate() {
        let world = World()
        let (c, _) = make(world)
        c.didStage(found("0.6.21-rc2")) {}
        c.checkWhileStaged(reason: "hourly check")
        world.feedRequests[0].done(nil)
        XCTAssertTrue(world.withdrawRequests.isEmpty)
        XCTAssertTrue(c.hasStaged)
        XCTAssertTrue(world.logs.last?.contains("couldn't read the list of updates, kept 0.6.21-rc2") ?? false)
    }

    func testIfTheWaitingUpdateCantBeWithdrawnItStaysAndSaysSo() {
        let world = World()
        let (c, page) = make(world)
        var installed = 0
        c.didStage(found("0.6.21-rc2")) { installed += 1 }
        c.checkWhileStaged(reason: "hourly check")
        world.feedRequests[0].done(Self.feed([("0.6.21-rc3", "candidates")]))
        world.withdrawRequests[0].done(false, "the app couldn't remove the waiting update")
        XCTAssertTrue(c.hasStaged)
        XCTAssertNil(c.replacing)
        XCTAssertEqual(page.found?.version, "0.6.21-rc2")
        XCTAssertTrue(page.ready)
        XCTAssertTrue(world.logs.last?.contains(
            "kept 0.6.21-rc2 (the app couldn't remove the waiting update), so it installs when you quit") ?? false)
        // Restart to update still installs what is there.
        XCTAssertTrue(c.installNow())
        XCTAssertEqual(installed, 1)
    }

    /// If Sparkle comes back with the same older update, the two never take
    /// turns: a newer version is tried once a session.
    func testANewerVersionIsTriedOnce() {
        let world = World()
        let (c, _) = make(world)
        world.sessionInProgress = false
        c.didStage(found("0.6.21-rc2")) {}
        c.checkWhileStaged(reason: "hourly check")
        world.feedRequests[0].done(Self.feed([("0.6.21-rc3", "candidates")]))
        world.withdrawRequests[0].done(true, "")
        XCTAssertEqual(world.checks.count, 1)
        // Sparkle staged rc2 again (it didn't see rc3 yet).
        c.didStage(found("0.6.21-rc2")) {}
        c.checkWhileStaged(reason: "hourly check")
        world.feedRequests[1].done(Self.feed([("0.6.21-rc3", "candidates")]))
        XCTAssertEqual(world.withdrawRequests.count, 1)
        XCTAssertTrue(c.hasStaged)
    }

    func testACandidateIsNotChosenForSomeoneWhoDidntAskForCandidates() {
        let world = World()
        world.channels = []
        let (c, _) = make(world, running: "0.6.19")
        c.didStage(found("0.6.20")) {}
        c.checkWhileStaged(reason: "hourly check")
        world.feedRequests[0].done(Self.feed([("0.6.21-rc1", "candidates"), ("0.6.20", nil)]))
        XCTAssertTrue(world.withdrawRequests.isEmpty)
        XCTAssertTrue(c.hasStaged)
    }

    func testSparkleStillBusyAfterTheLimitLeavesItToTheNextCheck() {
        let world = World()
        let (c, _) = make(world)
        c.didStage(found("0.6.21-rc2")) {}
        c.checkWhileStaged(reason: "hourly check")
        world.feedRequests[0].done(Self.feed([("0.6.21-rc3", "candidates")]))
        world.withdrawRequests[0].done(true, "")
        // Sparkle never lets go: polls stop at the limit, with no check.
        for _ in 0..<100 { world.fireTimers() }
        XCTAssertTrue(world.timers.isEmpty)
        XCTAssertTrue(world.checks.isEmpty)
        XCTAssertNil(c.replacing)
        XCTAssertTrue(world.logs.last?.contains("the next check downloads the newest") ?? false)
    }

    // MARK: B: before quitting

    func testBeforeQuittingANewerVersionMeansTheOlderOneIsNotInstalled() {
        let world = World()
        let (c, _) = make(world)
        c.didStage(found("0.6.21-rc2")) {}
        var quit = 0
        c.checkBeforeQuit(enabled: true) { quit += 1 }
        XCTAssertEqual(world.feedRequests.first?.timeout, StagedUpdate.preQuitFeedTimeout)
        world.feedRequests[0].done(Self.feed([("0.6.21-rc3", "candidates")]))
        XCTAssertEqual(world.withdrawRequests.count, 1)
        XCTAssertLessThanOrEqual(
            StagedUpdate.preQuitFeedTimeout + world.withdrawRequests[0].timeout, StagedUpdate.preQuitBudget)
        // The time limit passes while withdrawing: withdrawing ends it, not the timer.
        world.fireTimers()
        XCTAssertEqual(quit, 0)
        world.withdrawRequests[0].done(true, "")
        XCTAssertEqual(quit, 1)
        XCTAssertFalse(c.hasStaged)
        XCTAssertTrue(world.logs.last?.contains("0.6.21-rc3 is newer, so 0.6.21-rc2 won't install") ?? false)
    }

    func testBeforeQuittingTheNewestWaitingUpdateInstalls() {
        let world = World()
        let (c, _) = make(world)
        c.didStage(found("0.6.21-rc3")) {}
        var quit = 0
        c.checkBeforeQuit(enabled: true) { quit += 1 }
        world.feedRequests[0].done(Self.feed([("0.6.21-rc3", "candidates")]))
        XCTAssertEqual(quit, 1)
        XCTAssertTrue(world.withdrawRequests.isEmpty)
        XCTAssertTrue(c.hasStaged)
    }

    func testBeforeQuittingASlowFeedNeverHoldsTheQuitUp() {
        let world = World()
        let (c, _) = make(world)
        c.didStage(found("0.6.21-rc2")) {}
        var quit = 0
        c.checkBeforeQuit(enabled: true) { quit += 1 }
        XCTAssertEqual(world.timers.map { $0.delay }, [StagedUpdate.preQuitBudget])
        XCTAssertLessThanOrEqual(StagedUpdate.preQuitBudget, 3)
        world.fireTimers()
        XCTAssertEqual(quit, 1)
        // The feed answers after the quit went ahead: nothing is withdrawn,
        // since the installer may be starting.
        world.feedRequests[0].done(Self.feed([("0.6.21-rc3", "candidates")]))
        XCTAssertEqual(quit, 1)
        XCTAssertTrue(world.withdrawRequests.isEmpty)
    }

    func testQuittingWithNothingWaitingOrAfterRestartToUpdateDoesNotCheck() {
        let world = World()
        let (c, _) = make(world)
        var quit = 0
        c.checkBeforeQuit(enabled: true) { quit += 1 }
        XCTAssertEqual(quit, 1)
        c.didStage(found("0.6.21-rc2")) {}
        c.installNow()
        c.checkBeforeQuit(enabled: true) { quit += 1 }
        XCTAssertEqual(quit, 2)
        c.checkBeforeQuit(enabled: false) { quit += 1 }
        XCTAssertEqual(quit, 3)
        XCTAssertTrue(world.feedRequests.isEmpty)
    }

    /// The installer starts when the app quits, so a quit or a Restart that
    /// comes while it is being removed waits for that to finish.
    func testAQuitOrRestartDuringAWithdrawWaitsForIt() {
        let world = World()
        let (c, _) = make(world)
        var installed = 0
        c.didStage(found("0.6.21-rc2")) { installed += 1 }
        c.checkWhileStaged(reason: "hourly check")
        world.feedRequests[0].done(Self.feed([("0.6.21-rc3", "candidates")]))
        XCTAssertTrue(c.withdrawing)
        XCTAssertLessThanOrEqual(world.withdrawRequests[0].timeout, StagedUpdate.preQuitBudget)
        XCTAssertFalse(c.hasStaged)
        XCTAssertFalse(c.installNow(), "waits for the removal")
        XCTAssertEqual(installed, 0)
        var quit = 0
        c.checkBeforeQuit(enabled: true) { quit += 1 }
        XCTAssertEqual(quit, 0)
        world.withdrawRequests[0].done(true, "")
        XCTAssertEqual(quit, 1)
        XCTAssertFalse(c.withdrawing)
        // Removed: the queued Restart has nothing older to install.
        XCTAssertEqual(installed, 0)
        // Quitting: no check is started for the newer version.
        world.sessionInProgress = false
        world.fireTimers()
        XCTAssertTrue(world.checks.isEmpty)
    }

    /// A session that only found the update already waiting (the app was
    /// reopened) isn't ended by removing the installer: the app ends it (#130).
    func testReplacingAResumedUpdateEndsItsSession() {
        let world = World()
        let (c, _) = make(world)
        var released = 0
        c.didStage(found("0.6.21-rc2"), install: {}, release: { released += 1 })
        c.checkWhileStaged(reason: "hourly check")
        world.feedRequests[0].done(Self.feed([("0.6.21-rc3", "candidates")]))
        XCTAssertEqual(released, 0)
        world.withdrawRequests[0].done(true, "")
        XCTAssertEqual(released, 1)
    }

    /// Its installer stopped by itself: no longer offered. Not so while the
    /// app is removing it for a newer one.
    func testAWaitingUpdateWhoseInstallerStoppedIsNoLongerOffered() {
        let world = World()
        let (c, page) = make(world)
        XCTAssertFalse(c.lost())
        c.didStage(found("0.6.21-rc2")) {}
        XCTAssertTrue(c.lost())
        XCTAssertFalse(page.ready)
        XCTAssertFalse(c.hasStaged)
        c.didStage(found("0.6.21-rc2")) {}
        c.checkWhileStaged(reason: "hourly check")
        world.feedRequests[0].done(Self.feed([("0.6.21-rc3", "candidates")]))
        XCTAssertFalse(c.lost())
    }

    /// When the older update can't be removed, the app hears that it is still
    /// ready, so a restart asked for meanwhile goes ahead (#130).
    func testAFailedRemovalSaysTheUpdateIsStillReady() {
        let world = World()
        let (c, page) = make(world)
        c.didStage(found("0.6.21-rc2")) {}
        c.checkWhileStaged(reason: "hourly check")
        world.feedRequests[0].done(Self.feed([("0.6.21-rc3", "candidates")]))
        page.ready = false
        world.withdrawRequests[0].done(false, "why")
        XCTAssertTrue(page.ready)
        XCTAssertTrue(c.hasStaged)
    }

    /// If the removal fails, a Restart chosen meanwhile installs as asked.
    func testARestartChosenDuringAFailedWithdrawStillInstalls() {
        let world = World()
        let (c, _) = make(world)
        var installed = 0
        c.didStage(found("0.6.21-rc2")) { installed += 1 }
        c.checkWhileStaged(reason: "hourly check")
        world.feedRequests[0].done(Self.feed([("0.6.21-rc3", "candidates")]))
        XCTAssertFalse(c.installNow())
        world.withdrawRequests[0].done(false, "the app couldn't remove the waiting update")
        XCTAssertEqual(installed, 1)
        XCTAssertTrue(c.installRequested)
    }

    /// A normal check that finds a newer version after quitting began starts
    /// no removal: the quit goes ahead with the waiting update.
    func testANormalCheckAnsweringDuringAQuitRemovesNothing() {
        let world = World()
        let (c, _) = make(world)
        c.didStage(found("0.6.21-rc2")) {}
        c.checkWhileStaged(reason: "hourly check")
        var quit = 0
        c.checkBeforeQuit(enabled: true) { quit += 1 }
        XCTAssertEqual(world.feedRequests.count, 2)
        world.feedRequests[0].done(Self.feed([("0.6.21-rc3", "candidates")]))
        XCTAssertTrue(world.withdrawRequests.isEmpty)
        world.feedRequests[1].done(Self.feed([("0.6.21-rc2", "candidates")]))
        XCTAssertEqual(quit, 1)
        XCTAssertTrue(world.withdrawRequests.isEmpty)
    }

    /// Restart chosen while the quit check reads the list: that install is
    /// never undone.
    func testRestartDuringTheQuitCheckIsNeverUndone() {
        let world = World()
        let (c, _) = make(world)
        var installed = 0
        c.didStage(found("0.6.21-rc2")) { installed += 1 }
        var quit = 0
        c.checkBeforeQuit(enabled: true) { quit += 1 }
        XCTAssertTrue(c.installNow())
        world.feedRequests[0].done(Self.feed([("0.6.21-rc3", "candidates")]))
        XCTAssertTrue(world.withdrawRequests.isEmpty)
        XCTAssertEqual(installed, 1)
        XCTAssertEqual(quit, 1)
    }

    /// With automatic install off nothing would download the newer version,
    /// so the waiting one is kept rather than leaving nothing.
    func testWithAutomaticInstallOffTheWaitingUpdateIsKept() {
        let world = World()
        world.downloads = false
        let (c, _) = make(world)
        c.didStage(found("0.6.21-rc2")) {}
        c.checkWhileStaged(reason: "hourly check")
        world.feedRequests[0].done(Self.feed([("0.6.21-rc3", "candidates")]))
        XCTAssertTrue(world.withdrawRequests.isEmpty)
        XCTAssertTrue(c.hasStaged)
        XCTAssertTrue(world.logs.last?.contains("installing updates automatically is off") ?? false)
        var quit = 0
        c.checkBeforeQuit(enabled: true) { quit += 1 }
        world.feedRequests[1].done(Self.feed([("0.6.21-rc3", "candidates")]))
        XCTAssertTrue(world.withdrawRequests.isEmpty)
        XCTAssertEqual(quit, 1)
    }

    /// Check for App Updates… says what it found.
    func testACheckThePersonAskedForSaysWhatItFound() {
        let world = World()
        let (c, _) = make(world)
        c.didStage(found("0.6.21-rc3")) {}
        var answers: [StagedUpdateController.Answer] = []
        c.checkWhileStaged(reason: "Check for App Updates") { answers.append($0) }
        world.feedRequests[0].done(Self.feed([("0.6.21-rc3", "candidates")]))
        XCTAssertEqual(answers.last, .init(
            message: "PsyNeuView 0.6.21-rc3 is the newest version. It's downloaded and installs when you quit.",
            offersRestart: true))
        c.checkWhileStaged(reason: "Check for App Updates") { answers.append($0) }
        world.feedRequests[1].done(nil)
        XCTAssertEqual(answers.last?.offersRestart, true)
        XCTAssertTrue(answers.last?.message.hasPrefix("PsyNeuView couldn't reach the update list just now.") ?? false)
        c.checkWhileStaged(reason: "Check for App Updates") { answers.append($0) }
        world.feedRequests[2].done(Self.feed([("0.6.21", nil)]))
        XCTAssertEqual(answers.last?.offersRestart, false)
        XCTAssertTrue(answers.last?.message.hasPrefix("PsyNeuView 0.6.21 is out. It's downloading") ?? false)
    }

    // MARK: D: Restart to update

    func testRestartToUpdateInstallsTheWaitingVersionOnlyWhenAsked() {
        let world = World()
        let (c, _) = make(world)
        XCTAssertFalse(c.installNow(), "nothing waiting, nothing to install")
        var installed = 0
        c.didStage(found("0.6.21-rc3")) { installed += 1 }
        XCTAssertEqual(installed, 0, "downloading never restarts on its own")
        XCTAssertTrue(c.installNow())
        XCTAssertEqual(installed, 1)
        XCTAssertTrue(c.installRequested)
        // Once restarting, nothing reads the feed or withdraws the update.
        c.checkWhileStaged(reason: "hourly check")
        XCTAssertTrue(world.feedRequests.isEmpty)
    }

    func testTheMenuOffersRestartToUpdateOnlyWhileAnUpdateWaits() {
        XCTAssertEqual(UpdateMenuTitles.restartToUpdate(staged: "0.6.21-rc3"), "Restart to update to 0.6.21-rc3")
        XCTAssertNil(UpdateMenuTitles.restartToUpdate(staged: nil))
        XCTAssertNil(UpdateMenuTitles.restartToUpdate(staged: " "))
    }

    func testTheBridgeSaysTheNewerVersionIsReady() {
        let world = World()
        let (c, page) = make(world)
        c.didStage(found("0.6.21-rc3")) {}
        let value = AppUpdateWatch.bridgeValue(running: c.running, found: page.found, ready: page.ready)
        XCTAssertEqual(value["version"] as? String, "0.6.21-rc3")
        XCTAssertEqual(value["readyToInstall"] as? Bool, true)
    }

    // MARK: C: the feed address and the second launch check

    func testTheFeedAddressGetsACacheBuster() {
        let now = Date(timeIntervalSince1970: 1_765_472_629)
        XCTAssertEqual(
            StagedUpdate.cacheBustedFeedURL("https://example.org/appcast.xml", now: now),
            "https://example.org/appcast.xml?t=1765472629")
        XCTAssertEqual(
            StagedUpdate.cacheBustedFeedURL("https://example.org/appcast.xml?x=1", now: now),
            "https://example.org/appcast.xml?x=1&t=1765472629")
        XCTAssertEqual(
            AppUpdateWatch.feedURLString(info: ["SUFeedURL": "https://example.org/appcast.xml"], now: now),
            "https://example.org/appcast.xml?t=1765472629")
        // The test app has no feed: Sparkle's own default (none).
        XCTAssertNil(AppUpdateWatch.feedURLString(info: [:], now: now))
        XCTAssertNil(AppUpdateWatch.feedURLString(info: nil, now: now))
    }

    func testThereIsASecondLaunchCheckAboutThreeMinutesIn() {
        let delays = AppUpdateWatch.launchChecks.map { $0.delay }
        XCTAssertEqual(delays.count, 2)
        XCTAssertEqual(delays.first, AppUpdateWatch.launchCheckDelay)
        XCTAssertEqual(AppUpdateWatch.launchChecks[1].reason, "second launch check")
        XCTAssertGreaterThanOrEqual(delays[1], 120)
        XCTAssertLessThanOrEqual(delays[1], 300)
    }

    // MARK: Reading the feed

    func testTheFeedIsReadAndTheNewestAllowedItemChosen() {
        let items = StagedUpdate.parseFeed(Self.feed([
            ("0.6.21-rc3", "candidates"), ("0.6.21-rc2", "candidates"), ("0.6.20", nil), ("0.6.20-rc3", "candidates"),
        ]))
        XCTAssertEqual(items.map(\.version), ["0.6.21-rc3", "0.6.21-rc2", "0.6.20", "0.6.20-rc3"])
        XCTAssertEqual(items[0].channel, "candidates")
        XCTAssertNil(items[2].channel)
        let macOS14 = OperatingSystemVersion(majorVersion: 14, minorVersion: 0, patchVersion: 0)
        XCTAssertEqual(StagedUpdate.newest(in: items, allowedChannels: ["candidates"], systemVersion: macOS14)?.version, "0.6.21-rc3")
        XCTAssertEqual(StagedUpdate.newest(in: items, allowedChannels: [], systemVersion: macOS14)?.version, "0.6.20")
        // Too old a macOS: nothing.
        let macOS13 = OperatingSystemVersion(majorVersion: 13, minorVersion: 6, patchVersion: 0)
        XCTAssertNil(StagedUpdate.newest(in: items, allowedChannels: ["candidates"], systemVersion: macOS13))
        XCTAssertTrue(StagedUpdate.parseFeed(Data("not xml".utf8)).isEmpty)
    }

    func testDecisionsFollowSparklesVersionOrder() {
        XCTAssertEqual(StagedUpdate.decide(staged: "0.6.21-rc2", readable: true, newest: "0.6.21-rc3", alreadyTried: []),
                       .replace(newer: "0.6.21-rc3"))
        XCTAssertEqual(StagedUpdate.decide(staged: "0.6.21-rc9", readable: true, newest: "0.6.21-rc10", alreadyTried: []),
                       .replace(newer: "0.6.21-rc10"))
        XCTAssertEqual(StagedUpdate.decide(staged: "0.6.21-rc3", readable: true, newest: "0.6.21", alreadyTried: []),
                       .replace(newer: "0.6.21"))
        XCTAssertEqual(StagedUpdate.decide(staged: "0.6.21", readable: true, newest: "0.6.21-rc3", alreadyTried: []), .keep)
        XCTAssertEqual(StagedUpdate.decide(staged: "0.6.21-rc3", readable: true, newest: "0.6.21-rc3", alreadyTried: []), .keep)
        XCTAssertEqual(StagedUpdate.decide(staged: "0.6.21-rc3", readable: true, newest: nil, alreadyTried: []), .keep)
        XCTAssertEqual(StagedUpdate.decide(staged: "0.6.21-rc3", readable: false, newest: nil, alreadyTried: []), .unreadable)
        XCTAssertEqual(StagedUpdate.decide(staged: "0.6.21-rc2", readable: true, newest: "0.6.21-rc3", alreadyTried: ["0.6.21-rc3"]),
                       .alreadyTried(newer: "0.6.21-rc3"))
    }

    func testSparklesInstallerJobLabel() {
        XCTAssertEqual(StagedUpdate.installerJobLabel(bundleIdentifier: "com.psyneuview.macapp"),
                       "com.psyneuview.macapp-sparkle-updater")
    }

    // MARK: E: log lines

    func testEachCheckLogsRunningWaitingFoundAndWhatWasDone() {
        XCTAssertEqual(
            StagedUpdate.logLine(reason: "launch check", running: "0.6.20", staged: nil, found: nil, action: .checking),
            "App update check (launch check): running 0.6.20, waiting none: checking.")
        XCTAssertEqual(
            StagedUpdate.logLine(reason: "launch check", running: "0.6.20", staged: nil, found: nil, action: .none),
            "App update check (launch check): running 0.6.20, waiting none: nothing newer.")
        XCTAssertEqual(
            StagedUpdate.logLine(reason: "launch check", running: "0.6.20", staged: nil, found: "0.6.21", action: .available),
            "App update check (launch check): running 0.6.20, waiting none, found 0.6.21: 0.6.21 is available.")
        XCTAssertEqual(
            StagedUpdate.logLine(reason: "download finished", running: "0.6.20", staged: "0.6.21", found: "0.6.21", action: .staged),
            "App update check (download finished): running 0.6.20, waiting 0.6.21, found 0.6.21: 0.6.21 is downloaded and installs when you quit.")
        XCTAssertEqual(
            StagedUpdate.logLine(reason: "hourly check", running: "0.6.21-rc1", staged: "0.6.21-rc2", found: "0.6.21-rc3", action: .replaced),
            "App update check (hourly check): running 0.6.21-rc1, waiting 0.6.21-rc2, found 0.6.21-rc3: replacing 0.6.21-rc2 with 0.6.21-rc3.")
        XCTAssertEqual(
            StagedUpdate.logLine(reason: "hourly check", running: "0.6.20", staged: nil, found: nil,
                                 action: .skipped("a check or download is already running")),
            "App update check (hourly check): running 0.6.20, waiting none: skipped, a check or download is already running.")
    }

    func testReportAProblemSaysWhichUpdateIsWaiting() {
        let u = SettingsSnapshot.UpdateCheck(lastCheck: nil, automatic: true, interval: 3600, staged: "0.6.21-rc3")
        XCTAssertEqual(SettingsSnapshot.updateCheckDescription(u, timeZone: TimeZone(identifier: "UTC")!),
                       "automatic every 1 h, last checked never, 0.6.21-rc3 downloaded and waiting to install on quit")
    }
}
