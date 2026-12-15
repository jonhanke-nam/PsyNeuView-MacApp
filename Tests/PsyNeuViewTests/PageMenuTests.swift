import AppKit
import XCTest
@testable import PsyNeuView

/// The native File, Edit, View and Tutorials menus (#110): they mirror the
/// page's, look as the page says, send the page's commands, and fall back
/// sensibly with no page or an older one. The page's half is tested in
/// PsyNeuView's e2e/mac-native-menus.spec.ts.
@MainActor
final class PageMenuTests: XCTestCase {
    typealias Command = SettingsBridge.PageCommand

    private var context = PageMenus.Context()
    private var sent: [SettingsBridge.PageRequest] = []

    private func menus() -> PageMenus {
        let menus = PageMenus(context: { self.context }, send: { self.sent.append($0) })
        menus.tutorials.addItem(withTitle: "Tutorials and Walkthroughs…", action: nil, keyEquivalent: "")
        menus.finishTutorials()
        return menus
    }

    /// A page in front that said `body`.
    private func page(_ body: [String: Any]) -> PageMenus.Context {
        PageMenus.Context(state: PageMenuState(body), serverRunning: true, hasWindow: true)
    }

    private func item(_ command: Command, in menus: PageMenus) throws -> NSMenuItem {
        try XCTUnwrap(menus.items.first { PageMenus.request(of: $0)?.command == command }, command.rawValue)
    }

    private func titles(_ menu: NSMenu) -> [String] {
        menu.items.filter { !$0.isHidden }.map { $0.isSeparatorItem ? "-" : $0.title }
    }

    private func open(_ menu: NSMenu) { menu.delegate?.menuNeedsUpdate?(menu) }

    private func submenu(_ title: String, of menu: NSMenu) throws -> NSMenu {
        try XCTUnwrap(menu.items.first { $0.title == title }?.submenu, title)
    }

    // MARK: Layout

    func testTheMenusFollowThePagesOrder() throws {
        let m = menus()
        XCTAssertEqual(titles(m.file), [
            "New Model…", "Open from Path…", "Open from a Catalog…", "Open Recent", "-", "Import", "-",
            "Save", "Save a Copy as…", "Save a Version…", "Versions…", "Start Diary Session…", "Diary…", "-",
            "Lock This Model (View Only)", "Pause Watching for Changes",
        ])
        XCTAssertEqual(titles(try submenu("Import", of: m.file)), ["Model or Project…", "MDF…", "From GitHub Repo…"])
        XCTAssertEqual(titles(m.edit), [
            "Undo", "Redo", "History…", "-", "Cut", "Copy", "Paste", "Select All", "-", "Add Component…",
        ])
        XCTAssertEqual(titles(m.view), [
            "Graph Canvas", "Code Editor", "Inspector / Tabs", "Components Panel (Open)", "-",
            "Layouts", "Reset Panel Layout", "-", "Fit the Graph", "Actual Size", "Tidy Inputs and Outputs", "-",
            "Model Diagnostics",
        ])
        XCTAssertEqual(titles(try submenu("Layouts", of: m.view)),
                       ["Graph Only", "Code + Graph", "Graph + Inspector", "Everything"])
    }

    /// Cut, Copy, Paste and Select All stay native: the responder chain, no page.
    func testTheStandardEditingItemsStayNative() {
        let native = menus().edit.items.filter { PageMenus.request(of: $0) == nil && !$0.isSeparatorItem }
        XCTAssertEqual(native.map(\.title), ["Cut", "Copy", "Paste", "Select All"])
        XCTAssertTrue(native.allSatisfy { $0.target == nil })
        XCTAssertEqual(native.map(\.keyEquivalent), ["x", "c", "v", "a"])
    }

    // MARK: Routing

    func testChoosingAnItemSendsItsCommand() throws {
        let m = menus()
        m.choose(try item(.save, in: m))
        m.choose(try submenu("Layouts", of: m.view).items[1])
        XCTAssertEqual(sent, [.init(command: .save), .init(command: .applyLayout, which: "code-graph")])
    }

