import XCTest
@testable import PsyNeuView

// A new environment shares native libraries and bytecode with the earlier one
// for every package that didn't change (PsyNeuView#842).
// XCTest (not Swift Testing) so it runs on the CI toolchain's Xcode.

final class EnvironmentReuseTests: XCTestCase {
    var root: URL!
    let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("EnvironmentReuseTests-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(at: root)
    }

    // MARK: RECORD

    func testScriptsAndTheDistInfoAreLeftOutOfTheComparison() {
        let record = """
        ../../../bin/torchrun,sha256=AAA,423
        torch/__init__.py,sha256=BBB,10
        torch/_C.cpython-314-darwin.so,sha256=CCC,20
        torch-2.13.0.dist-info/RECORD,,
        torch-2.13.0.dist-info/INSTALLER,sha256=DDD,2
        """
        XCTAssertEqual(
            EnvironmentReuse.comparableRecord(record),
            ["torch/__init__.py,sha256=BBB,10", "torch/_C.cpython-314-darwin.so,sha256=CCC,20"])
    }

    func testNativeLibrariesAreSoAndDylibFiles() {
        XCTAssertTrue(EnvironmentReuse.isNativeLibrary("torch/_C.cpython-314-darwin.so"))
        XCTAssertTrue(EnvironmentReuse.isNativeLibrary("torch/lib/libtorch_cpu.dylib"))
        XCTAssertFalse(EnvironmentReuse.isNativeLibrary("torch/__init__.py"))
        XCTAssertFalse(EnvironmentReuse.isNativeLibrary("torch/lib/libtorch.so.txt"))
    }

    func testAFolderSharedWithAChangedPackageKeepsItsOwnBytecode() {
        let verified: Set<String> = ["a/x.py", "a/y.py", "b/z.py"]
        let listing = ["a": ["x.py", "y.py"], "b": ["z.py", "from_changed_package.py"]]
        XCTAssertEqual(
            EnvironmentReuse.bytecodeFolders(verifiedPython: verified) { listing[$0] ?? [] },
            ["a"])
    }

    func testTheTreeIsNamedFromItsSitePackages() {
        let site = URL(fileURLWithPath: "/S/psyneuview-0.6.29-rc1/backend/.venv/lib/python3.14/site-packages")
        XCTAssertEqual(EnvironmentReuse.treeName(ofSitePackages: site), "psyneuview-0.6.29-rc1")
    }

    // MARK: On disk

    /// A tree with one package, `pkg`, holding a native library and a module.
    @discardableResult
    private func makeTree(_ name: String, library: String = "LIB", module: String = "x = 1\n",
                          withBytecode: Bool = false) throws -> URL {
        let site = root.appendingPathComponent("\(name)/backend/.venv/lib/python3.14/site-packages")
        let pkg = site.appendingPathComponent("pkg")
        try fm.createDirectory(at: pkg, withIntermediateDirectories: true)
        try library.write(to: pkg.appendingPathComponent("_ext.cpython-314-darwin.so"), atomically: false, encoding: .utf8)
        try module.write(to: pkg.appendingPathComponent("mod.py"), atomically: false, encoding: .utf8)
        if withBytecode {
            let cache = pkg.appendingPathComponent("__pycache__")
            try fm.createDirectory(at: cache, withIntermediateDirectories: true)
            try "PYC".write(to: cache.appendingPathComponent("mod.cpython-314.pyc"), atomically: false, encoding: .utf8)
        }
        let info = site.appendingPathComponent("pkg-1.0.dist-info")
        try fm.createDirectory(at: info, withIntermediateDirectories: true)
        let record = """
        ../../../bin/pkg-tool,sha256=\(name),40
        pkg/_ext.cpython-314-darwin.so,sha256=\(library),\(library.utf8.count)
        pkg/mod.py,sha256=\(module.hashValue),\(module.utf8.count)
        pkg-1.0.dist-info/RECORD,,

        """
        try record.write(to: info.appendingPathComponent("RECORD"), atomically: false, encoding: .utf8)
        return site
    }

