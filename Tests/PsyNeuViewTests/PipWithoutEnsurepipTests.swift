import XCTest
@testable import PsyNeuView

// A new environment's pip from the runtime's own wheel, by uv (PsyNeuView#842).
// XCTest (not Swift Testing) so it runs on the CI toolchain's Xcode.

final class PipWithoutEnsurepipTests: XCTestCase {
    func testTheWheelIsTheRuntimesOwn() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pip-wheel-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let bundled = root.appendingPathComponent("lib/python3.14/ensurepip/_bundled")
        try FileManager.default.createDirectory(at: bundled, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("bin"), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: bundled.appendingPathComponent("pip-26.2.1-py3-none-any.whl").path, contents: Data())
        FileManager.default.createFile(atPath: bundled.appendingPathComponent("__init__.py").path, contents: Data())
        XCTAssertEqual(
            PipWithoutEnsurepip.bundledPipWheel(interpreter: root.appendingPathComponent("bin/python3").path),
            bundled.appendingPathComponent("pip-26.2.1-py3-none-any.whl").path)
    }

    func testNoWheelMeansVenvDoesItAsBefore() {
        XCTAssertNil(PipWithoutEnsurepip.bundledPipWheel(interpreter: "/nowhere/bin/python3"))
    }

    func testTheEnvironmentIsMadeWithoutPipAndUvInstallsItOffline() {
        XCTAssertEqual(PipWithoutEnsurepip.venvArguments("/t/.venv"), ["-m", "venv", "--without-pip", "/t/.venv"])
        XCTAssertEqual(
            PipWithoutEnsurepip.installArguments(python: "/t/.venv/bin/python", wheel: "/w/pip.whl"),
            ["pip", "install", "--python", "/t/.venv/bin/python", "--link-mode=clone", "--offline", "/w/pip.whl"])
    }
}