    /// Every command is somewhere in the menus, or is one the app and Help
    /// menus, or the updater, send.
    func testEveryCommandHasAnItem() {
        let m = menus()
        let fixed = Set(m.items.compactMap { PageMenus.request(of: $0)?.command })
        let elsewhere: Set<Command> = [
            .restartPsyNeuView, .restartEngine, .openTutorials, .restartToUpdate,  // AppDelegate's
            .openRecent, .startWalkthrough, .stopWalkthrough,  // listed from the page's state
        ]
        XCTAssertEqual(fixed.union(elsewhere), Set(Command.allCases))
        XCTAssertTrue(fixed.isDisjoint(with: elsewhere))
    }

    func testTheScriptQuotesWhicheverItemWasChosen() {
        let path = "/models/it's \"odd\"\n.py"
        let script = SettingsBridge.pageCommandScript(.init(command: .openRecent, which: path))
        let literal = SettingsBridge.jsString(path)
        XCTAssertTrue(script.contains("[\"pnv:menu-open-recent\"] = \(literal);"), script)
        XCTAssertFalse(literal.contains("\n"))
        XCTAssertEqual(try JSONSerialization.jsonObject(with: Data(literal.utf8), options: .fragmentsAllowed) as? String, path)
    }

    // MARK: State

    func testItemsEnableTickAndNameThemselvesAsThePageSays() throws {
        let m = menus()
        context = page(["items": [
            "pnv:menu-save": ["enabled": true, "keys": "Mod+s"],
            "pnv:menu-save-copy": ["enabled": false],
            "pnv:menu-toggle-code": ["enabled": true, "checked": true, "keys": "Mod+2"],
            "pnv:menu-lock-model": ["enabled": true, "title": "Unlock This Model"],
            "pnv:menu-reset-model": ["enabled": true, "title": "Reset This Demo Model"],
        ]])
        open(m.file)
        open(m.view)
        XCTAssertTrue(m.validateMenuItem(try item(.save, in: m)))
        XCTAssertFalse(m.validateMenuItem(try item(.saveCopy, in: m)))
        XCTAssertFalse(m.validateMenuItem(try item(.versions, in: m)), "a command the page didn't list can't run")
        XCTAssertEqual(try item(.toggleCode, in: m).state, .on)
        XCTAssertEqual(try item(.toggleGraph, in: m).state, .off)
        XCTAssertEqual(try item(.lockModel, in: m).title, "Unlock This Model")
        XCTAssertFalse(try item(.resetModel, in: m).isHidden)
        XCTAssertEqual(try item(.resetModel, in: m).title, "Reset This Demo Model")
        XCTAssertTrue(try item(.developerTests, in: m).isHidden, "shown only in developer mode, as in the page")

        context = page(["items": [:] as [String: Any]])
        open(m.file)
        open(m.view)
        XCTAssertTrue(try item(.resetModel, in: m).isHidden)
        XCTAssertEqual(try item(.toggleCode, in: m).state, .off)
    }

    /// The diary's one row: Start, or Stop while a session records.
    func testTheDiaryRowIsStartOrStop() throws {
        let m = menus()
        func diary() -> [String] {
            open(m.file)
            return titles(m.file).filter { $0.contains("Diary") }
        }
        context = page(["items": ["pnv:menu-diary-start": ["enabled": true], "pnv:menu-diary": ["enabled": true]]])
        XCTAssertEqual(diary(), ["Start Diary Session…", "Diary…"])
        XCTAssertTrue(m.validateMenuItem(try item(.diaryStart, in: m)))

        context = page(["items": ["pnv:menu-diary-stop": ["enabled": true], "pnv:menu-diary": ["enabled": true]]])
        XCTAssertEqual(diary(), ["Stop Diary Session", "Diary…"])
        m.choose(try item(.diaryStop, in: m))
        XCTAssertEqual(sent, [.init(command: .diaryStop)])

        // A page from before the diary: there, but greyed out.
        context = page(["items": ["pnv:menu-save": ["enabled": true]]])
        XCTAssertEqual(diary(), ["Start Diary Session…", "Diary…"])
        XCTAssertFalse(m.validateMenuItem(try item(.diaryStart, in: m)))
        XCTAssertFalse(m.validateMenuItem(try item(.diary, in: m)))
    }

