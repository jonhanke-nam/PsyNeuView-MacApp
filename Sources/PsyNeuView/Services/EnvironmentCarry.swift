import Darwin
import Foundation

/// Carry the Python environment forward when an app update moves to a new
/// included PsyNeuView, instead of building a new one (PsyNeuView#842).
///
/// Each included PsyNeuView unpacks into its own folder,
/// `…/psyneuview-<version>`, and used to get a new environment there: 1.7 GB
/// of freshly written files. On a Mac whose security software checks every
/// native library (`.so`, `.dylib`) the first time it is loaded from a new
/// file, the first start after each app update then spent 45 to 78 s loading
/// PsyNeuLink, against 3 s for an environment it had seen before. Hard links
/// to the old files didn't keep that standing for long (a link changes the
/// file's metadata); keeping the very same files does.
///
/// So the previous version's `backend/.venv` is renamed into the new
/// version's folder (one `rename`, atomic, the same files), the few paths
/// baked into it are rewritten, and the install then syncs it to the new
/// version's lock, which replaces only the packages that changed.
///
/// What can go wrong, and what happens:
/// - A different Python, a different disk, or no previous environment: a
///   new environment is built, as before (`decide`).
/// - A quit or crash mid-way: the environment carries a journal naming the
///   folder it came from, and is marked unfinished (#51) before it moves, so
///   it never reads as ready; the next launch rewrites the paths again and
///   finishes the sync (`Decision.resume`).
/// - The sync fails: the environment is moved back to the folder it came
///   from (still unfinished, so that folder re-syncs it before it is used),
///   and a new one is built for the new version.
/// - Going back to the previous app version: its folder has no environment
///   now. An app version with this code carries the environment back and
///   re-syncs it to its own lock; an older one builds a new environment, as
///   it does today after any update.
enum EnvironmentCarry {

    /// The file inside a moved `.venv` naming the `backend` folder it was
    /// moved from, until the install that follows the move has finished.
    static let journalName = ".psyneuview-carried-from"

    /// What is known about the two folders, gathered by `facts(...)`.
    struct Facts: Equatable {
        /// The previous folder and the new one are the same folder.
        var sameTree: Bool
        /// The previous folder is one this app unpacked (`isAppOwnedTree`):
        /// a checkout's environment is its owner's and never moves.
        var previousIsAppOwned: Bool
        /// The previous folder is a checkout (a Makefile tree, git or not).
        var previousIsCheckout: Bool
        /// What the previous environment's `pyvenv.cfg` says, if it has one.
        var previousRecord: VenvRecord?
        /// The previous environment's `bin/python` runs.
        var previousHasPython: Bool
        /// The `bin` folder of the Python this app uses now.
        var currentInterpreterBin: String?
        /// The previous environment's recorded Python is still on disk.
        var recordedHomeExists: Bool
        /// The new folder's environment was moved there and not finished:
        /// the `backend` folder it came from, from the journal.
        var newVenvCarriedFrom: String?
    }

    enum Decision: Equatable {
        /// Move the previous environment here and sync it.
        case carry
        /// A move was interrupted; finish it here.
        case resume(fromBackend: String)
        /// Build a new environment, as before. The reason, when there is
        /// one worth saying (a previous environment was there but can't be
        /// used); nil when there was simply nothing to carry.
        case fresh(reason: String?)
    }

    /// Pure, so every branch is testable without an environment.
    static func decide(_ f: Facts) -> Decision {
        if let from = f.newVenvCarriedFrom { return .resume(fromBackend: from) }
        guard !f.sameTree, f.previousIsAppOwned, !f.previousIsCheckout else {
            return .fresh(reason: nil)
        }
        guard let record = f.previousRecord, f.previousHasPython else { return .fresh(reason: nil) }
        guard let current = f.currentInterpreterBin else {
            return .fresh(reason: "no Python was found to check it against")
        }
        guard VenvHealth.normalize(record.home) == VenvHealth.normalize(current) else {
            return .fresh(reason: "it was built for another Python (\(record.version ?? record.home))")
        }
        guard f.recordedHomeExists else {
            return .fresh(reason: "the Python it was built for is no longer there")
        }
        return .carry
    }

    static func venv(ofTree tree: URL) -> URL {
        tree.appendingPathComponent("backend/.venv")
    }

