import Foundation
import WebKit

/// Saving a file the page made (#135): run results, weights, trial sets, a
/// copy of the model, diagnostics, the diary.
///
/// The page makes the file in memory and clicks a link with a `download`
/// name, as in any browser. WebKit hands that to the app as a download, and
/// it goes where the person says in the Mac's save panel, and nowhere else:
/// the page gives the contents and a suggested name, never a folder.
/// Without this the web view *opens* the file in place of PsyNeuView.
///
/// JS contract, on the `pnvFile` bridge, so the page can say what happened:
///
///     { op: "export", id: string }       -> { ready: true } | { busy: true }
///         Sent before the click. An app from before #135 rejects it as an
///         unknown op, and the page must then not click the link.
///     { op: "exportResult", id: string } -> { saved: true, name, folder, path }
///                                         | { canceled: true }
///         Sent after the click; answers when the file is written. Rejects
///         with words for the user when it couldn't be.
///
/// A page from before the contract only clicks the link. Its file is saved
/// the same way, and the app says so itself if it couldn't be.
@MainActor
final class PageExport: NSObject, WKDownloadDelegate {
    /// Asks where to save, given a clean name. Nil is Cancel.
    typealias Choose = (_ name: String, _ done: @escaping @MainActor (URL?) -> Void) -> Void

    enum Outcome: Equatable {
        case saved(URL)
        case canceled
        case failed(String)
    }

    /// One export, from the page's message (or its click) to the file.
    private final class Export {
        /// The page's name for it; nil for a page that only clicks.
        private(set) var id: String?
        /// The page has clicked its link.
        var clicked = false
        var download: WKDownload?
        var destination: URL?
        /// Where WebKit writes, until the whole file is there.
        var scratch: URL?
        var outcome: Outcome?
        var reply: ((Any?, String?) -> Void)?
        init(id: String?) { self.id = id }
        /// The page that asked is gone, so the app has to say if it fails.
        func forgetPage() { id = nil; reply = nil }
    }

    private let choose: Choose
    private let tellUser: (String) -> Void
    /// How long the page has to click its link after saying it will.
    private let clickWait: Double
    private var current: Export?
    /// The last one finished, until the page asks how it went.
    private var finished: Export?

    init(clickWait: Double = 20, choose: @escaping Choose, tellUser: @escaping (String) -> Void) {
        self.clickWait = clickWait
        self.choose = choose
        self.tellUser = tellUser
    }

    static let opNames: Set<String> = ["export", "exportResult"]

    // MARK: The page's messages

    func handle(_ body: [String: Any], isMainFrame: Bool, reply: @escaping (Any?, String?) -> Void) {
        guard isMainFrame, let id = body["id"] as? String, !id.isEmpty else {
            return reply(nil, "pnvFile: an export needs an 'id', from the page itself")
        }
        if body["op"] as? String == "export" {
            guard current == nil else { return reply(["busy": true], nil) }
            let export = Export(id: id)
            current = export
            DispatchQueue.main.asyncAfter(deadline: .now() + clickWait) { [weak self, weak export] in
                guard let self, let export, !export.clicked else { return }
                MainActor.assumeIsolated { self.finish(export, .failed("The app didn't receive the file.")) }
            }
            return reply(["ready": true], nil)
        }
        if let finished, finished.id == id, let outcome = finished.outcome {
            self.finished = nil
            return Self.send(outcome, to: reply)
        }
        guard let current, current.id == id, current.reply == nil else {
            return reply(nil, "The app doesn't know this export.")
        }
        current.reply = reply
    }

    /// A new page: an export the old one announced and never clicked is over,
    /// and one it did click carries on.
    func pageChanged() {
        if let current {
            if current.clicked { current.forgetPage() } else { finish(current, .canceled) }
        }
        finished = nil
    }

    // MARK: The link

    /// What to do with a click on a `download` link. One export at a time:
    /// its panel is already asking.
    func policy(isMainFrame: Bool) -> WKNavigationActionPolicy {
        guard isMainFrame else { return .cancel }
        if let current {
            guard !current.clicked else { return .cancel }
            current.clicked = true
            return .download
        }
        let export = Export(id: nil)
        export.clicked = true
        current = export
        return .download
    }

    func began(_ download: WKDownload) {
        guard let current, current.clicked, current.download == nil else {
            download.cancel { _ in }
            return
        }
        current.download = download
        download.delegate = self
    }

    // MARK: WKDownloadDelegate

