import AppKit

// The native File, Edit, View and Tutorials menus (#110). They mirror the
// page's menus and run the page's commands; the page says how each item looks.
// Nothing here decides what a command does, or when it can run: that is
// PsyNeuView's (utils/macMenuCommands.ts and utils/macMenuState.ts).

extension SettingsBridge {
    /// Native menu items that run the page's own commands (PsyNeuView#729,
    /// #110). Each is a window event the page listens for (its
    /// `utils/macMenuCommands.ts`), delivered like ⌘,.
    ///
    /// Restart PsyNeuView goes this way so that the page can ask about unsaved
    /// changes first; it then calls `restartPsyNeuView`.
    enum PageCommand: String, CaseIterable, Sendable {
        case restartPsyNeuView = "pnv:restart-psyneuview"
        case restartEngine = "pnv:restart-engine"
        case openTutorials = "pnv:open-tutorials"
        /// The update is ready and the person asked to restart (#130): the
        /// page asks about unsaved work, then calls `installAndRelaunch`.
        case restartToUpdate = "pnv:restart-to-update"
        // File
        case newModel = "pnv:menu-new-model"
        case openFromPath = "pnv:menu-open-from-path"
        case openCatalogs = "pnv:menu-open-catalogs"
        case openRecent = "pnv:menu-open-recent"
        case importModel = "pnv:menu-import-model"
        case importMDF = "pnv:menu-import-mdf"
        case importGitHub = "pnv:menu-import-github"
        case developerTests = "pnv:menu-developer-tests"
        case save = "pnv:menu-save"
        case saveCopy = "pnv:menu-save-copy"
        case saveVersion = "pnv:menu-save-version"
        case versions = "pnv:menu-versions"
        case diaryStart = "pnv:menu-diary-start"
        case diaryStop = "pnv:menu-diary-stop"
        case diary = "pnv:menu-diary"
        case resetModel = "pnv:menu-reset-model"
        case lockModel = "pnv:menu-lock-model"
        case pauseWatching = "pnv:menu-pause-watching"
        // Edit
        case undo = "pnv:menu-undo"
        case redo = "pnv:menu-redo"
        case history = "pnv:menu-history"
        case addComponent = "pnv:menu-add-component"
        // View
        case toggleGraph = "pnv:menu-toggle-graph"
        case toggleCode = "pnv:menu-toggle-code"
        case toggleBottom = "pnv:menu-toggle-bottom"
        case togglePalette = "pnv:menu-toggle-palette"
        case applyLayout = "pnv:menu-apply-layout"
        case resetPanels = "pnv:menu-reset-panels"
        case fitGraph = "pnv:menu-fit-graph"
        case actualSize = "pnv:menu-actual-size"
        case tidyInputsAndOutputs = "pnv:menu-tidy-io-rows"
        case diagnostics = "pnv:menu-diagnostics"
        // Tutorials
        case startWalkthrough = "pnv:menu-start-walkthrough"
        case stopWalkthrough = "pnv:menu-stop-walkthrough"

        /// Whether it can be asked for before a page has loaded and run once
        /// it has. The rest act on what is on screen, so a late one would be a
        /// surprise: they are dropped.
        var waitsForPage: Bool {
            switch self {
            case .restartPsyNeuView, .restartEngine, .openTutorials, .restartToUpdate, .newModel, .openFromPath:
                return true
            default: return false
            }
        }
    }

    /// A page command, and, for an item that stands for one of a list (a
    /// recent model, a layout, a walkthrough), which one.
    struct PageRequest: Hashable, Sendable {
        var command: PageCommand
        var which: String? = nil
    }

    /// Sets the request flag, sends the event, and evaluates to whether the
    /// page took it: it handles the command (`__pnvMenuHandles`; an older page
    /// doesn't) and didn't leave this one to the app (`__pnvMenuDeclined`;
    /// Undo, with the focus in a text field).
    static func pageCommandScript(_ request: PageRequest) -> String {
        let name = jsString(request.command.rawValue)
        let value = request.which.map(jsString) ?? "true"
        return "(window.__pnvMenuRequests = window.__pnvMenuRequests || {})[\(name)] = \(value); "
            + eventScript(request.command.rawValue)
            + " !!(window.__pnvMenuHandles || {})[\(name)] && !(window.__pnvMenuDeclined || {})[\(name)];"
    }

