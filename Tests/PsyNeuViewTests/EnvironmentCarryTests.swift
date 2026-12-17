import XCTest
@testable import PsyNeuView

/// Carrying the Python environment forward across app updates
/// (PsyNeuView#842): when, how it moves, the paths rewritten in it, and what
/// an interruption or a failure leaves behind.
final class EnvironmentCarryTests: XCTestCase {

    private let python = "/Applications/PsyNeuView.app/Contents/Resources/python-3.14.7/bin"

    private func facts(
        sameTree: Bool = false, appOwned: Bool = true, checkout: Bool = false,
        home: String? = nil, hasPython: Bool = true, current: String? = nil,
        homeExists: Bool = true, carriedFrom: String? = nil
    ) -> EnvironmentCarry.Facts {
        EnvironmentCarry.Facts(
            sameTree: sameTree, previousIsAppOwned: appOwned, previousIsCheckout: checkout,
            previousRecord: VenvRecord(home: home ?? python, version: "3.14.7"),
            previousHasPython: hasPython, currentInterpreterBin: current ?? python,
            recordedHomeExists: homeExists, newVenvCarriedFrom: carriedFrom)
    }

    // MARK: - When

    func testCarriesThePreviousVersionsEnvironmentForTheSamePython() {
        XCTAssertEqual(EnvironmentCarry.decide(facts()), .carry)
    }

    func testANewPythonGetsANewEnvironmentAndSaysWhy() {
        let decision = EnvironmentCarry.decide(facts(
            current: "/Applications/PsyNeuView.app/Contents/Resources/python-3.15.0/bin"))
        guard case .fresh(let reason?) = decision else { return XCTFail("\(decision)") }
        XCTAssertTrue(reason.contains("another Python"), reason)
    }

    func testAPythonThatIsGoneGetsANewEnvironment() {
        guard case .fresh(_?) = EnvironmentCarry.decide(facts(homeExists: false)) else {
            return XCTFail("an environment whose Python is gone can't be reused")
        }
    }

    /// A checkout's environment is its owner's: never moved, whatever else.
    func testACheckoutsEnvironmentNeverMoves() {
        XCTAssertEqual(EnvironmentCarry.decide(facts(checkout: true)), .fresh(reason: nil))
        XCTAssertEqual(EnvironmentCarry.decide(facts(appOwned: false)), .fresh(reason: nil))
    }

    func testNothingToCarryIsNotAnError() {
        var f = facts()
        f.previousRecord = nil
        XCTAssertEqual(EnvironmentCarry.decide(f), .fresh(reason: nil))
        XCTAssertEqual(EnvironmentCarry.decide(facts(hasPython: false)), .fresh(reason: nil))
        XCTAssertEqual(EnvironmentCarry.decide(facts(sameTree: true)), .fresh(reason: nil))
    }

    /// A move a quit interrupted is finished, before anything else is decided.
    func testAnInterruptedMoveIsFinished() {
        XCTAssertEqual(
            EnvironmentCarry.decide(facts(checkout: true, carriedFrom: "/x/psyneuview-1/backend")),
            .resume(fromBackend: "/x/psyneuview-1/backend"))
    }

    // MARK: - How (on disk)

    private var support: URL!