    func testRecentModelsAndWalkthroughsAreThePages() throws {
        let m = menus()
        let recent = try submenu("Open Recent", of: m.file)
        open(recent)
        XCTAssertEqual(titles(recent), ["No Recent Models"])
        XCTAssertNil(recent.items[0].action, "greyed out")

        context = page([
            "items": ["pnv:menu-stop-walkthrough": ["enabled": true]],
            "recent": [["which": "/m/a.py", "title": "a.py", "detail": "x/m"], ["title": "no path"]],
            "tutorials": [["title": "First Steps", "entries": [
                ["which": "one", "title": "1. One"], ["which": "two", "title": "2. Two", "checked": true],
            ]]],
        ])
        open(recent)
        XCTAssertEqual(titles(recent), ["a.py — x/m"])
        m.choose(recent.items[0])
        XCTAssertEqual(sent, [.init(command: .openRecent, which: "/m/a.py")])

        for _ in 0..<2 {  // opening it again doesn't pile them up
            open(m.tutorials)
            XCTAssertEqual(titles(m.tutorials), [
                "Tutorials and Walkthroughs…", "-", "First Steps", "-", "Stop the Current Walkthrough",
            ])
        }
        let steps = try submenu("First Steps", of: m.tutorials)
        XCTAssertEqual(steps.items.map(\.state), [.off, .on])
        m.choose(steps.items[0])
        XCTAssertEqual(sent.last, .init(command: .startWalkthrough, which: "one"))

        context = PageMenus.Context()
        open(m.tutorials)
        XCTAssertEqual(titles(m.tutorials), ["Tutorials and Walkthroughs…"])
    }

    /// PsyNeuView#772: the PsyNeuView and Help menus always have the list, and
    /// it is the Tutorials menu's.
    func testTheTutorialsSubmenusListWhatTheTutorialsMenuDoes() throws {
        let m = menus()
        for menu in [m.appTutorials, m.helpTutorials] {
            // No page yet: the way to the page's own list, which starts it.
            open(menu)
            XCTAssertEqual(titles(menu), ["Tutorials and Walkthroughs…"])
            XCTAssertTrue(m.validateMenuItem(menu.items[0]))
            m.choose(menu.items[0])
            XCTAssertEqual(sent.last, .init(command: .openTutorials))
        }
        context = page([
            "items": ["pnv:menu-start-walkthrough": ["enabled": true], "pnv:menu-stop-walkthrough": ["enabled": true]],
            "tutorials": [
                ["title": "First Steps", "entries": [["which": "one", "title": "1. One"], ["which": "two", "title": "2. Two", "checked": true]]],
                ["title": "Getting started", "entries": [["which": "demo", "title": "Demo"]]],
            ],
        ])
        open(m.tutorials)
        for menu in [m.appTutorials, m.helpTutorials] {
            for _ in 0..<2 {  // opening it again doesn't pile them up
                open(menu)
                XCTAssertEqual(titles(menu), ["First Steps", "Getting started", "-", "Stop the Current Walkthrough"])
            }
            XCTAssertEqual(titles(menu), Array(titles(m.tutorials).dropFirst(2)))
            let steps = try submenu("First Steps", of: menu)
            XCTAssertEqual(steps.items.map(\.state), [.off, .on])
            XCTAssertTrue(m.validateMenuItem(steps.items[0]))
            m.choose(steps.items[0])
            XCTAssertEqual(sent.last, .init(command: .startWalkthrough, which: "one"))
        }
    }