    /// Any text as a JavaScript string literal: JSON's, which JavaScript reads.
    static func jsString(_ s: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: s, options: [.fragmentsAllowed]),
              let json = String(data: data, encoding: .utf8) else { return "\"\"" }
        return json
    }
}

/// What the page last said its menu items look like: the `menuState` message's
/// `state` (PsyNeuView's `utils/macMenuState.ts`). Read leniently: a part this
/// app doesn't know, or that is malformed, is left out rather than refused.
struct PageMenuState: Equatable, Sendable {
    struct Item: Equatable, Sendable {
        var enabled: Bool
        var checked = false
        var title: String? = nil
        var keys: String? = nil
    }
    struct Entry: Equatable, Sendable {
        var which: String
        var title: String
        var detail: String? = nil
        var checked = false
    }
    struct Group: Equatable, Sendable {
        var title: String
        var entries: [Entry]
    }

    var items: [SettingsBridge.PageCommand: Item] = [:]
    var recent: [Entry] = []
    var tutorials: [Group] = []
    /// Whether the app shows a Tutorials menu of its own, as the page's toolbar
    /// does (PsyNeuView#772). Nil from a page from before that, whose toolbar
    /// always has one.
    var showTutorialsMenu: Bool? = nil
    /// The focus is in one of the page's text fields, whose typing has its own undo.
    var textField = false
    /// The open model's file name, while it has unsaved changes.
    var unsaved: String? = nil

    init() {}

    /// Nil when it isn't a state at all.
    init?(_ body: Any?) {
        guard let body = body as? [String: Any], let items = body["items"] as? [String: Any] else { return nil }
        for (name, value) in items {
            guard let command = SettingsBridge.PageCommand(rawValue: name),
                  let value = value as? [String: Any], let enabled = value["enabled"] as? Bool else { continue }
            self.items[command] = Item(
                enabled: enabled, checked: value["checked"] as? Bool ?? false,
                title: value["title"] as? String, keys: value["keys"] as? String)
        }
        recent = Self.entries(body["recent"])
        tutorials = (body["tutorials"] as? [[String: Any]] ?? []).compactMap { group in
            guard let title = group["title"] as? String else { return nil }
            let entries = Self.entries(group["entries"])
            return entries.isEmpty ? nil : Group(title: title, entries: entries)
        }
        showTutorialsMenu = body["showTutorialsMenu"] as? Bool
        textField = body["textField"] as? Bool ?? false
        unsaved = body["unsaved"] as? String
    }

    private static func entries(_ value: Any?) -> [Entry] {
        (value as? [[String: Any]] ?? []).compactMap { entry in
            guard let which = entry["which"] as? String, let title = entry["title"] as? String else { return nil }
            return Entry(which: which, title: title, detail: entry["detail"] as? String,
                         checked: entry["checked"] as? Bool ?? false)
        }
    }
}

/// Builds the menus, keeps them looking as the page says, and sends what is
/// chosen. It knows nothing of windows or servers: `context` says what there
/// is now and `send` delivers, so it can be tested with neither.
@MainActor
final class PageMenus: NSObject, NSMenuDelegate, NSMenuItemValidation {
    typealias Command = SettingsBridge.PageCommand
    typealias Request = SettingsBridge.PageRequest

    /// Posted when a page says how its menu items look now.
    static let stateDidChange = Notification.Name("PsyNeuView.pageMenuStateDidChange")

    /// What decides whether an item can be chosen.
    struct Context {
        /// What the page in front last said; nil with no page, one that is
        /// still loading, or one from before #110.
        var state: PageMenuState? = nil
        var serverRunning = false
        var hasWindow = false
        /// A sheet (a file panel, one of the page's questions) is on the window.
        var sheetOpen = false
        /// The focus is in something of the app's own: a sheet, or a window
        /// that isn't PsyNeuView's. Undo there is that text's.
        var nativeFocus = false
        /// Whether the focused text has typing to undo or redo.
        var canUndoText = false
        var canRedoText = false
    }

    var context: () -> Context
    var send: (Request) -> Void
    /// The app's own items in these menus, brought up to date with the rest.
    var willShow: ((NSMenu) -> Void)?