    /// Gather `Facts` from disk.
    static func facts(previousTree: URL?, newTree: URL, currentInterpreterBin: String?,
                      supportDirectory: URL = BundledPsyNeuView.supportDirectory()) -> Facts {
        let fm = FileManager.default
        let newVenv = venv(ofTree: newTree)
        let carried = carriedFrom(venv: newVenv)
        guard let previousTree else {
            return Facts(sameTree: false, previousIsAppOwned: false, previousIsCheckout: false,
                         previousRecord: nil, previousHasPython: false,
                         currentInterpreterBin: currentInterpreterBin, recordedHomeExists: false,
                         newVenvCarriedFrom: carried)
        }
        let oldVenv = venv(ofTree: previousTree)
        let record = VenvHealth.record(atVenv: oldVenv)
        return Facts(
            sameTree: canonical(previousTree) == canonical(newTree),
            previousIsAppOwned: BundledPsyNeuView.isAppOwnedTree(previousTree, supportDirectory: supportDirectory),
            previousIsCheckout: fm.fileExists(atPath: previousTree.appendingPathComponent("Makefile").path),
            previousRecord: record,
            previousHasPython: fm.isExecutableFile(atPath: oldVenv.appendingPathComponent("bin/python").path),
            currentInterpreterBin: currentInterpreterBin,
            recordedHomeExists: record.map { fm.fileExists(atPath: $0.home) } ?? false,
            newVenvCarriedFrom: carried)
    }

    // MARK: - The journal

    /// The `backend` folder a moved environment came from, while its install
    /// is unfinished; nil for any other environment.
    static func carriedFrom(venv: URL) -> String? {
        let file = venv.appendingPathComponent(journalName)
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        let path = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return path.isEmpty ? nil : path
    }

    /// The install after a move succeeded: the environment is just an
    /// environment again.
    static func finish(venv: URL) {
        try? FileManager.default.removeItem(at: venv.appendingPathComponent(journalName))
    }

    // MARK: - Moving

    enum CarryError: LocalizedError {
        case noEnvironment(URL)
        case couldNotMark(URL)
        case couldNotClear(URL, String)
        case renameFailed(String)
        case noFolder(URL)

        var errorDescription: String? {
            switch self {
            case .noEnvironment(let url): return "there is no environment at \(url.path)"
            case .couldNotMark(let url): return "couldn't write to \(url.path)"
            case .couldNotClear(let url, let why): return "couldn't remove the unfinished environment at \(url.path) (\(why))"
            case .renameFailed(let why): return "the move failed (\(why))"
            case .noFolder(let url): return "\(url.path) isn't there"
            }
        }
    }

    /// Move `fromTree`'s environment into `toTree` and rewrite the paths in
    /// it. Also how a failed carry is moved back.
    ///
    /// Order matters for a quit or crash at any point: the environment is
    /// marked unfinished and given its journal *before* the rename, so
    /// wherever it ends up it is neither used as it is nor lost track of.
    /// The rename itself is one system call: the environment is in one
    /// folder or the other, never half in each. It never copies: across
    /// disks `rename` fails, and a new environment is built instead.
    ///
    /// Returns how many files had a path rewritten.
    @discardableResult
    static func move(fromTree: URL, toTree: URL) throws -> Int {
        let fm = FileManager.default
        let source = venv(ofTree: fromTree)
        let target = venv(ofTree: toTree)
        guard fm.fileExists(atPath: source.appendingPathComponent("pyvenv.cfg").path) else {
            throw CarryError.noEnvironment(source)
        }
        // Only into a folder that is there: a previous version's folder that
        // has since been removed is not brought back to hold an environment.
        var isFolder: ObjCBool = false
        guard fm.fileExists(atPath: target.deletingLastPathComponent().path, isDirectory: &isFolder),
              isFolder.boolValue else {
            throw CarryError.noFolder(target.deletingLastPathComponent())
        }
        let fromBackend = fromTree.appendingPathComponent("backend").path
        guard BundledPsyNeuView.markSetup(.installing, venv: source),
              (try? (fromBackend + "\n").write(
                to: source.appendingPathComponent(journalName), atomically: true, encoding: .utf8)) != nil
        else { throw CarryError.couldNotMark(source) }

        // An unfinished environment of the new version's own (a build that
        // was interrupted) makes way: the previous one is worth more.
        if fm.fileExists(atPath: target.path) || isSymlink(target) {
            do { try fm.removeItem(at: target) } catch {
                throw CarryError.couldNotClear(target, error.localizedDescription)
            }
        }
        guard Darwin.rename(source.path, target.path) == 0 else {
            throw CarryError.renameFailed(String(cString: strerror(errno)))
        }
        return rewritePaths(venv: target, fromBackend: fromBackend,
                            toBackend: toTree.appendingPathComponent("backend").path)
    }

    // MARK: - Paths baked into an environment

