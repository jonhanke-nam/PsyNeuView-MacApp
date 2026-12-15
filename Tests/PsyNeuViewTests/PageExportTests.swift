import AppKit
import CryptoKit
import XCTest
@testable import PsyNeuView

/// Exports in the app's real web view (#135): each kind of file PsyNeuView
/// makes is saved whole where the person chose, and the page stays as it was.
/// Before #135 a JSON, CSV, Python or Markdown export opened over the page,
/// and a YAML or zip one reloaded it two seconds later.
@MainActor
final class PageExportTests: XCTestCase {
    private var folder: URL!
    /// The names the app offered to save, in order.
    private var asked: [String] = []
    private var page: ExportPage!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("exports-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        asked = []
        let helper = try String(contentsOf: Self.repo("Tests/Fixtures/exportFile.js"), encoding: .utf8)
        page = try await ExportPage(body: helper + Self.pageScript)
        choose { self.folder.appendingPathComponent($0) }
    }

    override func tearDown() async throws {
        page?.close()
        page = nil
        try? FileManager.default.removeItem(at: folder)
    }

    private static func repo(_ path: String) -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(path)
    }

    /// `current`: the page's helper. `older`: the page's code up to 0.6.28.
    private static let pageScript = """

        window.outcome = null;
        window.current = (name, contents, mime) => {
          outcome = null;
          PnvExport.exportFile(name, contents, mime).then(
            (o) => { outcome = JSON.stringify(o); }, (e) => { outcome = 'failed: ' + e.message; });
        };
        window.older = (name, contents, mime) => {
          const u = URL.createObjectURL(new Blob([contents], {type: mime}));
          const a = document.createElement('a'); a.href = u; a.download = name;
          document.body.appendChild(a); a.click(); a.remove(); URL.revokeObjectURL(u);
        };
        // The same bytes as Self.pattern(count).
        window.pattern = (n) => { const b = new Uint8Array(n); for (let i = 0; i < n; i++) b[i] = (i * 31 + (i >> 8)) & 255; return b; };
        """

    private static func pattern(_ count: Int) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ ($0 >> 8)) })
    }

    /// Answer the save panel with this, for the person.
    private func choose(_ answer: @escaping (String) -> URL?) {
        page.coordinator.chooseExportDestination = { [weak self] name, done in
            self?.asked.append(name)
            done(answer(name))
        }
    }

    private func outcome() async throws -> [String: String] {
        let web = page!
        try await ExportPage.wait("the export's outcome") { try await web.js("outcome") is String }
        let text = try await page.js("outcome") as? String ?? ""
        if text.hasPrefix("failed: ") { return ["failed": text] }
        return try JSONDecoder().decode([String: String].self, from: Data(text.utf8))
    }

    /// Longer than the two seconds after which a failed load reloads the page.
    private func assertPageUnchanged(
        _ before: [String], file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        try await Task.sleep(nanoseconds: 2_600_000_000)
        let now = try await page.state()
        XCTAssertEqual(now, before, "the page changed", file: file, line: line)
        XCTAssertEqual(now.last, "unsaved model", file: file, line: line)
    }

    private struct Kind { let name, mime, text: String }
    /// Every export the page has, with the type each is made with.
    private let kinds = [
        Kind(name: "stroop.run.2026-12-15T10-00-00-000Z.json", mime: "application/json", text: "{\"a\": [1, 0]}"),
        Kind(name: "stroop.run.2026-12-15T10-00-00-000Z.yaml", mime: "application/yaml", text: "a: [1, 0]\n"),
        Kind(name: "stroop.results.2026-12-15T10-00-00-000Z.csv", mime: "text/csv", text: "trial,output\n0,é\n"),
        Kind(name: "stroop.weights.csv", mime: "text/csv", text: "a,b\n"),
        Kind(name: "stroop.weights.yaml", mime: "application/yaml", text: "weights: {}\n"),
        Kind(name: "my_trials.csv", mime: "text/csv", text: "input\n1\n"),
        Kind(name: "stroop.py", mime: "text/x-python", text: "import psyneulink as pnl\n"),
        Kind(name: "stroop.mdf.yaml", mime: "application/x-yaml", text: "stroop: {}\n"),
        Kind(name: "stroop.mdf.json", mime: "application/json", text: "{}"),
        Kind(name: "psyneuview-diagnostics-2026-12-15T10-00-00.json", mime: "application/json", text: "{\"version\": 1}"),
        Kind(name: "diary-2026-12-15-notes.md", mime: "text/markdown", text: "# Notes\n\n> naïve 模型\n"),
    ]

    func testEachTextExportIsSavedWholeAndThePageStays() async throws {
        let before = try await page.state()
        for kind in kinds {
            let text = String(decoding: try JSONEncoder().encode(kind.text), as: UTF8.self)
            try await page.js("current('\(kind.name)', \(text), '\(kind.mime)')")
            let out = try await outcome()
            XCTAssertEqual(out["status"], "saved", "\(kind.name): \(out)")
            XCTAssertEqual(out["name"], kind.name)
            XCTAssertEqual(out["path"], folder.appendingPathComponent(kind.name).path)
            XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent(kind.name), encoding: .utf8), kind.text)
        }
        XCTAssertEqual(asked, kinds.map(\.name))
        try await assertPageUnchanged(before)
    }

    /// A PsyNeuView from before the helper only clicks the link, and lets go
    /// of the file at once.
    func testAnOlderPagesExportsAreSavedToo() async throws {
        let before = try await page.state()
        for kind in kinds {
            let text = String(decoding: try JSONEncoder().encode(kind.text), as: UTF8.self)
            let file = folder.appendingPathComponent(kind.name)
            try await page.js("older('\(kind.name)', \(text), '\(kind.mime)')")
            try await ExportPage.wait(kind.name) { FileManager.default.fileExists(atPath: file.path) }
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), kind.text)
        }
        try await assertPageUnchanged(before)
    }

    /// A .pnlproject or a hand-in zip, and a file far larger than either, from
    /// both pages. The person takes a while to answer the panel.
    func testBinaryAndLargeFilesArriveByteForByte() async throws {
        let before = try await page.state()
        for (call, name, count) in [
            ("current", "stroop.pnlproject", 70_001), ("current", "big.zip", 60_000_000), ("older", "older.zip", 5_000_001),
        ] {
            page.coordinator.chooseExportDestination = { name, done in
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    MainActor.assumeIsolated { done(self.folder.appendingPathComponent(name)) }
                }
            }
            let file = folder.appendingPathComponent(name)
            try await page.js("\(call)('\(name)', new Blob([pattern(\(count))], {type: 'application/zip'}), 'application/zip')")
            try await ExportPage.wait(name, seconds: 60) { FileManager.default.fileExists(atPath: file.path) }
            XCTAssertEqual(
                SHA256.hash(data: try Data(contentsOf: file)), SHA256.hash(data: Self.pattern(count)), name)
        }
        try await assertPageUnchanged(before)
    }

    func testCancelWritesNothingAndTheNextExportWorks() async throws {
        let before = try await page.state()
        choose { _ in nil }
        for name in ["a.json", "a.zip"] {
            try await page.js("current('\(name)', '{}', '\(name == "a.json" ? "application/json" : "application/zip")')")
            let out = try await outcome()
            XCTAssertEqual(out, ["status": "canceled"])
        }
        try await page.js("older('b.csv', '1', 'text/csv')")
        try await ExportPage.wait("the panel") { self.asked.count == 3 }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
        try await assertPageUnchanged(before)

        choose { self.folder.appendingPathComponent($0) }
        try await page.js("current('c.csv', '1', 'text/csv')")
        let out = try await outcome()
        XCTAssertEqual(out["status"], "saved")
    }

    func testAFailureIsToldInWordsAndLeavesWhatWasThere() async throws {
        let before = try await page.state()
        // A folder has the name.
        let taken = folder.appendingPathComponent("taken.csv")
        try FileManager.default.createDirectory(at: taken, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: taken.appendingPathComponent("inside"))
        try await page.js("current('taken.csv', '1', 'text/csv')")
        var out = try await outcome()
        XCTAssertTrue(out["failed"]?.contains("taken.csv couldn't be saved in ") == true, "\(out)")
        XCTAssertEqual(try String(contentsOf: taken.appendingPathComponent("inside"), encoding: .utf8), "keep")

        // A folder that can't be written to, holding an earlier export.
        let locked = folder.appendingPathComponent("locked")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        let earlier = locked.appendingPathComponent("a.csv")
        try Data("earlier".utf8).write(to: earlier)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        choose { locked.appendingPathComponent($0) }
        try await page.js("current('a.csv', 'new', 'text/csv')")
        out = try await outcome()
        XCTAssertTrue(out["failed"]?.contains("a.csv couldn't be saved in ") == true, "\(out)")
        XCTAssertEqual(try String(contentsOf: earlier, encoding: .utf8), "earlier")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: locked.path), ["a.csv"])
        try await assertPageUnchanged(before)
    }

    func testAFileThePersonAgreedToReplaceIsReplaced() async throws {
        let file = folder.appendingPathComponent("a.csv")
        try Data("a much longer earlier file".utf8).write(to: file)
        try await page.js("current('a.csv', 'new', 'text/csv')")
        let out = try await outcome()
        XCTAssertEqual(out["status"], "saved")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "new")
    }

    func testThePageSuggestsANameAndNeverAPlace() async throws {
        try await page.js("older('../../Library/.zshrc', 'x', 'text/plain')")
        try await ExportPage.wait("the panel") { self.asked.count == 1 }
        XCTAssertFalse(asked[0].contains("/"), asked[0])
        XCTAssertFalse(asked[0].hasPrefix("."), asked[0])
        XCTAssertEqual(PageExport.cleanName("../../Library/.zshrc"), "zshrc")
        XCTAssertEqual(PageExport.cleanName("C:\\x\\a.csv"), "a.csv")
        XCTAssertEqual(PageExport.cleanName("a\u{202E}gnp.csv\n"), "agnp.csv")
        XCTAssertEqual(PageExport.cleanName("run 10:30.json"), "run 10-30.json")
        XCTAssertEqual(PageExport.cleanName(".."), "export")
        XCTAssertEqual(PageExport.cleanName(""), "export")
        XCTAssertEqual(PageExport.cleanName("模型 é.mdf.yaml"), "模型 é.mdf.yaml")
        let long = PageExport.cleanName(String(repeating: "模", count: 300) + ".yaml")
        XCTAssertLessThanOrEqual(long.utf8.count, 255)
        XCTAssertTrue(long.hasSuffix(".yaml"))
        let marks = PageExport.cleanName("a" + String(repeating: "\u{0301}", count: 1000) + ".csv")
        XCTAssertLessThanOrEqual(marks.utf8.count, 255)
    }

    /// Only the page itself exports, not a frame inside it.
    func testAFrameCannotExport() async throws {
        let before = try await page.state()
        try await page.js("""
            (() => { const f = document.createElement('iframe');
            f.srcdoc = `<script>const a = document.createElement('a');
              a.href = URL.createObjectURL(new Blob(['x'], {type: 'application/zip'})); a.download = 'x.zip';
              document.documentElement.appendChild(a); a.click(); parent.frameClicked = true;<\\/script>`;
            document.body.appendChild(f); })()
            """)
        let web = page!
        try await ExportPage.wait("the frame's click") { try await web.js("window.frameClicked === true") as? Bool == true }
        try await assertPageUnchanged(before)
        XCTAssertEqual(asked, [])
    }

    func testASecondExportWaitsForTheFirstPanel() async throws {
        var finish: (@MainActor (URL?) -> Void)?
        page.coordinator.chooseExportDestination = { name, done in
            self.asked.append(name)
            finish = done
        }
        try await page.js("older('first.csv', '1', 'text/csv')")
        try await ExportPage.wait("the first panel") { finish != nil }
        try await page.js("current('second.csv', '2', 'text/csv')")
        let second = try await outcome()
        XCTAssertEqual(second, ["status": "canceled"])
        try await page.js("older('third.csv', '3', 'text/csv')")
        let first = folder.appendingPathComponent("first.csv")
        finish?(first)
        try await ExportPage.wait("the first file") { FileManager.default.fileExists(atPath: first.path) }
        XCTAssertEqual(asked, ["first.csv"])
    }

    /// A page that says it will export and never clicks doesn't block the next.
    func testAnExportThatNeverComesIsOver() async throws {
        let export = PageExport(clickWait: 0.1, choose: { _, done in done(nil) }, tellUser: { XCTFail($0) })
        var replies: [String] = []
        export.handle(["op": "export", "id": "1"], isMainFrame: true) { reply, _ in replies.append("\(reply ?? "nil")") }
        export.handle(["op": "exportResult", "id": "1"], isMainFrame: true) { _, why in replies.append(why ?? "nil") }
        try await ExportPage.wait("the app to give up") { replies.count == 2 }
        XCTAssertEqual(replies.last, "The app didn't receive the file.")
        var again: Any?
        export.handle(["op": "export", "id": "2"], isMainFrame: true) { reply, _ in again = reply }
        XCTAssertEqual((again as? [String: Bool])?["ready"], true)
    }

    /// The panel itself, as a sheet on a window. On CI only: it is a real
    /// window, and a test never opens one on somebody's screen. macOS doesn't
    /// let a program press the panel's own Save (`ok` throws "not
    /// implemented"), so the sheet is ended with Save's answer instead. Not
    /// async, because an AppKit exception inside a Swift task aborts the run.
    func testTheSavePanelOffersTheNameAndSavesThere() throws {
        guard ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" else {
            throw XCTSkip("opens a window; runs on CI")
        }
        NSApplication.shared.setActivationPolicy(.accessory)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = page.webView
        window.orderFrontRegardless()
        defer { window.close() }
        page.coordinator.chooseExportDestination = nil
        let mark = try XCTUnwrap(spinJS("window.mark") as? String)
        for (name, mime) in [
            ("stroop.mdf.yaml", "application/x-yaml"), ("stroop.run.json", "application/json"),
            ("stroop.csv", "text/csv"), ("stroop.pnlproject", "application/zip"), ("diary.md", "text/markdown"),
            ("stroop.py", "text/x-python"),
        ] {
            _ = spinJS("current('\(name)', 'contents', '\(mime)'), true")
            XCTAssertTrue(spin { window.attachedSheet is NSSavePanel }, "no save panel for \(name)")
            let panel = try XCTUnwrap(window.attachedSheet as? NSSavePanel)
            XCTAssertEqual(panel.nameFieldStringValue, name)
            _ = spin(1) { false }
            window.endSheet(panel, returnCode: .OK)
            XCTAssertTrue(spin { self.spinJS("outcome") is String }, "no outcome for \(name)")
            // The panel's own folder: a program can't change it once it shows.
            let text = spinJS("outcome") as? String ?? ""
            let out = try JSONDecoder().decode([String: String].self, from: Data(text.utf8))
            XCTAssertEqual(out["name"], name)
            let file = URL(fileURLWithPath: try XCTUnwrap(out["path"], text))
            XCTAssertEqual(file.lastPathComponent, name)
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "contents")
            try FileManager.default.removeItem(at: file)
            XCTAssertTrue(spin { window.attachedSheet == nil })
        }
        _ = spinJS("current('no.csv', '1', 'text/csv'), true")
        XCTAssertTrue(spin { window.attachedSheet is NSSavePanel })
        (window.attachedSheet as? NSSavePanel)?.cancel(nil)
        XCTAssertTrue(spin { self.spinJS("outcome") is String })
        XCTAssertEqual(spinJS("outcome") as? String, "{\"status\":\"canceled\"}")
        _ = spin(2.6) { false }
        XCTAssertEqual(spinJS("window.mark") as? String, mark)
    }

    /// Run the run loop until `done`, or for `seconds`.
    private func spin(_ seconds: Double = 20, until done: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if done() { return true }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        return false
    }

    private func spinJS(_ script: String) -> Any? {
        var answer: Any?
        var answered = false
        page.webView.evaluateJavaScript(script) { result, _ in
            answer = result
            answered = true
        }
        _ = spin { answered }
        return answer
    }
}
