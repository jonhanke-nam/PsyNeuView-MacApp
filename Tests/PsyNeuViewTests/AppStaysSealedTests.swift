import XCTest
@testable import PsyNeuView

/// Nothing the app starts writes inside the app (#130). The compiled files
/// are made and checked by scripts/precompile-python.sh and
/// check-python-writes-nothing.sh; the release checks the real app's
/// signature after it has run.
final class AppStaysSealedTests: XCTestCase {

    func testAShellsPythonOptionCannotMakePythonWriteAnotherSetOfFiles() {
        let env = Shell.leavingTheAppUntouched(["PYTHONOPTIMIZE": "1", "HOME": "/Users/x"])
        XCTAssertNil(env["PYTHONOPTIMIZE"])
        XCTAssertEqual(env["HOME"], "/Users/x")
        XCTAssertNil(Shell.userEnvironment()["PYTHONOPTIMIZE"])
    }

    /// It would stop the environment outside the app from keeping its own
    /// compiled files, so starts would get slower.
    func testPythonMayStillKeepCompiledFilesOutsideTheApp() {
        XCTAssertNil(Shell.leavingTheAppUntouched([:])["PYTHONDONTWRITEBYTECODE"])
    }
}
