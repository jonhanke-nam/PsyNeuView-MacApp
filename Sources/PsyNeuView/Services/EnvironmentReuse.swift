import Darwin
import Foundation

/// Reuse what a new environment shares with the one before it (PsyNeuView#842).
///
/// Measured on a Mac with endpoint security software: the first time a
/// native library (`.so`, `.dylib`) is loaded from a file the Mac hasn't
/// seen load before, the load waits for a check, one file at a time. A new
/// environment holds about 365 of them (torch, scipy, pandas, llvmlite…),
/// all new files, so its first `import psyneulink` took 67 s against 2.7 s
/// for the second. Reading the files first didn't help; loading them in
/// eight processes at once didn't either. A hard link to a file that had
/// already loaded did: 8.9 s.
///
/// So, for every package that is the same in an earlier environment of this
/// app (same dist-info, same RECORD of file hashes), its native libraries are
/// hard-linked to that environment's copies, and its bytecode folders are
/// cloned from there, so `compileall` has only what changed to do (a full
/// compile took 7.8 s; cloning 2,009 folders 1.3 s and the incremental
/// compile after it 2.3 s).
///
/// Only the app's own environments are linked together, never uv's cache
/// (whose files must stay its own: `PsyNeuLinkInstall.linkMode`). Nothing
/// rewrites a native library or a `.pyc` in place: uv and pip remove and
/// write anew, Python replaces bytecode by renaming, so a link is never
/// changed under the other environment. Best effort throughout: a file that
/// can't be linked keeps its own copy, as before.
enum EnvironmentReuse {

    struct Outcome: Equatable, Sendable {
        /// The earlier environments' folders that were used, by name.
        var donors: [String] = []
        var packagesMatched = 0
        var librariesLinked = 0
        var bytesLinked: Int64 = 0
        var bytecodeFoldersCloned = 0

        var summary: String {
            let mb = Double(bytesLinked) / 1_000_000
            return "\(packagesMatched) unchanged packages; linked \(librariesLinked) native libraries "
                + String(format: "(%.0f MB)", mb)
                + " and reused bytecode for \(bytecodeFoldersCloned) folders"
                + (donors.isEmpty ? "" : " from \(donors.joined(separator: ", "))")
        }
    }

    // MARK: Pure parts

    /// A RECORD's lines for the package's own files inside site-packages:
    /// scripts in `bin/` (`../../../bin/…`) carry the environment's path in
    /// their first line, so their hashes differ between two environments of
    /// the same package, and the dist-info's own files are written per install.
    static func comparableRecord(_ text: String) -> [String] {
        text.split(whereSeparator: \.isNewline)
            .map(String.init)
            .filter { line in
                guard let path = line.split(separator: ",", maxSplits: 1).first.map(String.init),
                      !path.isEmpty else { return false }
                if path.hasPrefix("../") || path.hasPrefix("/") { return false }
                if path.split(separator: "/").first?.hasSuffix(".dist-info") == true { return false }
                return true
            }
    }

    /// The paths a comparable RECORD names.
    static func paths(inRecord lines: [String]) -> [String] {
        lines.compactMap { $0.split(separator: ",", maxSplits: 1).first.map(String.init) }
            .filter { !$0.contains("..") }
    }

    static func isNativeLibrary(_ path: String) -> Bool {
        path.hasSuffix(".so") || path.hasSuffix(".dylib")
    }

    /// Folders whose bytecode may be taken from a donor: every `.py` directly
    /// in the folder belongs to a package found unchanged in that donor. A
    /// folder shared with a package that changed keeps its own compile.
    static func bytecodeFolders(verifiedPython: Set<String>, pythonFilesIn: (String) -> [String]) -> [String] {
        var folders = Set<String>()
        for path in verifiedPython {
            folders.insert((path as NSString).deletingLastPathComponent)
        }
        return folders.sorted().filter { folder in
            let here = pythonFilesIn(folder)
            return !here.isEmpty && here.allSatisfy { name in
                verifiedPython.contains(folder.isEmpty ? name : folder + "/" + name)
            }
        }
    }