    override func setUpWithError() throws {
        // A space in the path, like "Application Support": the console
        // scripts then use the /bin/sh re-exec form, and direct_url.json
        // percent-encodes it.
        support = FileManager.default.temporaryDirectory
            .appendingPathComponent("carry tests \(UUID().uuidString)")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: support)
    }

    private func tree(_ version: String) -> URL {
        support.appendingPathComponent("psyneuview-\(version)")
    }

    private func write(_ text: String, _ url: URL, mode: Int = 0o644) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    /// An environment shaped like a real one (0.6.29-rc3), in `tree`.
    @discardableResult
    private func makeEnvironment(in tree: URL) throws -> URL {
        let fm = FileManager.default
        let backend = tree.appendingPathComponent("backend")
        let venv = backend.appendingPathComponent(".venv")
        let site = venv.appendingPathComponent("lib/python3.14/site-packages")
        try fm.createDirectory(at: backend.appendingPathComponent("app"), withIntermediateDirectories: true)
        try write("home = \(python)\nversion = 3.14.7\ncommand = \(python)/python3 -m venv \(venv.path)\n",
                  venv.appendingPathComponent("pyvenv.cfg"))
        try write("#!/bin/sh\n'''exec' \"\(venv.path)/bin/python3\" \"$0\" \"$@\"\n' '''\nimport pip\n",
                  venv.appendingPathComponent("bin/pip"), mode: 0o755)
        try write("#!/bin/sh\nexit 0\n", venv.appendingPathComponent("bin/python3.real"), mode: 0o755)
        try fm.createSymbolicLink(
            at: venv.appendingPathComponent("bin/python"),
            withDestinationURL: venv.appendingPathComponent("bin/python3.real"))
        try write("VIRTUAL_ENV='\(venv.path)'\n", venv.appendingPathComponent("bin/activate"))
        try write("MAPPING: dict[str, str] = {'app': '\(backend.path)/app'}\n",
                  site.appendingPathComponent("__editable___psyneuview_0_6_29_finder.py"))
        try write("import __editable___psyneuview_0_6_29_finder; __editable___psyneuview_0_6_29_finder.install()",
                  site.appendingPathComponent("__editable__.psyneuview-0.6.29.pth"))
        let url = "file://" + EnvironmentCarry.percentEncoded(backend.path)
        try write("{\"url\":\"\(url)\",\"dir_info\":{\"editable\":true}}",
                  site.appendingPathComponent("psyneuview-0.6.29.dist-info/direct_url.json"))
        // An editable PsyNeuLink points at its checkout, which doesn't move.
        try write("{\"url\":\"file:///Users/tester/.psyneuview/sources/PsyNeuLink\",\"dir_info\":{\"editable\":true}}",
                  site.appendingPathComponent("psyneulink-0.21.1.0.dist-info/direct_url.json"))
        // A binary that happens to contain the path is never edited.
        var binary = Data([0xCF, 0xFA, 0xED, 0xFE, 0xFF, 0x00])
        binary.append(Data(venv.path.utf8))
        try binary.write(to: venv.appendingPathComponent("bin/native-tool"))
        try write("", site.appendingPathComponent("__pycache__/__editable___psyneuview_0_6_29_finder.cpython-314.pyc"))
        BundledPsyNeuView.markSetup(.complete, venv: venv)
        return venv
    }

    private func read(_ url: URL) throws -> String { try String(contentsOf: url, encoding: .utf8) }

    func testMovesTheEnvironmentAndRewritesEveryRecordedPath() throws {
        let old = tree("0.6.29-rc3"), new = tree("0.6.30")
        let oldVenv = try makeEnvironment(in: old)
        let binary = try Data(contentsOf: oldVenv.appendingPathComponent("bin/native-tool"))
        try FileManager.default.createDirectory(
            at: new.appendingPathComponent("backend"), withIntermediateDirectories: true)

        let facts = EnvironmentCarry.facts(
            previousTree: old, newTree: new, currentInterpreterBin: nil, supportDirectory: support)
        XCTAssertTrue(facts.previousIsAppOwned)
        let rewritten = try EnvironmentCarry.move(fromTree: old, toTree: new)

        let venv = EnvironmentCarry.venv(ofTree: new)
        let site = venv.appendingPathComponent("lib/python3.14/site-packages")
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldVenv.path), "moved, not copied")
        XCTAssertEqual(rewritten, 5, "pyvenv.cfg, pip, activate, the finder, the backend's direct_url.json")

        let newBackend = new.appendingPathComponent("backend").path
        XCTAssertTrue(try read(venv.appendingPathComponent("bin/pip")).contains("\"\(venv.path)/bin/python3\""))
        XCTAssertTrue(try read(venv.appendingPathComponent("bin/activate")).contains(venv.path))
        XCTAssertTrue(try read(venv.appendingPathComponent("pyvenv.cfg")).contains("-m venv \(venv.path)"))
        XCTAssertTrue(try read(site.appendingPathComponent("__editable___psyneuview_0_6_29_finder.py"))
            .contains("'\(newBackend)/app'"))
        XCTAssertTrue(try read(site.appendingPathComponent("psyneuview-0.6.29.dist-info/direct_url.json"))
            .contains(EnvironmentCarry.percentEncoded(newBackend)))
        XCTAssertTrue(try read(site.appendingPathComponent("psyneulink-0.21.1.0.dist-info/direct_url.json"))
            .contains("/Users/tester/.psyneuview/sources/PsyNeuLink"))
        for file in EnvironmentCarry.filesThatRecordPaths(venv: venv) where file.lastPathComponent != "native-tool" {
            let text = try read(file)
            XCTAssertFalse(text.contains(old.path + "/"), "\(file.lastPathComponent) still names the old folder")
            XCTAssertFalse(text.contains(EnvironmentCarry.percentEncoded(old.path) + "/"))
        }

        // Scripts stay runnable, links and binaries untouched, stale
        // bytecode of the finder gone.
        let mode = try FileManager.default.attributesOfItem(
            atPath: venv.appendingPathComponent("bin/pip").path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o755)
        XCTAssertEqual(try Data(contentsOf: venv.appendingPathComponent("bin/native-tool")), binary)
        XCTAssertNotNil(try? FileManager.default.destinationOfSymbolicLink(
            atPath: venv.appendingPathComponent("bin/python").path))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: site.appendingPathComponent("__pycache__/__editable___psyneuview_0_6_29_finder.cpython-314.pyc").path))

        // Never ready until the install after it says so (#51), and the
        // journal says where it came from.
        XCTAssertEqual(BundledPsyNeuView.setupState(ofVenv: venv), .installing)
        XCTAssertEqual(EnvironmentCarry.carriedFrom(venv: venv), old.appendingPathComponent("backend").path)
        XCTAssertEqual(
            EnvironmentCarry.decide(EnvironmentCarry.facts(
                previousTree: old, newTree: new, currentInterpreterBin: python, supportDirectory: support)),
            .resume(fromBackend: old.appendingPathComponent("backend").path))

        EnvironmentCarry.finish(venv: venv)
        XCTAssertNil(EnvironmentCarry.carriedFrom(venv: venv))
    }

    /// Rewriting again after an interruption changes nothing more.
    func testRewritingIsIdempotent() throws {
        let old = tree("1"), new = tree("2")
        try makeEnvironment(in: old)
        try FileManager.default.createDirectory(
            at: new.appendingPathComponent("backend"), withIntermediateDirectories: true)
        try EnvironmentCarry.move(fromTree: old, toTree: new)
        XCTAssertEqual(EnvironmentCarry.rewritePaths(
            venv: EnvironmentCarry.venv(ofTree: new),
            fromBackend: old.appendingPathComponent("backend").path,
            toBackend: new.appendingPathComponent("backend").path), 0)
    }

    /// A quit between the rename and the rewrite: the next start's rewrite,
    /// from the journal, finishes it.
    func testAMoveInterruptedBeforeTheRewriteIsFinishedFromTheJournal() throws {
        let old = tree("1"), new = tree("2")
        let oldVenv = try makeEnvironment(in: old)
        let fromBackend = old.appendingPathComponent("backend").path
        // What `move` does before the rename, then the rename alone.
        BundledPsyNeuView.markSetup(.installing, venv: oldVenv)
        try (fromBackend + "\n").write(
            to: oldVenv.appendingPathComponent(EnvironmentCarry.journalName), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(
            at: new.appendingPathComponent("backend"), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: oldVenv, to: EnvironmentCarry.venv(ofTree: new))

        let venv = EnvironmentCarry.venv(ofTree: new)
        XCTAssertFalse(BundledPsyNeuView.hasUsableEnvironment(at: new), "never used half-moved")
        guard case .resume(let from) = EnvironmentCarry.decide(EnvironmentCarry.facts(
            previousTree: old, newTree: new, currentInterpreterBin: python, supportDirectory: support))
        else { return XCTFail("should resume") }
        XCTAssertEqual(EnvironmentCarry.rewritePaths(
            venv: venv, fromBackend: from, toBackend: new.appendingPathComponent("backend").path), 5)
        XCTAssertTrue(try read(venv.appendingPathComponent("bin/pip")).contains(venv.path))
    }

    /// A failed sync moves it back: the old folder has its environment
    /// again, pointing at itself, and unfinished, so it re-syncs before use.
    func testMovingBackRestoresThePreviousFolder() throws {
        let old = tree("1"), new = tree("2")
        let oldVenv = try makeEnvironment(in: old)
        let before = try read(oldVenv.appendingPathComponent("bin/pip"))
        try FileManager.default.createDirectory(
            at: new.appendingPathComponent("backend"), withIntermediateDirectories: true)
        try EnvironmentCarry.move(fromTree: old, toTree: new)
        try EnvironmentCarry.move(fromTree: new, toTree: old)

        XCTAssertEqual(try read(oldVenv.appendingPathComponent("bin/pip")), before)
        XCTAssertFalse(FileManager.default.fileExists(atPath: EnvironmentCarry.venv(ofTree: new).path))
        XCTAssertEqual(BundledPsyNeuView.setupState(ofVenv: oldVenv), .installing)
        XCTAssertFalse(BundledPsyNeuView.hasUsableEnvironment(at: old))
    }

    /// An unfinished environment of the new version's own makes way.
    func testReplacesAnUnfinishedEnvironmentInTheNewFolder() throws {
        let old = tree("1"), new = tree("2")
        try makeEnvironment(in: old)
        let partial = EnvironmentCarry.venv(ofTree: new)
        try write("home = \(python)\n", partial.appendingPathComponent("pyvenv.cfg"))
        BundledPsyNeuView.markSetup(.installing, venv: partial)
        try EnvironmentCarry.move(fromTree: old, toTree: new)
        XCTAssertTrue(FileManager.default.fileExists(atPath: partial.appendingPathComponent("bin/pip").path))
    }

    func testNoEnvironmentToMoveChangesNothing() throws {
        let old = tree("1"), new = tree("2")
        try FileManager.default.createDirectory(
            at: old.appendingPathComponent("backend"), withIntermediateDirectories: true)
        XCTAssertThrowsError(try EnvironmentCarry.move(fromTree: old, toTree: new))
        XCTAssertFalse(FileManager.default.fileExists(atPath: EnvironmentCarry.venv(ofTree: new).path))
    }

    /// Moving back to a previous version's folder that has since been
    /// removed doesn't recreate it to hold an environment.
    func testNeverRecreatesAFolderThatIsGone() throws {
        let old = tree("1"), new = tree("2")
        try makeEnvironment(in: new)
        XCTAssertThrowsError(try EnvironmentCarry.move(fromTree: new, toTree: old))
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: EnvironmentCarry.venv(ofTree: new).appendingPathComponent("pyvenv.cfg").path))
    }

    /// A folder outside the app's own (a checkout the user chose) is never
    /// a source, even with an environment that would do.
    func testFactsOnlyOfferTheAppsOwnFolders() throws {
        let elsewhere = FileManager.default.temporaryDirectory
            .appendingPathComponent("not-ours-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: elsewhere) }
        try makeEnvironment(in: elsewhere)
        let decision = EnvironmentCarry.decide(EnvironmentCarry.facts(
            previousTree: elsewhere, newTree: tree("2"), currentInterpreterBin: python, supportDirectory: support))
        XCTAssertEqual(decision, .fresh(reason: nil))
    }
}
