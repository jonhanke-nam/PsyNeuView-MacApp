import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WebKit

/// A SwiftUI view that embeds a WKWebView to display the PsyNeuView frontend.
/// This makes the app self-contained — no external browser needed.
struct AppWindowView: NSViewRepresentable {
    let url: URL
    /// The app's side of the `pnvSettings` bridge (#200). Nil leaves the
    /// bridge out, and the page shows no Mac app section.
    var settingsHost: AppSettingsHost? = nil
    /// Open PsyNeuView's Settings once the page has loaded: ⌘, pressed while
    /// no app window was open (#200).
    var openSettingsOnLoad = false
    /// Open the page's Help ▸ Keyboard Shortcuts once it has loaded: asked for
    /// from the Help menu while no app window was open (PsyNeuView#292).
    var openShortcutsOnLoad = false
    /// Open the page's Settings ▸ About once it has loaded: About PsyNeuView
    /// chosen while no app window was open (#121).
    var openAboutOnLoad = false
    /// Page commands chosen from a native menu while no app window was open
    /// (PsyNeuView#729), run once the page has loaded.
    var pageCommandsOnLoad: Set<SettingsBridge.PageRequest> = []
    /// The app's store of the page's own preferences (#218). Nil leaves the
    /// page's `localStorage` alone, as before.
    var pagePreferences: PagePreferencesStore? = nil
    /// Opens another PsyNeuView window for the page (PsyNeuView#172). Nil
    /// leaves the bridge out, and the page doesn't offer one.
    var openWindow: ((URL) -> Void)? = nil
    /// The AI assistant's page secret (PsyNeuView#381), put into the page's
    /// `sessionStorage` before its scripts run. Nil leaves it out, and the
    /// page's assistant settings say they can't be used from this window.
    var pageSecret: String? = PageSecret.current

    func makeNSView(context: Context) -> WKWebView {
        makeWebView(context.coordinator)
    }

    /// The app's web view, as every window gets it. Apart from `makeNSView`
    /// so a test can make the same one without a window (#135).
    func makeWebView(_ coordinator: Coordinator) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.preferences.setValue(true, forKey: "developerExtrasEnabled")

        // Allow localhost network access
        config.preferences.setValue(true, forKey: "allowFileAccessFromFileURLs")

        // File bridge: the frontend's Open / Save-As flows need real absolute
        // filesystem paths (the backend operates on paths on disk), which
        // <input type="file"> can never provide inside WKWebView, and its
        // Show in Finder buttons need Finder. The frontend capability-detects
        // window.webkit.messageHandlers.pnvFile and falls back to typed-path
        // prompts on plain web. postMessage returns a Promise that resolves
        // with the reply object; see FileBridge for the contract.
        config.userContentController.addScriptMessageHandler(
            coordinator, contentWorld: .page, name: FileBridge.handlerName)
        // Settings bridge (#200): the Mac app section of PsyNeuView's Settings
        // reads and writes the app's own settings through this. Same reply
        // pattern as pnvFile; see SettingsBridge for the contract.
        if settingsHost != nil {
            config.userContentController.addScriptMessageHandler(
                coordinator, contentWorld: .page, name: SettingsBridge.handlerName)
        }
        // Press-to-talk dictation (PsyNeuView#617): on-device speech to text,
        // streamed back as window events. See SpeechBridge for the contract.
        config.userContentController.addScriptMessageHandler(
            coordinator, contentWorld: .page, name: SpeechBridge.handlerName)
        // Page preferences (#218): before the page's own scripts run, seed
        // its localStorage with what the app kept (keys the page hasn't set
        // on this origin only), and have every later change to a PsyNeuView
        // key posted back as a pnvPrefs message. In the page's world, since
        // the page's own localStorage calls are what it wraps; main frame
        // only; no reply. See PagePreferences for the contract.
        if let store = pagePreferences {
            config.userContentController.addUserScript(WKUserScript(
                source: PagePreferences.userScript(seeding: store.entries),
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true))
            config.userContentController.add(
                coordinator, contentWorld: .page, name: PagePreferences.handlerName)
        }

        // The assistant's page secret (PsyNeuView#381): at document start,
        // main frame only, and only on the backend's own origin. Never sent
        // over HTTP; see PageSecret.
        coordinator.injectPageSecret(pageSecret, for: url, into: config.userContentController)

