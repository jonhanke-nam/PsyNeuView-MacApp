import Foundation
import XCTest
@testable import PsyNeuView

/// The native menus mirror the page's menu bar (PsyNeuView#729, owner
/// 2026-12-11): the PsyNeuView menu item for item, Help in the page's order,
/// and the tutorials in both, each routed to the page.
///
/// A text check over AppDelegate, like ReportEntryPointsTests: the menus are
/// built there and can't be run without the app. The routing decisions are
/// pure and tested in SettingsBridgeTests.
final class MenuParityTests: XCTestCase {

    private func appDelegate() throws -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/PsyNeuView/AppDelegate.swift")
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// The positions of `needles` in `text`, failing for any that's missing.
    private func positions(_ needles: [String], in text: String, file: StaticString = #filePath, line: UInt = #line) -> [Int] {
        needles.map { needle in
            guard let r = text.range(of: needle) else {
                XCTFail("missing: \(needle)", file: file, line: line)
                return -1
            }
            return text.distance(from: text.startIndex, to: r.lowerBound)
        }
    }

    func testTheAppMenuMatchesThePagesItemForItem() throws {
        let app = try appDelegate()
        let order = positions([
            #"withTitle: "About \(AppIdentity.current.displayName)", action: #selector(showAbout)"#,
            "appMenu.addItem(appUpdateItem)",
            #"title: "Settings…", action: #selector(showSettings)"#,
            #"to: appMenu, title: "Tutorials", action: nil).submenu = pageMenus.appTutorials"#,
            #"title: "Restart PsyNeuView", action: #selector(restartPsyNeuViewFromMenu)"#,
            #"title: "Restart Model Engine", action: #selector(restartModelEngineFromMenu)"#,
            "NSApp.servicesMenu = macServicesMenu",
            #"title: "Hide PsyNeuView", action: #selector(NSApplication.hide(_:))"#,
            #"title: "Quit PsyNeuView", action: #selector(quitApp)"#,
        ], in: app)
        XCTAssertEqual(order, order.sorted(), "the PsyNeuView menu's items are out of order")
    }

    func testHelpLeadsWithTutorialsThenADivider() throws {
        let app = try appDelegate()
        let order = positions([
            #"let helpMenu = NSMenu(title: "Help")"#,
            #"to: helpMenu, title: "Tutorials", action: nil).submenu = pageMenus.helpTutorials"#,
            "helpMenu.addItem(NSMenuItem.separator())",
            #"to: helpMenu, title: "Keyboard Shortcuts", action: #selector(showKeyboardShortcuts)"#,
            #"to: helpMenu, title: "View Logs", action: #selector(showLogWindow)"#,
            #"to: helpMenu, title: "Report a Problem…", action: #selector(showReportProblem)"#,
        ], in: app)
        XCTAssertEqual(order, order.sorted(), "Help's items are out of order")
    }

    func testThereIsATutorialsMenuRoutedToThePage() throws {
        let app = try appDelegate()
        XCTAssertTrue(app.contains(#"to: tutorialsMenu, title: "Tutorials and Walkthroughs…", action: #selector(showTutorials)"#))
        XCTAssertTrue(app.contains("routeToPage(.init(command: .openTutorials))"))
        XCTAssertTrue(app.contains("routeToPage(.init(command: .restartPsyNeuView))"))
        XCTAssertTrue(app.contains("routeToPage(.init(command: .restartEngine))"))
    }

    /// The menu bar (#110): the page's menus in its order, then the app's own.
    func testTheMenuBarsOrder() throws {
        let app = try appDelegate()
        let order = positions([
            "mainMenu.addItem(appMenuItem)",
            "for menu in [fileMenu, pageMenus.edit, viewMenu] {",
            "mainMenu.addItem(pageMenus.tutorialsItem)",
            "mainMenu.addItem(devMenuItem)",
            "mainMenu.addItem(windowMenuItem)",
            "mainMenu.addItem(helpMenuItem)",
        ], in: app)
        XCTAssertEqual(order, order.sorted())
    }

    /// One "Services" (#110): macOS's, in the app menu. Starting and stopping
    /// the server is under Development, and restarting it is PsyNeuView ▸
    /// Restart PsyNeuView, which asks about unsaved changes.
    func testTheAppHasNoServicesMenuOfItsOwn() throws {
        let app = try appDelegate()
        XCTAssertEqual(app.components(separatedBy: #"NSMenu(title: "Services")"#).count - 1, 1)
        XCTAssertTrue(app.contains(#"title: "Start Server", action: #selector(startServices)"#))
        XCTAssertTrue(app.contains(#"title: "Stop Server", action: #selector(stopServices)"#))
        XCTAssertFalse(app.contains("#selector(restartServices)"))
    }

    /// Stop Server asks first when a page has unsaved changes.
    func testStoppingTheServerAsksAboutUnsavedChanges() throws {
        let app = try appDelegate()
        let start = try XCTUnwrap(app.range(of: "@objc func stopServices() {"))
        let body = app[start.upperBound...].prefix(800)
        let order = positions(["?.unsaved", "alertSecondButtonReturn else { return }", "processManager.stopAll()"], in: String(body))
        XCTAssertEqual(order, order.sorted())
    }

    func testHideKeysAreDeclaredAndClashWithNothing() {
        XCTAssertTrue(MenuShortcuts.all.contains(MenuShortcuts.hide))
        XCTAssertTrue(MenuShortcuts.all.contains(MenuShortcuts.hideOthers))
        XCTAssertEqual(MenuShortcuts.conflicts, [])
    }
}
