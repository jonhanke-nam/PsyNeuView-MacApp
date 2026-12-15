import XCTest
@testable import PsyNeuView

/// A command that waited for a window's page to load (PsyNeuView#767): a page
/// that takes it runs it once, however late it mounts, and one that never
/// does (an older PsyNeuView) leaves it to the app. Restart to update, chosen
/// with every window closed, used to be lost there.
@MainActor
final class LatePageCommandTests: XCTestCase, @unchecked Sendable {
    private var page: ExportPage?
    private var unhandled: [String] = []
    private var observer: NSObjectProtocol?

    override func setUp() async throws {
        observer = NotificationCenter.default.addObserver(
            forName: SettingsBridge.pageCommandUnhandled, object: nil, queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated { self?.unhandled.append(note.userInfo?["command"] as? String ?? "?") }
        }
    }

    override func tearDown() async throws {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        page?.close()
        page = nil
        unhandled = []
    }

    /// The page's half (`utils/macMenuCommands.ts`), mounted `after` ms.
    private func pageThatTakesIt(after: Int) -> String {
        """
        window.ran = 0;
        setTimeout(() => {
          const name = 'pnv:restart-to-update';
          const handle = () => {
            if (!(window.__pnvMenuRequests || {})[name]) return;
            window.__pnvMenuRequests[name] = false; window.ran += 1;
          };
          window.addEventListener(name, handle);
          (window.__pnvMenuHandles ??= {})[name] = true;
          handle();
        }, \(after));
        """
    }

    func testAnOlderPageLeavesARememberedRestartToTheApp() async throws {
        let page = try await ExportPage(
            pageCommands: [.init(command: .restartToUpdate)], lateCommandPatience: 1)
        self.page = page
        try await ExportPage.wait("the app to be told") { !self.unhandled.isEmpty }
        XCTAssertEqual(unhandled, ["pnv:restart-to-update"], "once")
        // Withdrawn: the page can't still run it after the app has.
        let left = try await page.js("window.__pnvMenuRequests['pnv:restart-to-update']") as? Bool
        XCTAssertEqual(left, false)
    }

    func testAPageThatMountsLateRunsItOnceAndTheAppDoesNot() async throws {
        let page = try await ExportPage(
            body: pageThatTakesIt(after: 1200), pageCommands: [.init(command: .restartToUpdate)], lateCommandPatience: 4)
        self.page = page
        try await ExportPage.wait("the page to run it") { try await page.js("window.ran") as? Int == 1 }
        // Past the app's patience: nothing more happens on either side.
        try await Task.sleep(nanoseconds: 4_500_000_000)
        let ran = try await page.js("window.ran") as? Int
        XCTAssertEqual(ran, 1)
        XCTAssertEqual(unhandled, [])
    }
}