    /// The app's own Tutorials menu follows the page's setting, off by default.
    func testTheTutorialsMenuIsShownOnlyWhenThePageShowsIts() {
        let m = menus()
        func shown(_ c: PageMenus.Context) -> Bool {
            context = c
            m.followTutorialsSetting()
            return !m.tutorialsItem.isHidden
        }
        XCTAssertTrue(m.tutorialsItem.isHidden, "hidden until a page says otherwise")
        XCTAssertFalse(shown(.init()))
        XCTAssertFalse(shown(page(["items": [:], "showTutorialsMenu": false])))
        XCTAssertTrue(shown(page(["items": [:], "showTutorialsMenu": true])))
        XCTAssertTrue(shown(.init(serverRunning: true, hasWindow: true)), "a page that is loading changes nothing")
        XCTAssertFalse(shown(page(["items": [:], "showTutorialsMenu": false])))
        XCTAssertTrue(shown(page(["items": [:]])), "a page from before the setting always has its own")
    }

    func testStateIsReadLeniently() {
        XCTAssertNil(PageMenuState(nil))
        XCTAssertNil(PageMenuState(["recent": []]))
        let state = PageMenuState([
            "items": ["pnv:menu-save": ["enabled": true], "pnv:menu-of-the-future": ["enabled": true], "pnv:menu-undo": "odd"],
            "unsaved": NSNull(), "textField": true,
        ])
        XCTAssertEqual(state?.items, [.save: .init(enabled: true)])
        XCTAssertNil(state?.unsaved)
        XCTAssertEqual(state?.textField, true)
    }

    // MARK: Falling back

    func testWithNoPageOnlyWhatCanOpenOneIsOffered() {
        func enabled(_ c: PageMenus.Context) -> Set<Command> {
            Set(Command.allCases.filter { PageMenus.isEnabled($0, in: c) })
        }
        // The server is down, or still starting.
        XCTAssertEqual(enabled(.init()), [])
        XCTAssertEqual(enabled(.init(hasWindow: true)), [])
        // Up, with every window closed: these open one first.
        XCTAssertEqual(enabled(.init(serverRunning: true)), [.newModel, .openFromPath])
        // A page still loading, or a PsyNeuView from before #110: it never said.
        XCTAssertEqual(enabled(.init(serverRunning: true, hasWindow: true)), [])
        // A question or a file panel is on the window.
        var asking = page(["items": ["pnv:menu-save": ["enabled": true]]])
        XCTAssertEqual(enabled(asking), [.save])
        asking.sheetOpen = true
        XCTAssertEqual(enabled(asking), [])
    }

    /// Only what makes sense late is held for a page that is still loading.
    func testWhatWaitsForAPage() {
        XCTAssertEqual(Command.allCases.filter(\.waitsForPage),
                       [.restartPsyNeuView, .restartEngine, .openTutorials, .restartToUpdate, .newModel, .openFromPath])
    }

    func testUndoIsTheModelsOutsideTextAndTheTextsInside() {
        let says: [String: Any] = ["pnv:menu-undo": ["enabled": true], "pnv:menu-redo": ["enabled": false]]
        var c = page(["items": says])
        XCTAssertTrue(PageMenus.isEnabled(.undo, in: c))
        c.canRedoText = true
        XCTAssertFalse(PageMenus.isEnabled(.redo, in: c), "text elsewhere has nothing to do with it")

        // In one of the page's text fields: whether the field has typing to undo.
        c = page(["items": says, "textField": true])
        XCTAssertFalse(PageMenus.isEnabled(.undo, in: c))
        c.canUndoText = true
        XCTAssertTrue(PageMenus.isEnabled(.undo, in: c))

        // In a sheet or another of the app's windows; with an older page; with none.
        for var c in [
            { var c = self.page(["items": says]); c.nativeFocus = true; return c }(),
            PageMenus.Context(serverRunning: true, hasWindow: true),
            PageMenus.Context(),
        ] {
            XCTAssertFalse(PageMenus.isEnabled(.undo, in: c))
            c.canUndoText = true
            XCTAssertTrue(PageMenus.isEnabled(.undo, in: c))
        }
    }