    private func inode(_ url: URL) throws -> Int {
        try (fm.attributesOfItem(atPath: url.path)[.systemFileNumber] as? Int) ?? -1
    }

    func testAnUnchangedPackageSharesItsLibraryAndBytecode() throws {
        let old = try makeTree("psyneuview-0.1", withBytecode: true)
        let new = try makeTree("psyneuview-0.2")
        let outcome = EnvironmentReuse.run(sitePackages: new, donors: [old])

        XCTAssertEqual(outcome.packagesMatched, 1)
        XCTAssertEqual(outcome.librariesLinked, 1)
        XCTAssertEqual(outcome.bytecodeFoldersCloned, 1)
        XCTAssertEqual(outcome.donors, ["psyneuview-0.1"])
        let lib = "pkg/_ext.cpython-314-darwin.so"
        XCTAssertEqual(try inode(new.appendingPathComponent(lib)), try inode(old.appendingPathComponent(lib)))
        XCTAssertEqual(try String(contentsOf: new.appendingPathComponent(lib), encoding: .utf8), "LIB")
        XCTAssertTrue(fm.fileExists(atPath: new.appendingPathComponent("pkg/__pycache__/mod.cpython-314.pyc").path))
        // Python files stay the environment's own.
        XCTAssertNotEqual(try inode(new.appendingPathComponent("pkg/mod.py")),
                          try inode(old.appendingPathComponent("pkg/mod.py")))
        XCTAssertFalse(fm.fileExists(atPath: new.appendingPathComponent(lib + ".pnv-reuse").path))
    }

    func testAChangedPackageIsLeftAlone() throws {
        let old = try makeTree("psyneuview-0.1", library: "OLD", withBytecode: true)
        let new = try makeTree("psyneuview-0.2", library: "NEW")
        let outcome = EnvironmentReuse.run(sitePackages: new, donors: [old])

        XCTAssertEqual(outcome.packagesMatched, 0)
        XCTAssertEqual(outcome.librariesLinked, 0)
        XCTAssertEqual(try String(contentsOf: new.appendingPathComponent("pkg/_ext.cpython-314-darwin.so"), encoding: .utf8), "NEW")
        XCTAssertFalse(fm.fileExists(atPath: new.appendingPathComponent("pkg/__pycache__").path))
    }

    func testNoDonorsDoesNothing() throws {
        let new = try makeTree("psyneuview-0.2")
        XCTAssertEqual(EnvironmentReuse.run(sitePackages: new, donors: []), EnvironmentReuse.Outcome())
    }

    func testRunningTwiceLinksNothingMore() throws {
        let old = try makeTree("psyneuview-0.1", withBytecode: true)
        let new = try makeTree("psyneuview-0.2")
        _ = EnvironmentReuse.run(sitePackages: new, donors: [old])
        let again = EnvironmentReuse.run(sitePackages: new, donors: [old])
        XCTAssertEqual(again.librariesLinked, 0)
        XCTAssertEqual(again.bytecodeFoldersCloned, 0)
    }

    func testDonorsAreTheOtherTreesForTheSamePython() throws {
        try makeTree("psyneuview-0.1")
        let current = try makeTree("psyneuview-0.2")
        try makeTree("something-else")
        let donors = EnvironmentReuse.donorSitePackages(
            supportDirectory: root, excluding: root.appendingPathComponent("psyneuview-0.2"),
            pythonFolder: "python3.14")
        XCTAssertEqual(donors.map { EnvironmentReuse.treeName(ofSitePackages: $0) }, ["psyneuview-0.1"])
        XCTAssertFalse(donors.contains(current))
        XCTAssertEqual(EnvironmentReuse.donorSitePackages(
            supportDirectory: root, excluding: root.appendingPathComponent("psyneuview-0.2"),
            pythonFolder: "python3.13"), [])
    }
}