        // Another window for the page; see WindowBridge. No reply.
        if openWindow != nil {
            config.userContentController.add(
                coordinator, contentWorld: .page, name: WindowBridge.handlerName)
        }

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = coordinator
        webView.uiDelegate = coordinator
        webView.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) PsyNeuView/1.0"

        // Allow the web view to be inspected via Safari dev tools
        if #available(macOS 13.3, *) {
            webView.isInspectable = true
        }

        // View ▸ Zoom (#178). Every open window follows the one stored level.
        //
        // Pinch stays off (`allowsMagnification`) on purpose: WKWebView would
        // take the pinch gesture for itself, and the graph canvas already uses
        // pinch to zoom the graph.
        webView.pageZoom = WindowZoom.stored()
        coordinator.observeZoom(of: webView)
        coordinator.observeSettings(of: webView, openOnLoad: openSettingsOnLoad)
        coordinator.observeShortcuts(openOnLoad: openShortcutsOnLoad)
        coordinator.observeAbout(openOnLoad: openAboutOnLoad)
        coordinator.observePageCommands(pending: pageCommandsOnLoad)
        coordinator.observeUpdateCheck()

        webView.load(URLRequest(url: url))
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        // Only reload if the URL actually changed
        if webView.url != url {
            // A backend on a new port is a new origin: its page needs the secret too.
            context.coordinator.injectPageSecret(
                pageSecret, for: url, into: webView.configuration.userContentController)
            webView.load(URLRequest(url: url))
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(settingsHost: settingsHost, pagePreferences: pagePreferences, openWindow: openWindow)
    }

    class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate,
        WKScriptMessageHandlerWithReply, WKScriptMessageHandler
    {
        private weak var zoomedView: WKWebView?

        /// A file panel that is currently on screen.
        ///
        /// `NSOpenPanel.begin` presents a free-floating, modeless panel. Nothing
        /// stops a second call presenting another on top, and because they are
        /// not attached to the window there is no way to tell how many are
        /// stacked — dismissing one reveals the next, which reads as dialogs
        /// reopening themselves. Both panel paths here, the JS bridge and
        /// WKWebView's file input, go through this, so one cannot stack on the
        /// other either.
        private weak var filePanel: NSSavePanel?
        private var zoomObserver: NSObjectProtocol?
        /// Dictation for this window's page (PsyNeuView#617), made on first use.
        private var speechBridge: SpeechBridge?
        @MainActor private var speech: SpeechBridge {
            if let speechBridge { return speechBridge }
            let made = SpeechBridge(engine: AppleSpeechEngine()) { [weak self] script in
                self?.zoomedView?.evaluateJavaScript(script, completionHandler: nil)
            }
            speechBridge = made
            return made
        }
        private let settingsHost: AppSettingsHost?
        private var settingsObservers: [NSObjectProtocol] = []
        /// Whether the page has finished loading. ⌘, before then is held in
        /// `openSettingsPending` and delivered when it has (#200).
        private var pageLoaded = false
        /// How many times a page has begun to load: which page this is.
        private var pageLoads = 0
        private var openSettingsPending = false
        /// Help ▸ Keyboard Shortcuts before the page has loaded, the same way.
        private var openShortcutsPending = false
        /// About PsyNeuView before the page has loaded, the same way (#121).
        private var openAboutPending = false
        /// Page commands asked for before the page loaded (PsyNeuView#729).
        private var pageCommandsPending: Set<SettingsBridge.PageRequest> = []
        /// How this page says its menu items look (#110). Nil until it says, so
        /// always nil for a PsyNeuView from before it.
        private(set) var menuState: PageMenuState?
        private let pagePreferences: PagePreferencesStore?
        private let openWindow: ((URL) -> Void)?

        init(
            settingsHost: AppSettingsHost?, pagePreferences: PagePreferencesStore?,
            openWindow: ((URL) -> Void)?
        ) {
            self.settingsHost = settingsHost
            self.pagePreferences = pagePreferences
            self.openWindow = openWindow
        }

        // MARK: Page secret (PsyNeuView#381)

        /// Origins this window's page secret script already covers.
        private var secretOrigins: Set<String> = []

        /// Add the user script that hands `secret` to the page at `url`'s
        /// origin, once per origin.
        func injectPageSecret(_ secret: String?, for url: URL, into controller: WKUserContentController) {
            guard let secret, let origin = PageSecret.origin(of: url), !secretOrigins.contains(origin) else { return }
            secretOrigins.insert(origin)
            controller.addUserScript(WKUserScript(
                source: PageSecret.userScript(secret: secret, origin: origin),
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true))
        }

        // MARK: pnvPrefs (#218)

        /// A change the page made to one of its own localStorage keys. No
        /// reply: the page has already made the change; this only keeps it.
        func userContentController(
            _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
        ) {
            if message.name == WindowBridge.handlerName {
                if let url = WindowBridge.allowedURL(
                    body: message.body, isMainFrame: message.frameInfo.isMainFrame, page: message.webView?.url)
                {
                    MainActor.assumeIsolated { openWindow?(url) }
                }
                return
            }
            guard message.name == PagePreferences.handlerName, let store = pagePreferences else { return }
            let body = message.body
            MainActor.assumeIsolated {
                store.receive(body)
            }
        }

        func observeZoom(of webView: WKWebView) {
            zoomedView = webView
            zoomObserver = NotificationCenter.default.addObserver(
                forName: WindowZoom.didChange, object: nil, queue: .main
            ) { [weak self] _ in
                self?.zoomedView?.pageZoom = WindowZoom.stored()
            }
        }

        deinit {
            // A closing window closes its microphone.
            if let speechBridge { Task { @MainActor in speechBridge.cancelAll() } }
            if let zoomObserver { NotificationCenter.default.removeObserver(zoomObserver) }
            for observer in settingsObservers { NotificationCenter.default.removeObserver(observer) }
        }

        // MARK: Settings (#200)

        /// Follow ⌘, for this window, and changes made from any window.
        func observeSettings(of webView: WKWebView, openOnLoad: Bool) {
            openSettingsPending = openOnLoad
            let center = NotificationCenter.default
            settingsObservers.append(center.addObserver(
                forName: SettingsBridge.openRequested, object: nil, queue: .main
            ) { [weak self] note in
                guard let self, let view = self.zoomedView,
                      note.object == nil || (note.object as? NSWindow) === view.window
                else { return }
                self.openSettings()
            })
            guard settingsHost != nil else { return }
            settingsObservers.append(center.addObserver(
                forName: SettingsBridge.didChange, object: nil, queue: .main
            ) { [weak self] note in
                guard let self, self.pageLoaded,
                      let snapshot = note.userInfo?["snapshot"] as? [String: Any] else { return }
                self.zoomedView?.evaluateJavaScript(
                    SettingsBridge.eventScript(SettingsBridge.changedEvent, detail: snapshot),
                    completionHandler: nil)
            })
            // An update downloaded and installs on quit (#79): the page's quiet notice.
            settingsObservers.append(center.addObserver(
                forName: AppSettingsHost.updateReady, object: nil, queue: .main
            ) { [weak self] note in
                guard let self, self.pageLoaded,
                      let version = note.userInfo?["version"] as? String else { return }
                self.zoomedView?.evaluateJavaScript(
                    SettingsBridge.eventScript(AppUpdateWatch.readyEvent, detail: ["version": version]),
                    completionHandler: nil)
            })
            // Where an update's download is (#130).
            settingsObservers.append(center.addObserver(
                forName: AppSettingsHost.updateProgress, object: nil, queue: .main
            ) { [weak self] note in
                guard let self, self.pageLoaded,
                      let detail = note.userInfo?["detail"] as? [String: Any] else { return }
                self.zoomedView?.evaluateJavaScript(
                    SettingsBridge.updateProgressScript(detail), completionHandler: nil)
            })
        }

        /// Follow Help ▸ Keyboard Shortcuts for this window (PsyNeuView#292).
        /// No native window: the page shows its own reference, as it shows
        /// Settings for ⌘, (the thin-wrapper policy).
        func observeShortcuts(openOnLoad: Bool) {
            openShortcutsPending = openOnLoad
            settingsObservers.append(NotificationCenter.default.addObserver(
                forName: SettingsBridge.openShortcutsRequested, object: nil, queue: .main
            ) { [weak self] note in
                guard let self, let view = self.zoomedView,
                      note.object == nil || (note.object as? NSWindow) === view.window
                else { return }
                self.openShortcuts()
            })
        }

        /// Ask the page to open its Keyboard Shortcuts reference, now or once it has loaded.
        func openShortcuts() {
            guard pageLoaded, let view = zoomedView, !view.isLoading else {
                openShortcutsPending = true
                return
            }
            openShortcutsPending = false
            view.evaluateJavaScript(SettingsBridge.openShortcutsScript, completionHandler: nil)
        }

        /// Follow About PsyNeuView for this window (#121): the page's
        /// Settings ▸ About is the one home for About.
        func observeAbout(openOnLoad: Bool) {
            openAboutPending = openOnLoad
            settingsObservers.append(NotificationCenter.default.addObserver(
                forName: SettingsBridge.openAboutRequested, object: nil, queue: .main
            ) { [weak self] note in
                guard let self, let view = self.zoomedView,
                      note.object == nil || (note.object as? NSWindow) === view.window
                else { return }
                self.openAbout()
            })
        }

        /// Ask the page to open Settings ▸ About, now or once it has loaded.
        /// A loaded page that doesn't handle it (an older PsyNeuView) gets
        /// the native About instead.
        func openAbout() {
            guard pageLoaded, let view = zoomedView, !view.isLoading else {
                openAboutPending = true
                return
            }
            openAboutPending = false
            view.evaluateJavaScript(SettingsBridge.openAboutScript) { result, _ in
                guard (result as? Bool) != true else { return }
                NotificationCenter.default.post(name: SettingsBridge.aboutUnhandled, object: nil)
            }
        }

        /// Follow Check for Updates' results for this window (PsyNeuView#739):
        /// the page's update notice says them. A page that isn't loaded, or
        /// doesn't take them (a PsyNeuView from before), is reported as not
        /// handling it, and the app answers natively.
        func observeUpdateCheck() {
            settingsObservers.append(NotificationCenter.default.addObserver(
                forName: UpdateCheckReport.requested, object: nil, queue: .main
            ) { [weak self] note in
                guard let self, let view = self.zoomedView,
                      (note.object as? NSWindow) === view.window,
                      let result = note.userInfo?["result"] as? UpdateCheckReport.Result,
                      let done = note.userInfo?["done"] as? (Bool) -> Void
                else { return }
                guard self.pageLoaded, !view.isLoading else { return done(false) }
                view.evaluateJavaScript(
                    UpdateCheckReport.script(result, running: AppUpdateWatch.runningVersion)
                ) { handled, _ in
                    done((handled as? Bool) == true)
                }
            })
        }

        /// Follow the native menus' page commands for this window (PsyNeuView#729).
        func observePageCommands(pending: Set<SettingsBridge.PageRequest>) {
            pageCommandsPending = pending
            settingsObservers.append(NotificationCenter.default.addObserver(
                forName: SettingsBridge.pageCommandRequested, object: nil, queue: .main
            ) { [weak self] note in
                guard let self, let view = self.zoomedView,
                      note.object == nil || (note.object as? NSWindow) === view.window,
                      let raw = note.userInfo?["command"] as? String,
                      let command = SettingsBridge.PageCommand(rawValue: raw)
                else { return }
                self.runPageCommand(SettingsBridge.PageRequest(
                    command: command, which: note.userInfo?["which"] as? String))
            })
        }

        /// Send the page a command, now or, for one that can wait, once it has
        /// loaded. A page that doesn't take it gets the native fallback.
        func runPageCommand(_ request: SettingsBridge.PageRequest) {
            guard pageLoaded, let view = zoomedView, !view.isLoading else {
                if request.command.waitsForPage { pageCommandsPending.insert(request) } else { pageDidNotTake(request) }
                return
            }
            view.evaluateJavaScript(SettingsBridge.pageCommandScript(request)) { [weak self] result, _ in
                if (result as? Bool) != true { self?.pageDidNotTake(request) }
            }
        }

        private func pageDidNotTake(_ request: SettingsBridge.PageRequest) {
            NotificationCenter.default.post(
                name: SettingsBridge.pageCommandUnhandled, object: nil,
                userInfo: ["command": request.command.rawValue])
        }

        /// How long a page that has just loaded has to take a command that
        /// waited for it. A test shortens it.
        var lateCommandPatience: TimeInterval = 10

        /// Give a page that has just loaded a command that waited for it. It
        /// takes it once it has mounted, which can be a moment after it
        /// loaded; a page from before the command never does, and then the
        /// native thing happens. A restart to update asked for with every
        /// window closed used to end there without a word (PsyNeuView#767).
        private func sendToLoadedPage(_ request: SettingsBridge.PageRequest, _ view: WKWebView) {
            // Flag and event: the page reads the flag when it mounts.
            view.evaluateJavaScript(SettingsBridge.pageCommandScript(request), completionHandler: nil)
            checkTaken(request, view, load: pageLoads, until: Date().addingTimeInterval(lateCommandPatience))
        }

        private func checkTaken(
            _ request: SettingsBridge.PageRequest, _ view: WKWebView, load: Int, until deadline: Date
        ) {
            DispatchQueue.main.asyncAfter(deadline: .now() + min(0.5, lateCommandPatience)) { [weak self, weak view] in
                guard let self, let view else { return }
                // The page has loaded again, and can't say whether it had
                // taken the command: Restart PsyNeuView, for one, reloads it.
                // Only the question about restarting to update can be asked
                // twice without harm; the others end here.
                guard self.pageLoads == load else {
                    guard request.command == .restartToUpdate else { return }
                    if self.pageLoaded { self.sendToLoadedPage(request, view) } else { self.pageCommandsPending.insert(request) }
                    return
                }
                let givingUp = Date() >= deadline
                view.evaluateJavaScript(
                    SettingsBridge.pageCommandTakenScript(request, givingUp: givingUp)
                ) { [weak self] taken, _ in
                    guard let self, (taken as? Bool) != true else { return }
                    if givingUp, self.pageLoads == load {
                        self.pageDidNotTake(request)
                    } else {
                        self.checkTaken(request, view, load: load, until: deadline)
                    }
                }
            }
        }

        /// Ask the page to open Settings, now or once it has loaded.
        func openSettings() {
            guard pageLoaded, let view = zoomedView, !view.isLoading else {
                openSettingsPending = true
                return
            }
            openSettingsPending = false
            view.evaluateJavaScript(SettingsBridge.openSettingsScript, completionHandler: nil)
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            pageLoaded = false
            pageLoads += 1
            menuState = nil
        }

        private func handleSettingsMessage(
            _ body: Any, _ replyHandler: @escaping (Any?, String?) -> Void
        ) {
            guard let host = settingsHost else {
                replyHandler(nil, "pnvSettings: not available")
                return
            }
            MainActor.assumeIsolated {
                let outcome = SettingsBridge.handle(body, host: host)
                if let state = outcome.menuState { menuState = state }
                switch outcome.reply {
                case .success(let reply):
                    replyHandler(reply, nil)
                case .failure(let failure):
                    replyHandler(nil, failure.message)
                }
                if let body = body as? [String: Any], let op = body["op"] as? String,
                   SettingsBridge.broadcastOps.contains(op),
                   case .success = outcome.reply {
                    NotificationCenter.default.post(
                        name: SettingsBridge.didChange, object: nil,
                        userInfo: ["snapshot": SettingsBridge.snapshot(host)])
                }
                if let action = outcome.perform {
                    // After the reply, like a switch: restarting closes this window.
                    Task { @MainActor in host.perform(action) }
                }
                if let decision = outcome.switchTo {
                    // After the reply: switching closes this window.
                    Task { @MainActor in host.switchInstall(decision) }
                }
            }
        }

        // MARK: pnvFile bridge (jonhanke-nam/PsyNeuView-MacApp#28)
        //
        // The JS contract (open, saveAs, reveal) is documented on FileBridge.
        // The two panels are UI, so they stay here; reveal's decisions are
        // FileBridge's, and only the Finder call is made here.
        func userContentController(
            _ userContentController: WKUserContentController,
            didReceive message: WKScriptMessage,
            replyHandler: @escaping (Any?, String?) -> Void
        ) {
            if message.name == SettingsBridge.handlerName {
                handleSettingsMessage(message.body, replyHandler)
                return
            }
            if message.name == SpeechBridge.handlerName {
                let body = message.body, isMainFrame = message.frameInfo.isMainFrame
                MainActor.assumeIsolated { speech.handle(body: body, isMainFrame: isMainFrame, reply: replyHandler) }
                return
            }
            guard
                let body = message.body as? [String: Any],
                let op = body["op"] as? String
            else {
                replyHandler(nil, "pnvFile: message must be an object with an 'op' field")
                return
            }
            switch op {
            case "open":
                runBridgeOpenPanel(body, replyHandler)
            case "saveAs":
                runBridgeSavePanel(body, replyHandler)
            case "reveal":
                revealInFinder(body, replyHandler)
            case let op where PageExport.opNames.contains(op):
                let isMainFrame = message.frameInfo.isMainFrame
                MainActor.assumeIsolated { pageExport.handle(body, isMainFrame: isMainFrame, reply: replyHandler) }
            default:
                replyHandler(nil, "pnvFile: unknown op '\(op)'")
            }
        }

        /// Show in Finder (jonhanke-nam/PsyNeuView-archive#1295): select the file or
        /// folder in its parent folder. The reply goes back after Finder has
        /// been asked, so the page never shows a success Finder didn't get.
        private func revealInFinder(
            _ body: [String: Any], _ replyHandler: @escaping (Any?, String?) -> Void
        ) {
            let outcome = FileBridge.handleReveal(body: body) { path in
                FileManager.default.fileExists(atPath: path)
            }
            switch outcome.reply {
            case .success(let reply):
                if let url = outcome.reveal {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
                replyHandler(reply, nil)
            case .failure(let failure):
                replyHandler(nil, failure.message)
            }
        }

        private func contentTypes(from body: [String: Any]) -> [UTType]? {
            guard let exts = body["extensions"] as? [String], !exts.isEmpty else { return nil }
            let types = exts.compactMap { UTType(filenameExtension: $0.lowercased()) }
            return types.isEmpty ? nil : types
        }

        private func defaultDirectoryURL(from body: [String: Any]) -> URL? {
            guard let dir = body["defaultDir"] as? String, !dir.isEmpty else { return nil }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else {
                return nil
            }
            return URL(fileURLWithPath: dir, isDirectory: true)
        }

        private func runBridgeOpenPanel(
            _ body: [String: Any], _ replyHandler: @escaping (Any?, String?) -> Void
        ) {
            let panel = NSOpenPanel()
            let wantsDirectories = body["directories"] as? Bool ?? false
            panel.canChooseFiles = !wantsDirectories
            panel.canChooseDirectories = wantsDirectories
            panel.allowsMultipleSelection = false
            panel.canCreateDirectories = wantsDirectories
            if let message = body["message"] as? String { panel.message = message }
            if let types = contentTypes(from: body) { panel.allowedContentTypes = types }
            if let dir = defaultDirectoryURL(from: body) { panel.directoryURL = dir }

            // Already asking? Bring that panel forward instead of stacking a
            // second one, and answer this request straight away — leaving the
            // promise unresolved would hang the caller.
            if let existing = filePanel {
                existing.makeKeyAndOrderFront(nil)
                replyHandler(["path": NSNull()] as [String: Any], nil)
                return
            }
            filePanel = panel
            presentFilePanel(panel) { [weak self] response in
                self?.filePanel = nil
                let path = (response == .OK) ? panel.url?.path : nil
                replyHandler(["path": path ?? NSNull()] as [String: Any], nil)
            }
        }

        /// Show a panel as a sheet on the app window where there is one, so it
        /// is visually attached and window-modal rather than another floating
        /// window to find. Falls back to `begin` if no window is available.
        private func presentFilePanel(
            _ panel: NSSavePanel,
            _ done: @escaping (NSApplication.ModalResponse) -> Void
        ) {
            if let window = zoomedView?.window ?? NSApp.windows.first(where: { $0.isVisible }) {
                panel.beginSheetModal(for: window, completionHandler: done)
            } else {
                panel.begin(completionHandler: done)
            }
        }

        private func runBridgeSavePanel(
            _ body: [String: Any], _ replyHandler: @escaping (Any?, String?) -> Void
        ) {
            let panel = NSSavePanel()
            panel.canCreateDirectories = true
            if let message = body["message"] as? String { panel.message = message }
            if let name = body["defaultName"] as? String, !name.isEmpty {
                panel.nameFieldStringValue = name
            }
            if let types = contentTypes(from: body) {
                panel.allowedContentTypes = types
                // The frontend appends multi-part extensions like .mdf.yaml
                // itself; don't let the panel rewrite them.
                panel.allowsOtherFileTypes = true
            }
            if let dir = defaultDirectoryURL(from: body) { panel.directoryURL = dir }

            panel.begin { response in
                let path = (response == .OK) ? panel.url?.path : nil
                replyHandler(["path": path ?? NSNull()] as [String: Any], nil)
            }
        }

        // MARK: Exports (#135)

        /// Where an export goes. The app asks with the save panel; tests answer
        /// for the person.
        @MainActor var chooseExportDestination: PageExport.Choose?
        private var madePageExport: PageExport?
        /// The page's exports, made on first use. See PageExport.
        @MainActor private var pageExport: PageExport {
            if let madePageExport { return madePageExport }
            let made = PageExport(
                choose: { [weak self] name, done in
                    guard let self else { return done(nil) }
                    (self.chooseExportDestination ?? self.runExportPanel)(name, done)
                },
                tellUser: { [weak self] why in
                    guard let self, let view = self.zoomedView else { return }
                    self.presentPageAlert(
                        self.pageAlert(why, buttons: PageDialogs.alertButtons), in: view) { _ in }
                })
            madePageExport = made
            return made
        }

        @MainActor private func runExportPanel(_ name: String, _ done: @escaping @MainActor (URL?) -> Void) {
            if let existing = filePanel {
                existing.makeKeyAndOrderFront(nil)
                return done(nil)
            }
            let panel = NSSavePanel()
            panel.canCreateDirectories = true
            panel.isExtensionHidden = false
            if let type = UTType(filenameExtension: (name as NSString).pathExtension) {
                panel.allowedContentTypes = [type]
                panel.allowsOtherFileTypes = true
            }
            panel.nameFieldStringValue = name
            filePanel = panel
            presentFilePanel(panel) { [weak self] response in
                self?.filePanel = nil
                let chosen = response == .OK ? panel.url : nil
                MainActor.assumeIsolated { done(chosen) }
            }
        }

        // WKWebView swallows clicks on hidden <input type="file"> unless the host
        // app surfaces a native picker via this delegate method. Frontend features
        // like Toolbar → Import MDF... rely on it.
        func webView(
            _ webView: WKWebView,
            runOpenPanelWith parameters: WKOpenPanelParameters,
            initiatedByFrame frame: WKFrameInfo,
            completionHandler: @escaping ([URL]?) -> Void
        ) {
            let panel = NSOpenPanel()
            panel.canChooseFiles = true
            panel.canChooseDirectories = parameters.allowsDirectories
            panel.allowsMultipleSelection = parameters.allowsMultipleSelection
            panel.canCreateDirectories = false

            if let existing = filePanel {
                existing.makeKeyAndOrderFront(nil)
                completionHandler(nil)
                return
            }
            filePanel = panel
            presentFilePanel(panel) { [weak self] response in
                self?.filePanel = nil
                completionHandler(response == .OK ? panel.urls : nil)
            }
        }

        // The page's alert(), confirm() and prompt() (#243). WKWebView shows
        // none of them without these: confirm() answered false at once, so
        // "You have unsaved changes… Load anyway?" cancelled every open with
        // nothing on screen. Each completion handler is called exactly once.
        func webView(
            _ webView: WKWebView,
            runJavaScriptAlertPanelWithMessage message: String,
            initiatedByFrame frame: WKFrameInfo,
            completionHandler: @escaping () -> Void
        ) {
            let alert = pageAlert(message, buttons: PageDialogs.alertButtons)
            presentPageAlert(alert, in: webView) { _ in completionHandler() }
        }

        func webView(
            _ webView: WKWebView,
            runJavaScriptConfirmPanelWithMessage message: String,
            initiatedByFrame frame: WKFrameInfo,
            completionHandler: @escaping (Bool) -> Void
        ) {
            let alert = pageAlert(message, buttons: PageDialogs.confirmButtons)
            presentPageAlert(alert, in: webView) { response in
                completionHandler(PageDialogs.confirmResult(pressedFirstButton: response == .alertFirstButtonReturn))
            }
        }

        func webView(
            _ webView: WKWebView,
            runJavaScriptTextInputPanelWithPrompt prompt: String,
            defaultText: String?,
            initiatedByFrame frame: WKFrameInfo,
            completionHandler: @escaping (String?) -> Void
        ) {
            let alert = pageAlert(prompt, buttons: PageDialogs.confirmButtons)
            let field = NSTextField(string: defaultText ?? "")
            field.frame = NSRect(x: 0, y: 0, width: 300, height: 24)
            alert.accessoryView = field
            alert.window.initialFirstResponder = field
            presentPageAlert(alert, in: webView) { response in
                completionHandler(PageDialogs.promptResult(
                    pressedFirstButton: response == .alertFirstButtonReturn,
                    text: field.stringValue
                ))
            }
        }

        private func pageAlert(_ message: String, buttons: [String]) -> NSAlert {
            let alert = NSAlert()
            alert.messageText = PageDialogs.title
            alert.informativeText = message
            for title in buttons { alert.addButton(withTitle: title) }
            return alert
        }

        /// As a sheet on the app window, or on its own when the page has no
        /// window yet.
        private func presentPageAlert(
            _ alert: NSAlert, in webView: WKWebView,
            completion: @escaping (NSApplication.ModalResponse) -> Void
        ) {
            if let window = webView.window {
                alert.beginSheetModal(for: window, completionHandler: completion)
            } else {
                completion(alert.runModal())
            }
        }

        /// System Settings links (`x-apple.systempreferences:`) open in macOS;
        /// everything else loads as before. See SystemSettingsLinks.
        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            if let url = navigationAction.request.url, SystemSettingsLinks.opensInSystemSettings(url) {
                NSWorkspace.shared.open(url)
                decisionHandler(.cancel)
                return
            }
            // A `download` link is a file to save (#135). Allowed, it would open
            // in place of PsyNeuView.
            if navigationAction.shouldPerformDownload {
                let isMainFrame = navigationAction.sourceFrame.isMainFrame
                decisionHandler(MainActor.assumeIsolated { pageExport.policy(isMainFrame: isMainFrame) })
                return
            }
            decisionHandler(.allow)
        }

        func webView(
            _ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload
        ) {
            MainActor.assumeIsolated { pageExport.began(download) }
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            MainActor.assumeIsolated { pageExport.pageChanged() }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            pageLoaded = true
            if openSettingsPending {
                openSettingsPending = false
                webView.evaluateJavaScript(SettingsBridge.openSettingsScript, completionHandler: nil)
            }
            if openShortcutsPending {
                openShortcutsPending = false
                webView.evaluateJavaScript(SettingsBridge.openShortcutsScript, completionHandler: nil)
            }
            let waited = pageCommandsPending
            pageCommandsPending.removeAll()
            for request in waited { sendToLoadedPage(request, webView) }
            if openAboutPending {
                // Flag and event: the page may not have mounted yet, and reads
                // the flag when it does.
                openAboutPending = false
                webView.evaluateJavaScript(SettingsBridge.openAboutScript, completionHandler: nil)
            }
            // After the page loads, inject a script that retries the demos fetch.
            // The frontend's initial fetch may have failed silently if the backend
            // warm worker wasn't ready yet. This retry ensures demos load.
            let retryScript = """
            (function() {
                // Wait a moment for React to mount, then retry demos fetch
                setTimeout(function() {
                    fetch('/api/demos')
                        .then(function(r) { return r.json(); })
                        .then(function(data) {
                            if (data.demos && data.demos.length > 0) {
                                // Demos are available — reload the page to pick them up
                                // since we can't directly update React state from here
                                if (document.querySelector('[data-no-demos]') ||
                                    document.body.innerText.includes('No demos found')) {
                                    window.location.reload();
                                }
                            }
                        })
                        .catch(function() {
                            // Backend not ready yet, try again in 3 seconds
                            setTimeout(function() { window.location.reload(); }, 3000);
                        });
                }, 2000);
            })();
            """
            webView.evaluateJavaScript(retryScript, completionHandler: nil)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            // Retry on failure — the frontend may not be ready yet
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                if let url = webView.url {
                    webView.load(URLRequest(url: url))
                }
            }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            // Retry on provisional failure — common during startup
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                if let url = webView.url {
                    webView.load(URLRequest(url: url))
                }
            }
        }
    }
}
