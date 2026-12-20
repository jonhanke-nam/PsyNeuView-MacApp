import Foundation
import XCTest

@testable import PsyNeuView

/// First-launch setup when GitHub refuses the PsyNeuLink download (#160).
///
/// In the upgrade tests GitHub answered a public clone with a login prompt,
/// uv and pip each tried once within a second, and setup failed; a minute
/// later the same clone worked. These cover the decision: retry after a
/// growing pause, then offer PyPI's release only for Princeton's repository.
final class GitHubRefusalTests: XCTestCase {

    private let princeton = ["git+https://github.com/PrincetonUniversity/PsyNeuLink.git@devel"]
    private let fork = ["git+https://github.com/someone/PsyNeuLink.git@devel"]

    // What git printed under uv in the failing run (#160).
    private let refusal = """
          × Failed to download and build `psyneulink @ git+https://github.com/PrincetonUniversity/PsyNeuLink.git@devel`
          ├─▶ Git operation failed
          ╰─▶ process didn't exit successfully: `/usr/bin/git fetch` (exit status: 128)
              --- stderr
              fatal: could not read Username for 'https://github.com': terminal prompts disabled
        """

    func testRecognisesGitHubRefusal() {
        XCTAssertTrue(PsyNeuLinkInstall.isGitHubRefusal(refusal))
        XCTAssertTrue(PsyNeuLinkInstall.isGitHubRefusal(
            "fatal: unable to access 'https://github.com/x/y.git/': The requested URL returned error: 429"))
        XCTAssertFalse(PsyNeuLinkInstall.isGitHubRefusal("error: No solution found when resolving dependencies"))
        // A refusal is not "no internet": that path waits differently (#57).
        XCTAssertFalse(PsyNeuLinkInstall.isNetworkFailure(
            "fatal: could not read Username for 'https://github.com': terminal prompts disabled"))
    }

    func testRetriesWithGrowingPauseThenOffersPyPIForPrinceton() {
        let steps = (0...3).map { PsyNeuLinkInstall.afterGitHubRefusal(retriesDone: $0, pnlPipArgs: princeton) }
        XCTAssertEqual(steps, [.retry(afterSeconds: 5), .retry(afterSeconds: 15),
                               .retry(afterSeconds: 30), .offerPyPI])
    }

    func testForkGivesUpRatherThanOfferingPyPI() {
        XCTAssertEqual(PsyNeuLinkInstall.afterGitHubRefusal(retriesDone: 0, pnlPipArgs: fork), .retry(afterSeconds: 5))
        XCTAssertEqual(PsyNeuLinkInstall.afterGitHubRefusal(retriesDone: 3, pnlPipArgs: fork), .giveUp)
        // Already PyPI: nothing further to offer.
        XCTAssertEqual(PsyNeuLinkInstall.afterGitHubRefusal(
            retriesDone: 3, pnlPipArgs: PsyNeuLinkInstall.pypiArgs(version: "0.19.1.0")), .giveUp)
    }

    func testPrincetonSourceAnyRefAnyCase() {
        XCTAssertTrue(PsyNeuLinkInstall.isPrincetonSource(princeton))
        XCTAssertTrue(PsyNeuLinkInstall.isPrincetonSource(
            ["git+https://github.com/princetonuniversity/psyneulink.git@abc123"]))
        XCTAssertFalse(PsyNeuLinkInstall.isPrincetonSource(fork))
        XCTAssertFalse(PsyNeuLinkInstall.isPrincetonSource(["psyneulink"]))
        XCTAssertFalse(PsyNeuLinkInstall.isPrincetonSource(["-e", "/Users/x/PsyNeuLink"]))
    }

    func testNoticeSaysWhatAndWhen() {
        XCTAssertEqual(PsyNeuLinkInstall.gitHubRefusalNotice(delay: 15, attempt: 2),
                       "GitHub refused the PsyNeuLink download; trying again in 15 s (try 3 of 4).")
    }

    func testOfferNamesTheVersionAndPinsIt() {
        let json = Data(#"{"info": {"name": "psyneulink", "version": "0.19.1.0"}, "releases": {}}"#.utf8)
        let version = PsyNeuLinkInstall.pypiVersion(fromJSON: json)
        XCTAssertEqual(version, "0.19.1.0")
        XCTAssertNil(PsyNeuLinkInstall.pypiVersion(fromJSON: Data("not json".utf8)))
        XCTAssertTrue(PsyNeuLinkInstall.pypiOfferText(version: "0.19.1.0").message.contains("PsyNeuLink 0.19.1.0"))
        XCTAssertEqual(PsyNeuLinkInstall.pypiArgs(version: "0.19.1.0"), ["psyneulink==0.19.1.0"])
    }

    func testPyPIReleaseReplacesAGitBuildOnly() {
        let pypi = PsyNeuLinkInstall.pypiArgs(version: "0.19.1.0")
        let uvAfterLock = PsyNeuLinkInstall.command(tool: .uv, pnlPipArgs: pypi, position: .afterLock).arguments
        XCTAssertEqual(PsyNeuLinkInstall.replacingPsyNeuLink(uvAfterLock, tool: .uv),
                       ["pip", "install", "--reinstall-package", "psyneulink", "--link-mode=clone",
                        "--no-deps", "psyneulink==0.19.1.0"])
        let pipAfterLock = PsyNeuLinkInstall.command(tool: .pip, pnlPipArgs: pypi, position: .afterLock).arguments
        XCTAssertEqual(PsyNeuLinkInstall.replacingPsyNeuLink(pipAfterLock, tool: .pip),
                       ["install", "--force-reinstall", "--no-deps", "psyneulink==0.19.1.0"])
        // A pip run that brings dependencies isn't forced: that would reinstall the tree.
        let pipFirst = PsyNeuLinkInstall.command(tool: .pip, pnlPipArgs: pypi, position: .first).arguments
        XCTAssertEqual(PsyNeuLinkInstall.replacingPsyNeuLink(pipFirst, tool: .pip), pipFirst)
        // Already replacing: unchanged.
        let uvOverride = PsyNeuLinkInstall.command(tool: .uv, pnlPipArgs: pypi, position: .override).arguments
        XCTAssertEqual(PsyNeuLinkInstall.replacingPsyNeuLink(uvOverride, tool: .uv), uvOverride)
    }
}
