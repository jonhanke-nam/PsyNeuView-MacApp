import Foundation

/// What's actually installed, for the About panel and for bug reports.
///
/// Three versions matter and they move independently:
///
/// - **the app** — this launcher, versioned on its own since
///   jonhanke-nam/PsyNeuView-archive#1073
/// - **PsyNeuView** — bundled with the app, recorded in BUNDLED_VERSION (#57)
/// - **PsyNeuLink** — *not* bundled. Installed at first run from PyPI by
///   default, or from a branch of PrincetonUniversity/PsyNeuLink, or a local
///   checkout, depending on Preferences.
///
/// Before this, "which versions are you running?" needed three different places
/// to answer, and the PsyNeuLink one had no answer in the UI at all.
enum VersionReport {

    /// Extract a version from a `.dist-info` directory name.
    ///
    /// `psyneulink-0.19.1.0+10.g83cc4165b7.dist-info` -> `0.19.1.0+10.g83cc4165b7`
    ///
    /// Reading the directory name avoids importing the package: importing
    /// PsyNeuLink takes seconds, which is far too slow for opening a menu.
    static func version(fromDistInfo name: String, package: String) -> String? {
        guard name.hasSuffix(".dist-info") else { return nil }
        let stem = String(name.dropLast(".dist-info".count))
        // Distribution names normalise `-` to `_` on disk, so compare both forms.
        let wanted = package.lowercased()
        let prefixes = [wanted + "-", wanted.replacingOccurrences(of: "-", with: "_") + "-"]
        guard prefixes.contains(where: { stem.lowercased().hasPrefix($0) }),
              let dash = stem.firstIndex(of: "-") else { return nil }
        let version = String(stem[stem.index(after: dash)...])
        return version.isEmpty ? nil : version
    }

    /// The installed version of a package inside a venv, or nil if absent.
    static func installedVersion(of package: String, inVenv venv: URL) -> String? {
        let fm = FileManager.default
        let lib = venv.appendingPathComponent("lib")
        guard let pythonDirs = try? fm.contentsOfDirectory(at: lib, includingPropertiesForKeys: nil)
        else { return nil }
        for pythonDir in pythonDirs where pythonDir.lastPathComponent.hasPrefix("python") {
            let sitePackages = pythonDir.appendingPathComponent("site-packages")
            guard let entries = try? fm.contentsOfDirectory(at: sitePackages, includingPropertiesForKeys: nil)
            else { continue }
            for entry in entries {
                if let found = version(fromDistInfo: entry.lastPathComponent, package: package) {
                    return found
                }
            }
        }
        return nil
    }