    /// Rewrite every path to the old `backend` folder in the files of an
    /// environment that record one. Measured on a real one (0.6.29-rc3),
    /// these are all of them:
    /// - `bin/*` scripts: each console script's first lines name
    ///   `…/backend/.venv/bin/python3` (as a `/bin/sh` re-exec, because the
    ///   path has a space in it), and `activate*` set `VIRTUAL_ENV`;
    /// - `pyvenv.cfg`'s `command` line (information only);
    /// - the backend's own editable install: the finder module's `MAPPING`
    ///   (`'app': '…/backend/app'`) and `direct_url.json` (percent-encoded).
    /// `bin/python` links to the app's Python, not into the environment, and
    /// no native library records the path. An editable PsyNeuLink points at
    /// its checkout, which doesn't move, so it is left as it is.
    ///
    /// Idempotent: running it again after an interruption finishes the job.
    /// Each file is replaced whole (written beside it, then renamed over it)
    /// with its permissions kept. Returns how many files changed.
    @discardableResult
    static func rewritePaths(venv: URL, fromBackend: String, toBackend: String) -> Int {
        guard fromBackend != toBackend else { return 0 }
        let replacements = [
            (fromBackend, toBackend),
            (percentEncoded(fromBackend), percentEncoded(toBackend)),
        ].filter { $0.0 != $0.1 }
        var changed = 0
        for file in filesThatRecordPaths(venv: venv) {
            if rewrite(file, replacements) { changed += 1 }
        }
        // The finder's bytecode holds the old MAPPING; its source changed,
        // so it would be recompiled anyway. Remove it rather than rely on that.
        if let site = sitePackages(venv: venv) {
            let cache = site.appendingPathComponent("__pycache__")
            for name in (try? FileManager.default.contentsOfDirectory(atPath: cache.path)) ?? []
            where name.hasPrefix("__editable__") {
                try? FileManager.default.removeItem(at: cache.appendingPathComponent(name))
            }
        }
        return changed
    }

    /// The files `rewritePaths` looks in.
    static func filesThatRecordPaths(venv: URL) -> [URL] {
        let fm = FileManager.default
        var files: [URL] = [venv.appendingPathComponent("pyvenv.cfg")]
        let bin = venv.appendingPathComponent("bin")
        for name in (try? fm.contentsOfDirectory(atPath: bin.path)) ?? [] {
            let url = bin.appendingPathComponent(name)
            if !isSymlink(url) { files.append(url) }
        }
        if let site = sitePackages(venv: venv) {
            for name in (try? fm.contentsOfDirectory(atPath: site.path)) ?? [] {
                let url = site.appendingPathComponent(name)
                if name.hasSuffix(".pth") || (name.hasPrefix("__editable__") && name.hasSuffix(".py")) {
                    files.append(url)
                } else if name.hasSuffix(".dist-info") {
                    let direct = url.appendingPathComponent("direct_url.json")
                    if fm.fileExists(atPath: direct.path) { files.append(direct) }
                }
            }
        }
        return files.filter { fm.fileExists(atPath: $0.path) }
    }

    /// `lib/python3.X/site-packages`, whichever Python it is.
    static func sitePackages(venv: URL) -> URL? {
        let lib = venv.appendingPathComponent("lib")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: lib.path)) ?? []
        return names.filter { $0.hasPrefix("python") }.sorted().last
            .map { lib.appendingPathComponent($0).appendingPathComponent("site-packages") }
    }

    /// Small text files only: a binary (or anything over 1 MB) in `bin/`
    /// is left alone.
    private static func rewrite(_ file: URL, _ replacements: [(String, String)]) -> Bool {
        guard let data = try? Data(contentsOf: file), data.count < 1_048_576,
              let text = String(data: data, encoding: .utf8) else { return false }
        var updated = text
        for (old, new) in replacements { updated = updated.replacingOccurrences(of: old, with: new) }
        guard updated != text else { return false }
        let fm = FileManager.default
        let permissions = (try? fm.attributesOfItem(atPath: file.path)[.posixPermissions]) ?? nil
        let temporary = file.deletingLastPathComponent()
            .appendingPathComponent(".\(file.lastPathComponent).psyneuview-carry")
        do {
            try Data(updated.utf8).write(to: temporary)
            if let permissions { try fm.setAttributes([.posixPermissions: permissions], ofItemAtPath: temporary.path) }
            guard Darwin.rename(temporary.path, file.path) == 0 else {
                try? fm.removeItem(at: temporary)
                return false
            }
            return true
        } catch {
            try? fm.removeItem(at: temporary)
            return false
        }
    }

    /// How a path appears in a `file://` URL (`direct_url.json`).
    static func percentEncoded(_ path: String) -> String {
        path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
    }

    private static func isSymlink(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true
    }

    private static func canonical(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// The version a folder holds, for saying where an environment came
    /// from: its stamp, else its name.
    static func describe(tree: URL) -> String {
        if let version = BundledPsyNeuView.installedVersion(at: tree) { return "PsyNeuView \(version)" }
        let name = tree.lastPathComponent
        return name.hasPrefix("psyneuview-") ? "PsyNeuView \(name.dropFirst("psyneuview-".count))" : name
    }
}
