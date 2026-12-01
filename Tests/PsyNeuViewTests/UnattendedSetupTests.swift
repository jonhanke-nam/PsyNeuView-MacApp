import XCTest
@testable import PsyNeuView

/// A first launch nobody can answer installs by itself, and only then (#174).
final class UnattendedSetupTests: XCTestCase {

    private func decide(
        setup: Bool = false, nonInteractive: Bool = true,
        bundled: Bool = true, archive: Bool = true
    ) -> Bool {
        UnattendedSetup.shouldInstall(
            setupCompleted: setup, nonInteractive: nonInteractive,
            useBundledApp: bundled, hasBundledArchive: archive)
    }

    func testAnUnattendedFirstLaunchInstallsByItself() {
        // The release's launch check: a fresh runner, nobody at the wizard.
        XCTAssertTrue(decide())
    }

    func testANormalFirstLaunchStillShowsTheWizard() {
        XCTAssertFalse(decide(nonInteractive: false))
    }

    func testAnAppAlreadySetUpNeverReinstalls() {
        XCTAssertFalse(decide(setup: true))
    }

    func testNoBundledArchiveMeansTheWizard() {
        // Cloning needs choices the defaults can't make.
        XCTAssertFalse(decide(archive: false))
        XCTAssertFalse(decide(bundled: false))
    }

    func testTheDefaultsAreTheWizardsGitHubDevel() {
        XCTAssertEqual(UnattendedSetup.defaultSource, .github)
        XCTAssertEqual(UnattendedSetup.defaultBranch, "devel")
        XCTAssertEqual(
            UnattendedSetup.defaultPipArgs,
            PsyNeuLinkSource.github.pipInstallArgs(branch: "devel"))
    }

    // MARK: - A pinned PsyNeuLink (#96)

    private let sha = "0582845b5fa2d72ba10b7b9eca3f9ef43b2f12be"

    func testWithoutThePinItIsDevel() {
        XCTAssertEqual(UnattendedSetup.pipArgs(environment: [:]), UnattendedSetup.defaultPipArgs)
        XCTAssertNil(UnattendedSetup.pinnedRef(environment: ["PSYNEUVIEW_PNL_REF": "  "]))
    }

    func testThePinNamesTheCommit() {
        XCTAssertEqual(
            UnattendedSetup.pipArgs(environment: ["PSYNEUVIEW_PNL_REF": sha]),
            ["git+https://github.com/PrincetonUniversity/PsyNeuLink.git@\(sha)"])
        XCTAssertEqual(UnattendedSetup.pinnedRef(environment: ["PSYNEUVIEW_PNL_REF": " \(sha)\n"]), sha)
        XCTAssertEqual(UnattendedSetup.pinnedRef(environment: ["PSYNEUVIEW_PNL_REF": "v0.21.0.0"]), "v0.21.0.0")
    }

    /// Anything a git URL couldn't carry safely falls back to devel.
    func testAStrangeRefIsIgnored() {
        for bad in ["devel extra", "../x", "a..b", "x@y", "-rf", "x;y", "$(id)"] {
            XCTAssertNil(UnattendedSetup.pinnedRef(environment: ["PSYNEUVIEW_PNL_REF": bad]), bad)
            XCTAssertEqual(
                UnattendedSetup.pipArgs(environment: ["PSYNEUVIEW_PNL_REF": bad]),
                UnattendedSetup.defaultPipArgs, bad)
        }
    }
}