    /// PsyNeuLink checkouts the app keeps for alternative sources, named by
    /// their owner. `~/.psyneuview/sources/PsyNeuLink-PrincetonUniversity`
    /// reports as `PrincetonUniversity`.
    static func availablePsyNeuLinkSources(
        in root: URL = AppIdentity.current.cloneRoot()
    ) -> [String] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        else { return [] }
        return entries
            .map { $0.lastPathComponent }
            .filter { $0.hasPrefix("PsyNeuLink-") }
            .map { String($0.dropFirst("PsyNeuLink-".count)) }
            .filter { !$0.isEmpty }
            .sorted()
    }

    /// The parts of About that Settings ▸ About shows as their own rows
    /// (#121), so the page's About has everything the native one has: the
    /// test-build marker, the other PsyNeuLink sources, where the app runs
    /// from and where its data is.
    static func aboutDetails(
        identity: AppIdentity,
        buildCommit: String?,
        availableSources: [String],
        bundlePath: String?,
        dataFolder: String?
    ) -> [String: Any] {
        [
            "testBuild": identity.isTest ? identity.bundleIdentifier : NSNull(),
            "buildCommit": buildCommit.flatMap { $0.isEmpty ? nil : $0 } ?? NSNull(),
            "otherPsyNeuLinkSources": availableSources,
            "runningFrom": bundlePath.flatMap { $0.isEmpty ? nil : $0 } ?? NSNull(),
            "dataFolder": dataFolder.flatMap { $0.isEmpty ? nil : $0 } ?? NSNull(),
            "settingsDomain": identity.bundleIdentifier,
        ]
    }

    /// The lines shown in the About panel, in the order they appear.
    ///
    /// Assembled as a pure function so the wording and the fallbacks are
    /// testable without a running app.
    ///
    /// `identity`, `buildCommit`, `bundlePath` and `dataFolder` say which
    /// copy this is (#209): the first line names a test build as one, with
    /// the commit it was built from, and the last lines say where the app
    /// runs from and where its data is — the two things that tell a test
    /// install from a real one when both are on the same Mac.
    static func aboutLines(
        appVersion: String,
        appBuild: String?,
        psyNeuViewVersion: String?,
        checkoutPath: String?,
        checkoutBranch: String? = nil,
        psyNeuLinkVersion: String?,
        psyNeuLinkSource: String?,
        availableSources: [String],
        identity: AppIdentity = .release,
        buildCommit: String? = nil,
        bundlePath: String? = nil,
        dataFolder: String? = nil,
        appBuildDate: Date? = nil,
        psyNeuViewReleased: Date? = nil,
        now: Date = Date()
    ) -> [String] {
        var lines: [String] = []

        var first = "\(identity.displayName) app \(appVersion)"
        if let appBuild, appBuild != appVersion {
            first += " (build \(appBuild))"
        }
        // How recent this app is (#15): when it was built, which for a
        // release is when it was cut.
        let built = appBuildDate.map { " " + when($0, now: now) } ?? ""
        if let buildCommit, !buildCommit.isEmpty {
            first += ", built\(built) from commit \(buildCommit)"
        } else if !built.isEmpty {
            first += ", built\(built)"
        }
        if identity.isTest {
            first += " — a test build (\(identity.bundleIdentifier))"
        }
        lines.append(first)

        if let psyNeuViewVersion {
            let released = psyNeuViewReleased.map { ", released " + when($0, now: now) } ?? ""
            lines.append("PsyNeuView \(psyNeuViewVersion)\(released), included with this app")
        } else if let checkoutPath {
            // Which checkout and which branch: the two things a bug report
            // about a checkout needs, and what #195 asks About to say.
            if let checkoutBranch {
                lines.append("PsyNeuView from your checkout at \(checkoutPath), on branch \(checkoutBranch)")
            } else {
                lines.append("PsyNeuView from your checkout at \(checkoutPath)")
            }
        } else {
            lines.append("PsyNeuView not installed yet")
        }

        // Named as not-bundled on purpose: it is fetched at install time, and
        // which source it came from changes what you are running.
        if let psyNeuLinkVersion {
            if let psyNeuLinkSource {
                lines.append("PsyNeuLink \(psyNeuLinkVersion), installed from \(psyNeuLinkSource)")
            } else {
                lines.append("PsyNeuLink \(psyNeuLinkVersion)")
            }
        } else {
            lines.append("PsyNeuLink not installed yet")
        }

        if !availableSources.isEmpty {
            lines.append("Other PsyNeuLink sources available: "
                         + availableSources.joined(separator: ", "))
        }

        if let bundlePath, !bundlePath.isEmpty {
            lines.append("Running from \(bundlePath)")
        }
        if let dataFolder, !dataFolder.isEmpty {
            lines.append("Data in \(dataFolder); settings under \(identity.bundleIdentifier)")
        }

        return lines
    }

    /// "Oct 15, 2026, 2:33 PM (2 hours ago)": a date people can place, in
    /// their own time zone, and how long ago it was (#15).
    static func when(_ date: Date, now: Date = Date(), timeZone: TimeZone = .current) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US")
        f.timeZone = timeZone
        f.dateFormat = "MMM d, yyyy, h:mm a"
        return "\(f.string(from: date)) (\(ago(date, now: now)))"
    }

    /// "just now", "5 minutes ago", "2 hours ago", "3 days ago".
    static func ago(_ date: Date, now: Date = Date()) -> String {
        let s = max(0, Int(now.timeIntervalSince(date).rounded()))
        func plural(_ n: Int, _ unit: String) -> String { n == 1 ? "1 \(unit)" : "\(n) \(unit)s" }
        if s < 60 { return "just now" }
        let m = Int((Double(s) / 60).rounded())
        if m < 60 { return "\(plural(m, "minute")) ago" }
        let h = Int((Double(m) / 60).rounded())
        if h < 48 { return "\(plural(h, "hour")) ago" }
        return "\(plural(Int((Double(h) / 24).rounded()), "day")) ago"
    }

    /// When the app was built, stamped into Info.plist as `PNVBuildDate` by
    /// `make app` (#15); nil for a `swift run` build or one from before #15.
    static func buildDate(in bundle: Bundle = .main) -> Date? {
        guard let value = bundle.infoDictionary?["PNVBuildDate"] as? String else { return nil }
        return ISO8601DateFormatter().date(from: value.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// The short commit the app was built from, stamped into Info.plist as
    /// `PNVBuildCommit` by `make app` and `make test-app` (#209); nil for a
    /// `swift run` build.
    static func buildCommit(in bundle: Bundle = .main) -> String? {
        guard let commit = bundle.infoDictionary?["PNVBuildCommit"] as? String else { return nil }
        let trimmed = commit.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
