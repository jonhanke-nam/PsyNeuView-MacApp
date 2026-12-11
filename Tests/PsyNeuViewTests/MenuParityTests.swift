import Foundation
import XCTest
@testable import PsyNeuView

/// The native menus mirror the page's menu bar (PsyNeuView#729, owner
/// 2026-12-11): the PsyNeuView menu item for item, Help in the page's order,
/// and a Tutorials menu, each routed to the page.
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
            #"to: helpMenu, title: "Tutorials and Walkthroughs", action: #selector(showTutorials)"#,
            "helpMenu.addItem(NSMenuItem.separator())",
            #"to: helpMenu, title: "Keyboard Shortcuts", action: #selector(showKeyboardShortcuts)"#,
            #"to: helpMenu, title: "View Logs", action: #selector(showLogWindow)"#,
            #"to: helpMenu, title: "Report a Problem…", action: #selector(showReportProblem)"#,
        ], in: app)
        XCTAssertEqual(order, order.sorted(), "Help's items are out of order")
    }

    func testThereIsATutorialsMenuRoutedToThePage() throws {
        let app = try appDelegate()
        XCTAssertTrue(app.contains(#"NSMenu(title: "Tutorials")"#))
        XCTAssertTrue(app.contains("routeToPage(.openTutorials)"))
        XCTAssertTrue(app.contains("routeToPage(.restartPsyNeuView)"))
        XCTAssertTrue(app.contains("routeToPage(.restartEngine)"))
    }

    func testHideKeysAreDeclaredAndClashWithNothing() {
        XCTAssertTrue(MenuShortcuts.all.contains(MenuShortcuts.hide))
        XCTAssertTrue(MenuShortcuts.all.contains(MenuShortcuts.hideOthers))
        XCTAssertEqual(MenuShortcuts.conflicts, [])
    }
}
