import XCTest
@testable import PsyNeuView

/// What a page's download link does in the app's window (#135).
@MainActor
final class PageExportTests: XCTestCase {
    /// The page's own code up to PsyNeuView 0.6.28, for each export it has.
    func testWhatEachExportDoesToday() async throws {
        let kinds: [(name: String, mime: String, text: String)] = [
            ("stroop.run.json", "application/json", "{\"a\": 1}"),
            ("stroop.run.yaml", "application/yaml", "a: 1"),
            ("stroop.results.csv", "text/csv", "a,b"),
            ("stroop.py", "text/x-python", "import psyneulink"),
            ("stroop.mdf.yaml", "application/x-yaml", "a: 1"),
            ("stroop.pnlproject", "application/zip", "PK"),
            ("diary.md", "text/markdown", "# Diary"),
        ]
        for kind in kinds {
            let page = try await ExportPage()
            let before = try await page.state()
            try await page.js("""
                (() => { const u = URL.createObjectURL(new Blob([\(String(reflecting: kind.text))], {type: "\(kind.mime)"}));
                const a = document.createElement('a'); a.href = u; a.download = "\(kind.name)";
                document.body.appendChild(a); a.click(); a.remove(); URL.revokeObjectURL(u); })()
                """)
            for seconds in [1, 4] {
                try await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000)
                let now = try await page.state()
                print("EXPORT-TODAY \(kind.name) after \(seconds == 1 ? 1 : 5)s: same page=\(now == before) \(now)")
            }
            page.close()
        }
    }
}