    // MARK: Keys

    func testKeysReadAsThePageWritesThem() {
        XCTAssertEqual(PageMenus.binding(from: "Mod+s"), .init("s"))
        XCTAssertEqual(PageMenus.binding(from: "Mod+Shift+z"), .init("z", [.command, .shift]))
        XCTAssertEqual(PageMenus.binding(from: "Mod+Ctrl+Opt+K"), .init("k", [.command, .control, .option]))
        XCTAssertNil(PageMenus.binding(from: "Escape"))
        XCTAssertNil(PageMenus.binding(from: ""))
    }

    /// A key press as the keyboard makes one. Built from a CGEvent: AppKit
    /// matches an NSEvent made by hand loosely, ⌘S to a ⇧⌘S item included.
    private func press(_ key: CGKeyCode, shift: Bool = false) throws -> NSEvent {
        let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: true))
        event.flags = shift ? [.maskCommand, .maskShift] : .maskCommand
        return try XCTUnwrap(NSEvent(cgEvent: event))
    }

    private enum Key { static let s: CGKeyCode = 1, z: CGKeyCode = 6, nine: CGKeyCode = 25, o: CGKeyCode = 31, n: CGKeyCode = 45 }

    /// The page gets its keys first and has its own rules for them. What it
    /// passes on must not then be run by the menu, except for Undo and Redo
    /// and the three keys the page has no shortcut for.
    func testTheMenuLeavesThePagesKeysAlone() throws {
        _ = NSApplication.shared  // AppKit runs a menu key's action through it
        let m = menus()
        let bar = MainMenu()
        bar.pageMenus = m
        for menu in [m.file, m.edit, m.view] {
            let item = NSMenuItem()
            item.submenu = menu
            bar.addItem(item)
        }
        context = page(["items": [
            "pnv:menu-save": ["enabled": true, "keys": "Mod+s"],
            "pnv:menu-fit-graph": ["enabled": true, "keys": "Mod+9"],
            "pnv:menu-undo": ["enabled": true, "keys": "Mod+z"],
            "pnv:menu-redo": ["enabled": true, "keys": "Mod+Shift+z"],
            "pnv:menu-new-model": ["enabled": true],
            "pnv:menu-open-from-path": ["enabled": true],
            "pnv:menu-save-copy": ["enabled": true],
        ]])
        for menu in [m.file, m.edit, m.view] { open(menu) }
        XCTAssertEqual(try item(.save, in: m).keyEquivalent, "s", "shown beside the item")

        XCTAssertFalse(bar.performKeyEquivalent(with: try press(Key.s)))
        XCTAssertFalse(bar.performKeyEquivalent(with: try press(Key.nine)))
        XCTAssertEqual(sent, [])
        XCTAssertEqual(try item(.save, in: m).keyEquivalent, "s", "and shown again after")

        for (key, shift) in [(Key.z, false), (Key.z, true), (Key.n, false), (Key.o, false), (Key.s, true)] {
            XCTAssertTrue(bar.performKeyEquivalent(with: try press(key, shift: shift)))
        }
        XCTAssertEqual(sent.map(\.command), [.undo, .redo, .newModel, .openFromPath, .saveCopy])
    }

    func testAKeyChangedInSettingsShowsOnTheItem() throws {
        let m = menus()
        context = page(["items": ["pnv:menu-save": ["enabled": true, "keys": "Mod+Shift+k"]]])
        open(m.file)
        let save = try item(.save, in: m)
        XCTAssertEqual(save.keyEquivalent, "k")
        XCTAssertEqual(save.keyEquivalentModifierMask, [.command, .shift])
        // The app's own key for New Model stays with no word from the page.
        XCTAssertEqual(try item(.newModel, in: m).keyEquivalent, "n")
    }
}
