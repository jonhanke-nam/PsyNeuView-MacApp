import AppKit
import Network
import WebKit
import XCTest
@testable import PsyNeuView

/// A page in the app's own web view (`AppWindowView.makeWebView`), served over
/// HTTP as PsyNeuView's is, with no window: nothing appears on screen (#135).
@MainActor
final class ExportPage {
    let coordinator: AppWindowView.Coordinator
    let webView: WKWebView
    private let listener: NWListener

    init(body: String = "", pageCommands: Set<SettingsBridge.PageRequest> = [], lateCommandPatience: TimeInterval = 10) async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let html = """
            <!doctype html><title>PsyNeuView</title><p id="model">unsaved model</p>
            <script>window.mark = Math.random().toString(36).slice(2);\(body)</script>
            """
        let listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { connection in
            connection.start(queue: .main)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { request, _, _, _ in
                // The app asks for the demos once a page has loaded, and
                // reloads a page whose server doesn't answer with JSON.
                let asksDemos = String(decoding: request ?? Data(), as: UTF8.self).hasPrefix("GET /api/demos")
                let page = Data((asksDemos ? "{\"demos\": []}" : html).utf8)
                var reply = Data(
                    "HTTP/1.1 200 OK\r\nContent-Type: \(asksDemos ? "application/json" : "text/html; charset=utf-8")\r\nContent-Length: \(page.count)\r\nConnection: close\r\n\r\n".utf8)
                reply.append(page)
                connection.send(content: reply, completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: .main)
        self.listener = listener
        try await ExportPage.wait("the test page's server") { listener.port != nil && listener.port != .any }

        let url = URL(string: "http://localhost:\(listener.port!.rawValue)/")!
        let view = AppWindowView(url: url, pageCommandsOnLoad: pageCommands, pageSecret: nil)
        coordinator = view.makeCoordinator()
        coordinator.lateCommandPatience = lateCommandPatience
        webView = view.makeWebView(coordinator)
        let web = webView
        try await ExportPage.wait("the page to load") {
            (try? await web.evaluateJavaScript("window.mark && document.readyState === 'complete'")) as? Bool == true
        }
    }

    func close() {
        webView.stopLoading()
        webView.navigationDelegate = nil
        listener.cancel()
    }

    @discardableResult
    func js(_ script: String) async throws -> Any? {
        // A closure result of `undefined` is an error to WebKit; make it null.
        try await webView.evaluateJavaScript("(() => { const r = (\(script)); return r === undefined ? null : r; })()")
    }

    /// What the page is now: its own mark (new on every load), address scheme and text.
    func state() async throws -> [String] {
        let text = try await js("[String(window.mark), location.protocol, document.body.innerText.trim()].join('\\n')") as? String
        return (text ?? "").components(separatedBy: "\n")
    }

    static func wait(
        _ what: String, seconds: Double = 20, until done: () async throws -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if try await done() { return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        struct TimedOut: Error { let what: String }
        throw TimedOut(what: what)
    }
}