    let file = NSMenu(title: "File")
    let edit = NSMenu(title: "Edit")
    let view = NSMenu(title: "View")
    /// The app's own Tutorials menu, hidden unless the page shows its own
    /// (PsyNeuView#772), and the Tutorials submenus of the PsyNeuView and Help
    /// menus, which are always there. One list fills all three.
    let tutorials = NSMenu(title: "Tutorials")
    let appTutorials = NSMenu(title: "Tutorials")
    let helpTutorials = NSMenu(title: "Tutorials")
    /// The Tutorials menu's item in the menu bar.
    let tutorialsItem = NSMenuItem()
    private let recent = NSMenu(title: "Open Recent")
    /// Every fixed item that is a page command.
    private(set) var items: [NSMenuItem] = []
    /// Where the walkthroughs go in the Tutorials menu: after this many items.
    private var tutorialsHead = 0
    private var matchingAKey = false

    /// The layouts of the page's View ▸ Layouts (LAYOUT_PRESETS in its Toolbar).
    static let layouts = [
        (id: "graph", title: "Graph Only"), (id: "code-graph", title: "Code + Graph"),
        (id: "graph-inspector", title: "Graph + Inspector"), (id: "everything", title: "Everything"),
    ]

    init(context: @escaping () -> Context = { Context() }, send: @escaping (Request) -> Void = { _ in }) {
        self.context = context
        self.send = send
        super.init()
        for menu in [file, edit, view, tutorials, appTutorials, helpTutorials, recent] { menu.delegate = self }
        tutorialsItem.submenu = tutorials
        // Until a page says otherwise; showing it later adds to the bar,
        // where taking it away would move what someone is reaching for.
        tutorialsItem.isHidden = true
        buildFile()
        buildEdit()
        buildView()
    }

    // MARK: The menus, in the page's order

    private func buildFile() {
        add("New Model…", .newModel, to: file, binding: MenuShortcuts.newModel)
        add("Open from Path…", .openFromPath, to: file, binding: MenuShortcuts.openModel)
        add("Open from a Catalog…", .openCatalogs, to: file)
        file.addItem(withTitle: "Open Recent", action: nil, keyEquivalent: "").submenu = recent
        file.addItem(.separator())
        let importMenu = NSMenu(title: "Import")
        add("Model or Project…", .importModel, to: importMenu)
        add("MDF…", .importMDF, to: importMenu)
        add("From GitHub Repo…", .importGitHub, to: importMenu)
        file.addItem(withTitle: "Import", action: nil, keyEquivalent: "").submenu = importMenu
        add("Developer / Tests…", .developerTests, to: file)
        file.addItem(.separator())
        add("Save", .save, to: file)
        add("Save a Copy as…", .saveCopy, to: file, binding: MenuShortcuts.saveCopy)
        add("Save a Version…", .saveVersion, to: file)
        add("Versions…", .versions, to: file)
        add("Start Diary Session…", .diaryStart, to: file)
        add("Stop Diary Session", .diaryStop, to: file)
        add("Diary…", .diary, to: file)
        add("Reset This Model", .resetModel, to: file)
        file.addItem(.separator())
        add("Lock This Model (View Only)", .lockModel, to: file)
        add("Pause Watching for Changes", .pauseWatching, to: file)
        refresh(file)
    }