    func download(
        _ download: WKDownload, decideDestinationUsing response: URLResponse,
        suggestedFilename: String, completionHandler: @escaping @MainActor @Sendable (URL?) -> Void
    ) {
        guard let export = current, export.download === download else { return completionHandler(nil) }
        choose(Self.cleanName(suggestedFilename)) { [weak self] chosen in
            guard let self else { return completionHandler(nil) }
            guard let chosen else {
                completionHandler(nil)
                return self.finish(export, .canceled)
            }
            // Written beside the destination first, so a failure part-way
            // leaves a file that was there as it was.
            do {
                let folder = try Self.scratchFolder(for: chosen)
                export.destination = chosen
                export.scratch = folder.appendingPathComponent("export")
                completionHandler(export.scratch)
            } catch {
                completionHandler(nil)
                self.finish(export, .failed(Self.words(for: error, saving: chosen)))
            }
        }
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let export = current, export.download === download,
              let scratch = export.scratch, let destination = export.destination else { return }
        do {
            try Self.move(scratch, to: destination)
            finish(export, .saved(destination))
        } catch {
            finish(export, .failed(Self.words(for: error, saving: destination)))
        }
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        guard let export = current, export.download === download else { return }
        finish(export, .failed(Self.words(for: error, saving: export.destination)))
    }

    // MARK: The end

    private func finish(_ export: Export, _ outcome: Outcome) {
        guard export.outcome == nil else { return }
        export.outcome = outcome
        if current === export { current = nil }
        if let scratch = export.scratch {
            try? FileManager.default.removeItem(at: scratch.deletingLastPathComponent())
        }
        if let reply = export.reply {
            Self.send(outcome, to: reply)
        } else if export.id != nil {
            finished = export
        } else if case .failed(let why) = outcome {
            tellUser(why)
        }
    }

    private static func send(_ outcome: Outcome, to reply: (Any?, String?) -> Void) {
        switch outcome {
        case .saved(let url):
            reply([
                "saved": true, "name": url.lastPathComponent, "path": url.path,
                "folder": FileBridge.abbreviated(url.deletingLastPathComponent().path),
            ] as [String: Any], nil)
        case .canceled:
            reply(["canceled": true], nil)
        case .failed(let why):
            reply(nil, why)
        }
    }

    // MARK: Files

    /// A temporary folder on the destination's own disk, so the finished file
    /// moves into place whole.
    private static func scratchFolder(for destination: URL) throws -> URL {
        let manager = FileManager.default
        if let near = try? manager.url(
            for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination, create: true)
        {
            return near
        }
        let folder = manager.temporaryDirectory.appendingPathComponent("PsyNeuView-export-\(UUID().uuidString)")
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// Put the finished file where the person chose. They agreed in the panel
    /// to replace a file there; a folder is never replaced.
    static func move(_ file: URL, to destination: URL) throws {
        let manager = FileManager.default
        var isFolder: ObjCBool = false
        let target = destination.resolvingSymlinksInPath()
        guard manager.fileExists(atPath: target.path, isDirectory: &isFolder) else {
            return try manager.moveItem(at: file, to: target)
        }
        guard !isFolder.boolValue else { throw CocoaError(.fileWriteFileExists) }
        _ = try manager.replaceItemAt(target, withItemAt: file)
    }

    private static func words(for error: Error, saving destination: URL?) -> String {
        let why = (error as NSError).localizedDescription
        guard let destination else { return why }
        let folder = FileBridge.abbreviated(destination.deletingLastPathComponent().path)
        return "\(destination.lastPathComponent) couldn't be saved in \(folder). \(why)"
    }

    /// The page's suggested name as a plain file name: never a path, nothing
    /// hidden, no characters that hide or reorder text.
    nonisolated static func cleanName(_ raw: String) -> String {
        let last = raw.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? ""
        let kept = last.unicodeScalars.filter { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .surrogate, .privateUse, .unassigned:
                return false
            default:
                return true
            }
        }
        var name = String(String.UnicodeScalarView(kept)).replacingOccurrences(of: ":", with: "-")
        name = name.trimmingCharacters(in: .whitespaces)
        while let first = name.first, first == "." || first == " " { name.removeFirst() }
        // A Mac file name holds 255 bytes; the extension stays.
        while name.utf8.count > 240 {
            let stem = (name as NSString).deletingPathExtension
            let ext = (name as NSString).pathExtension
            guard stem.count > 1, ext.utf8.count < 40 else {
                // One endless letter, or an endless extension: cut by scalar.
                var scalars = name.unicodeScalars
                while String(scalars).utf8.count > 240 { scalars.removeLast() }
                name = String(scalars)
                break
            }
            name = String(stem.dropLast()) + (ext.isEmpty ? "" : "." + ext)
        }
        return name.isEmpty ? "export" : name
    }
}