    /// Earlier environments of this app's own PsyNeuView folders in
    /// `supportDirectory`, for the same Python, the most recently changed
    /// first. `excluding` is the tree just installed.
    static func donorSitePackages(supportDirectory: URL, excluding repoPath: URL, pythonFolder: String) -> [URL] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: supportDirectory, includingPropertiesForKeys: [.contentModificationDateKey])
        else { return [] }
        let own = repoPath.standardizedFileURL.path
        return entries
            .filter { $0.lastPathComponent.hasPrefix("psyneuview-") && $0.standardizedFileURL.path != own }
            .compactMap { tree -> (URL, Date)? in
                let venv = tree.appendingPathComponent("backend/.venv")
                let site = venv.appendingPathComponent("lib/\(pythonFolder)/site-packages")
                guard fm.fileExists(atPath: site.path) else { return nil }
                let date = (try? venv.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? .distantPast
                return (site, date)
            }
            .sorted { $0.1 > $1.1 }
            .map(\.0)
    }

    // MARK: Doing it

    /// Link and clone from `donors` into `sitePackages`. Never throws; what
    /// can't be reused stays as uv wrote it.
    static func run(sitePackages: URL, donors: [URL]) -> Outcome {
        var outcome = Outcome()
        guard !donors.isEmpty else { return outcome }
        let fm = FileManager.default
        let site = sitePackages.path
        guard let names = try? fm.contentsOfDirectory(atPath: site) else { return outcome }

        // Per donor, the .py files of its unchanged packages.
        var verified: [Int: Set<String>] = [:]
        var used = Set<Int>()
        for name in names.sorted() where name.hasSuffix(".dist-info") {
            guard let record = try? String(
                contentsOfFile: site + "/" + name + "/RECORD", encoding: .utf8) else { continue }
            let mine = comparableRecord(record)
            guard !mine.isEmpty else { continue }
            for (index, donor) in donors.enumerated() {
                guard let theirs = try? String(
                    contentsOfFile: donor.path + "/" + name + "/RECORD", encoding: .utf8),
                    comparableRecord(theirs) == mine else { continue }
                outcome.packagesMatched += 1
                used.insert(index)
                for path in paths(inRecord: mine) {
                    if isNativeLibrary(path) {
                        if let bytes = link(site + "/" + path, to: donor.path + "/" + path) {
                            outcome.librariesLinked += 1
                            outcome.bytesLinked += bytes
                        }
                    } else if path.hasSuffix(".py") {
                        verified[index, default: []].insert(path)
                    }
                }
                break
            }
        }

        for (index, python) in verified.sorted(by: { $0.key < $1.key }) {
            let donor = donors[index].path
            let folders = bytecodeFolders(verifiedPython: python) { folder in
                let dir = folder.isEmpty ? site : site + "/" + folder
                return ((try? fm.contentsOfDirectory(atPath: dir)) ?? []).filter { $0.hasSuffix(".py") }
            }
            for folder in folders {
                let prefix = folder.isEmpty ? "" : folder + "/"
                let target = site + "/" + prefix + "__pycache__"
                let source = donor + "/" + prefix + "__pycache__"
                guard !fm.fileExists(atPath: target), fm.fileExists(atPath: source) else { continue }
                // clonefile(2) copies a whole folder in one call, sharing the blocks.
                if clonefile(source, target, 0) == 0 { outcome.bytecodeFoldersCloned += 1 }
            }
        }
        outcome.donors = used.sorted().map { treeName(ofSitePackages: donors[$0]) }
        return outcome
    }

    /// `psyneuview-0.6.29-rc1` for `…/psyneuview-0.6.29-rc1/backend/.venv/lib/python3.14/site-packages`.
    static func treeName(ofSitePackages site: URL) -> String {
        var url = site
        for _ in 0..<5 { url = url.deletingLastPathComponent() }
        return url.lastPathComponent
    }

    /// Replace `path` with a hard link to `donor` when both are plain files
    /// of the same size and not already one file. The bytes linked, or nil.
    static func link(_ path: String, to donor: String) -> Int64? {
        var mine = stat()
        var theirs = stat()
        guard lstat(path, &mine) == 0, lstat(donor, &theirs) == 0,
              (mine.st_mode & S_IFMT) == S_IFREG, (theirs.st_mode & S_IFMT) == S_IFREG,
              mine.st_size == theirs.st_size,
              !(mine.st_ino == theirs.st_ino && mine.st_dev == theirs.st_dev)
        else { return nil }
        let temporary = path + ".pnv-reuse"
        unlink(temporary)
        guard Darwin.link(donor, temporary) == 0 else { return nil }
        guard rename(temporary, path) == 0 else {
            unlink(temporary)
            return nil
        }
        return Int64(mine.st_size)
    }
}