    /// Cut, Copy, Paste and Select All have nil targets on purpose: they
    /// travel the responder chain to whatever is focused, which for us is the
    /// WKWebView. Hard-wiring them would break the moment focus moved.
    private func buildEdit() {
        add("Undo", .undo, to: edit, binding: MenuShortcuts.undo)
        add("Redo", .redo, to: edit, binding: MenuShortcuts.redo)
        add("History…", .history, to: edit)
        edit.addItem(.separator())
        for (title, action, binding) in [
            ("Cut", #selector(NSText.cut(_:)), MenuShortcuts.cut),
            ("Copy", #selector(NSText.copy(_:)), MenuShortcuts.copy),
            ("Paste", #selector(NSText.paste(_:)), MenuShortcuts.paste),
            ("Select All", #selector(NSText.selectAll(_:)), MenuShortcuts.selectAll),
        ] {
            edit.addItem(withTitle: title, action: action, keyEquivalent: binding.key)
        }
        edit.addItem(.separator())
        add("Add Component…", .addComponent, to: edit)
        refresh(edit)
    }

    private func buildView() {
        add("Graph Canvas", .toggleGraph, to: view)
        add("Code Editor", .toggleCode, to: view)
        add("Inspector / Tabs", .toggleBottom, to: view)
        add("Components Panel (Open)", .togglePalette, to: view)
        view.addItem(.separator())
        let layoutsMenu = NSMenu(title: "Layouts")
        for layout in Self.layouts { add(layout.title, .applyLayout, which: layout.id, to: layoutsMenu) }
        view.addItem(withTitle: "Layouts", action: nil, keyEquivalent: "").submenu = layoutsMenu
        add("Reset Panel Layout", .resetPanels, to: view)
        view.addItem(.separator())
        add("Fit the Graph", .fitGraph, to: view)
        add("Actual Size", .actualSize, to: view)
        add("Tidy Inputs and Outputs", .tidyInputsAndOutputs, to: view)
        view.addItem(.separator())
        add("Model Diagnostics", .diagnostics, to: view)
        refresh(view)
    }

    /// Call once the app's own first items are in the Tutorials menu.
    func finishTutorials() {
        tutorialsHead = tutorials.items.count
        for menu in [tutorials, appTutorials, helpTutorials] { refresh(menu) }
    }

    /// Show or hide the Tutorials menu as the page in front says. With no page,
    /// or one still loading, it stays as it was.
    func followTutorialsSetting() {
        guard let state = context().state else { return }
        tutorialsItem.isHidden = !(state.showTutorialsMenu ?? true)
    }

    @discardableResult
    private func add(
        _ title: String, _ command: Command, which: String? = nil, to menu: NSMenu,
        binding: MenuShortcuts.Binding? = nil
    ) -> NSMenuItem {
        let item = row(title, Request(command: command, which: which))
        if let binding {
            item.keyEquivalent = binding.key
            item.keyEquivalentModifierMask = binding.modifiers
        }
        menu.addItem(item)
        items.append(item)
        return item
    }

    private func row(_ title: String, _ request: Request) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(choose(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = request
        return item
    }

    static func request(of item: NSMenuItem) -> Request? { item.representedObject as? Request }

    // MARK: Choosing

    @objc func choose(_ item: NSMenuItem) {
        if let request = Self.request(of: item) { send(request) }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard let request = Self.request(of: item) else { return true }
        // Always: without a page it says where the tutorials will be.
        if request.command == .openTutorials { return true }
        return Self.isEnabled(request.command, in: context())
    }

    /// Whether an item can be chosen. With a page, what the page says. Without
    /// one, only what makes sense on its own: New Model and Open from Path
    /// open a window first, when the server is up to fill it.
    static func isEnabled(_ command: Command, in c: Context) -> Bool {
        if command == .undo || command == .redo {
            let text = command == .undo ? c.canUndoText : c.canRedoText
            guard !c.nativeFocus, !c.sheetOpen, let state = c.state, !state.textField else { return text }
            return state.items[command]?.enabled ?? false
        }
        guard c.serverRunning, !c.sheetOpen else { return false }
        guard c.hasWindow else { return command == .newModel || command == .openFromPath }
        return c.state?.items[command]?.enabled ?? false
    }

    // MARK: Looking as the page says

    func menuNeedsUpdate(_ menu: NSMenu) {
        refresh(menu)
        willShow?(menu)
    }

    private func refresh(_ menu: NSMenu) {
        let state = context().state
        if menu === recent { return fillRecent(state) }
        if menu === tutorials { return fillTutorials(tutorials, after: tutorialsHead, state) }
        if menu === appTutorials || menu === helpTutorials { return fillTutorials(menu, after: 0, state) }
        for item in menu.items {
            guard let command = Self.request(of: item)?.command else { continue }
            let said = state?.items[command]
            item.state = said?.checked == true ? .on : .off
            switch command {
            case .resetModel, .developerTests:
                // In the page's menu only when they apply; likewise here.
                item.isHidden = said == nil
                if command == .resetModel { item.title = said?.title ?? "Reset This Model" }
            case .diaryStart:
                // One row, as in the page: Stop takes its place while a
                // session records.
                item.isHidden = said == nil && state?.items[.diaryStop] != nil
            case .diaryStop:
                item.isHidden = said == nil
            case .lockModel:
                item.title = said?.title ?? "Lock This Model (View Only)"
            default:
                break
            }
            showKey(of: item, command, said?.keys)
        }
    }

    /// The page's keys, as bound in its Settings. New Model…, Open from Path…
    /// and Save a Copy as… have none there; theirs are the app's.
    private func showKey(of item: NSMenuItem, _ command: Command, _ keys: String?) {
        if MenuShortcuts.claimedForThePage[command] != nil, keys == nil { return }
        if matchingAKey, Self.onlyShowsItsKey(command) {
            item.keyEquivalent = ""
            return
        }
        let binding = keys.flatMap(Self.binding(from:))
        item.keyEquivalent = binding?.key ?? ""
        if let binding { item.keyEquivalentModifierMask = binding.modifiers }
    }

    /// Whether the key beside an item is only a label. Save's and the View
    /// items' are: the page has those shortcuts itself, with its own rules for
    /// when they apply (never ⌘S from a rename box, say), and gets the key
    /// first. A menu that matched what the page passed on would break them.
    /// Undo and Redo do answer their key, for the text fields the page leaves
    /// to us.
    static func onlyShowsItsKey(_ command: Command) -> Bool {
        MenuShortcuts.claimedForThePage[command] == nil
    }

    /// Runs `match`, AppKit's search for an item with a key, with the keys
    /// that are only labels out of its way.
    func withoutPageKeys(_ match: () -> Bool) -> Bool {
        matchingAKey = true
        for menu in [file, edit, view] { refresh(menu) }
        defer {
            matchingAKey = false
            for menu in [file, edit, view] { refresh(menu) }
        }
        return match()
    }

    /// "Mod+Shift+z" (PsyNeuView's `formatBinding`) as a menu's key. Nil for a
    /// key a menu can't show.
    nonisolated static func binding(from spec: String) -> MenuShortcuts.Binding? {
        var parts = spec.split(separator: "+", omittingEmptySubsequences: true).map(String.init)
        guard let key = parts.popLast(), key.count == 1 else { return nil }
        var modifiers: NSEvent.ModifierFlags = []
        for part in parts {
            switch part {
            case "Mod": modifiers.insert(.command)
            case "Ctrl": modifiers.insert(.control)
            case "Opt": modifiers.insert(.option)
            case "Shift": modifiers.insert(.shift)
            default: return nil
            }
        }
        return MenuShortcuts.Binding(key.lowercased(), modifiers)
    }

    private func fillRecent(_ state: PageMenuState?) {
        recent.removeAllItems()
        for entry in state?.recent ?? [] {
            let detail = entry.detail.flatMap { $0.isEmpty ? nil : " — \($0)" } ?? ""
            let item = row(entry.title + detail, Request(command: .openRecent, which: entry.which))
            item.toolTip = entry.which
            recent.addItem(item)
        }
        if recent.items.isEmpty {
            // No action, so it is greyed out.
            recent.addItem(withTitle: "No Recent Models", action: nil, keyEquivalent: "")
        }
    }

    /// The walkthroughs the page has, by section, after the first `head` items.
    private func fillTutorials(_ tutorials: NSMenu, after head: Int, _ state: PageMenuState?) {
        while tutorials.items.count > head { tutorials.removeItem(at: head) }
        guard let groups = state?.tutorials, !groups.isEmpty else {
            // No page to list them yet: the submenus keep the way to the page's own.
            if head == 0 { tutorials.addItem(row("Tutorials and Walkthroughs…", Request(command: .openTutorials))) }
            return
        }
        if head > 0 { tutorials.addItem(.separator()) }
        for group in groups {
            let menu = NSMenu(title: group.title)
            for entry in group.entries {
                let item = row(entry.title, Request(command: .startWalkthrough, which: entry.which))
                item.state = entry.checked ? .on : .off
                menu.addItem(item)
            }
            let item = tutorials.addItem(withTitle: group.title, action: nil, keyEquivalent: "")
            item.submenu = menu
            // The section holding the running walkthrough says so.
            item.state = group.entries.contains(where: \.checked) ? .mixed : .off
        }
        tutorials.addItem(.separator())
        tutorials.addItem(row("Stop the Current Walkthrough", Request(command: .stopWalkthrough)))
    }
}

/// The app's menu bar. AppKit offers it a key only after the page has passed
/// on it; the keys that are only labels stay out of that search (see
/// `PageMenus.onlyShowsItsKey`). Overridden here, at the menu bar, because
/// AppKit asks it and not each menu.
@MainActor
final class MainMenu: NSMenu {
    var pageMenus: PageMenus?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard let pageMenus else { return super.performKeyEquivalent(with: event) }
        return pageMenus.withoutPageKeys { super.performKeyEquivalent(with: event) }
    }
}
