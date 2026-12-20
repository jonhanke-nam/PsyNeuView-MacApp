import Foundation

/// How PsyNeuLink is installed (#224): with the bundled uv when the app
/// carries one, with pip when it doesn't or when uv fails.
///
/// pip installed PsyNeuLink until now, and spent 27 s of a first launch
/// unzipping 183 wheels into the environment — bytes it had just written
/// once already, into its own cache (#215). uv keeps wheels unpacked in its
/// cache and installs them by cloning (APFS copy-on-write), so the install
/// phase is a second rather than half a minute, and a repair or an update
/// writes almost nothing. It also keeps a git repository per source, so a
/// branch update fetches what moved instead of cloning PsyNeuLink again.
///
/// Pure: which source and where in the install the run sits come in, the
/// command comes out. `Installer` and `Updater` run it.
enum PsyNeuLinkInstall {

    /// The kind of source `pnlPipArgs` names — the three shapes
    /// `PsyNeuLinkSource.pipInstallArgs` produces.
    enum Kind: Equatable, Sendable {
        /// `["psyneulink"]`: the release on PyPI.
        case pypi
        /// `["git+https://github.com/<owner>/<repo>.git@<ref>"]`: a branch,
        /// tag or commit on GitHub.
        case git(url: String)
        /// `["-e", "<path>"]`: a local checkout, installed editable.
        case local(path: String)
    }

    /// What the pip arguments name, or nil for a shape this app never makes.
    static func kind(of pnlPipArgs: [String]) -> Kind? {
        if pnlPipArgs == ["psyneulink"] { return .pypi }
        if pnlPipArgs.count == 1, pnlPipArgs[0].hasPrefix("git+") { return .git(url: pnlPipArgs[0]) }
        if pnlPipArgs.count == 2, pnlPipArgs[0] == "-e", !pnlPipArgs[1].isEmpty {
            return .local(path: pnlPipArgs[1])
        }
        return nil
    }

    /// Where in the install the run sits (#115).
    enum Position: Equatable, Sendable {
        /// A fresh environment: the chosen source goes in first and brings
        /// its own dependencies, so the backend's own install afterwards
        /// finds `psyneulink` satisfied and never downloads the PyPI wheel.
        case first
        /// Right after the backend's packages went in from the lock
        /// (PsyNeuView#842): PsyNeuLink's dependencies are already there at
        /// the lock's versions, so only PsyNeuLink itself goes in, with
        /// `--no-deps`. Resolving its whole tree again took uv 5 to 56 s on
        /// the network and changed nothing. `uv pip check` follows, and
        /// anything a newer source needs beyond the lock is added by a
        /// `.first` run after it (`Installer.installFromLock`).
        case afterLock
        /// An environment that already holds a PsyNeuLink — a repair, a
        /// source change, an update: replace it with the chosen source and
        /// leave its dependency tree alone.
        case override
        /// A PyPI install moving to the newest release (`Updater`): an
        /// ordinary upgrade, dependencies included — nothing to force.
        case upgrade
    }

    enum Tool: Equatable, Sendable {
        case uv
        case pip

        var name: String {
            switch self {
            case .uv: return "uv"
            case .pip: return "pip"
            }
        }
    }

    /// One installer run, ready for `Shell.runStreaming`.
    struct Command: Equatable, Sendable {
        var tool: Tool
        /// The arguments after the executable.
        var arguments: [String]
        /// For the log and the timeline: "PsyNeuLink (git+…@devel) with uv".
        var label: String
        /// A short, stable name for the run's timings.
        var timelineID: String
    }

    /// How uv writes files from its cache into the environment.
    ///
    /// `clone` is an APFS copy-on-write clone: instant, no bytes written
    /// twice, and the environment's files stay its own — a hard link would
    /// make a file in site-packages and the cached copy one inode, so
    /// anything that rewrites a file in place (pip refreshing a RECORD, a
    /// tool editing a `.pth`) would quietly change the cache too. Hard
    /// links also fail outright across volumes; when a clone can't be made
    /// (a non-APFS or a different volume), uv falls back to copying on its
    /// own, which is what pip did all along.
    static let linkMode = "clone"

    /// The command that installs the source with `tool`, sitting at
    /// `position` in the install.
    ///
    /// Running first, PsyNeuLink must bring its own dependencies, so no
    /// `--no-deps` — nothing has installed them yet. Running second (the
    /// override), `--no-deps` is what keeps a reinstall from churning a
    /// dependency tree that is already in place, torch included; with uv,
    /// `--reinstall-package` names the one package to replace, and
    /// `--refresh-package` makes it ask the branch for its tip rather than
    /// trusting the commit it cached last time.
    static func command(tool: Tool, pnlPipArgs: [String], position: Position) -> Command {
        let source = pnlPipArgs.joined(separator: " ")
        let arguments: [String]
        switch (tool, position) {
        case (.uv, .first):
            arguments = ["pip", "install", "--link-mode=\(linkMode)"] + pnlPipArgs
        case (.uv, .afterLock):
            arguments = ["pip", "install", "--link-mode=\(linkMode)", "--no-deps"] + pnlPipArgs
        case (.uv, .override):
            arguments = ["pip", "install", "--link-mode=\(linkMode)",
                         "--upgrade", "--no-deps",
                         "--reinstall-package", "psyneulink",
                         "--refresh-package", "psyneulink"] + pnlPipArgs
        case (.uv, .upgrade):
            arguments = ["pip", "install", "--link-mode=\(linkMode)", "--upgrade"] + pnlPipArgs
        case (.pip, .first):
            arguments = ["install"] + pnlPipArgs
        case (.pip, .afterLock):
            arguments = ["install", "--no-deps"] + pnlPipArgs
        case (.pip, .override):
            arguments = ["install", "--upgrade", "--force-reinstall", "--no-deps"] + pnlPipArgs
        case (.pip, .upgrade):
            arguments = ["install", "--upgrade"] + pnlPipArgs
        }
        let what: String
        let id: String
        switch position {
        case .first: what = "PsyNeuLink"; id = "psyneulink"
        // The same step as `.first`, for the timeline and the estimates.
        case .afterLock: what = "PsyNeuLink"; id = "psyneulink"
        case .override: what = "PsyNeuLink override"; id = "psyneulinkOverride"
        case .upgrade: what = "PsyNeuLink upgrade"; id = "psyneulinkUpgrade"
        }
        return Command(
            tool: tool,
            arguments: arguments,
            label: "\(what) (\(source)) with \(tool.name)",
            timelineID: id)
    }

    /// The arguments for `uv sync` from `backend/uv.lock` (PsyNeuView#247):
    /// every package at the version the release's CI tested, except
    /// PsyNeuLink, which is the user's choice and goes in afterwards.
    ///
    /// - `--frozen`: install the lock as written; never re-resolve.
    /// - `--no-install-package psyneulink`: the lock pins the commit CI
    ///   tests; installing it only to replace it with the chosen source would
    ///   fetch and build PsyNeuLink twice. Its dependencies still come from
    ///   the lock.
    /// - `--inexact`: leave anything else in the environment alone, such as
    ///   a package a model needed that the user added.
    /// - `--no-python-downloads`: the environment already has the bundled
    ///   Python; never fetch another.
    static func lockSyncArguments() -> [String] {
        ["sync", "--frozen", "--no-install-package", "psyneulink", "--inexact",
         "--link-mode=\(linkMode)", "--no-python-downloads"]
    }

    /// The check after an `.afterLock` install: every installed package's
    /// requirements are met. Local and quick (0.04 s measured, #842).
    static func checkArguments(python: String) -> [String] {
        ["pip", "check", "--python", python]
    }

    /// The lock file that makes setup install from the lock, inside a tree's
    /// `backend/`. PsyNeuViews before #247 have none, and install as before.
    static let lockFileName = "uv.lock"

    // MARK: - No network (#57)

    /// What uv prints when it couldn't reach the package index: a Mac that
    /// woke before its Wi-Fi did, a captive portal, a dropped connection.
    static let networkFailureMarkers = [
        "dns error",
        "failed to lookup address information",
        "client error (Connect)",
        "error sending request for url",
        "Failed to fetch:",
        "Network is unreachable",
        // A server that answered too slowly, or a GitHub fetch that couldn't
        // reach github.com: the 0.6.17 release met the first (#96).
        "operation timed out",
        "Connection timed out",
        "Connection reset by peer",
        "Could not resolve host",
        "Temporary failure in name resolution",
    ]

    /// Whether a failed uv run failed for want of the network, rather than
    /// for anything retrying could change.
    static func isNetworkFailure(_ output: String) -> Bool {
        networkFailureMarkers.contains { output.localizedCaseInsensitiveContains($0) }
    }

    /// The same uv command, run from the cache alone. The app's cache usually
    /// holds everything a repair or an update needs: on 2026-11-17 setup
    /// failed offline although setuptools, versioneer and the rest were all
    /// there, and finished in seconds from the cache once Wi-Fi was back.
    static func offline(_ arguments: [String]) -> [String] {
        guard !arguments.contains("--offline") else { return arguments }
        var out = arguments
        let at = out.first == "pip" ? min(2, out.count) : min(1, out.count)
        out.insert("--offline", at: at)
        return out
    }

    /// How long to wait before each further try online, in seconds, once a
    /// run has failed for want of the network and the cache alone wasn't
    /// enough (#96). A blip — PyPI timing out once, Wi-Fi coming back after
    /// sleep — is usually over within a minute, and the retries cost
    /// nothing when the network is fine. Short, because someone is watching:
    /// a Mac that is really offline gets "Try Again" after these, not later.
    static let networkRetryDelays: [UInt64] = [10, 30]

    /// What the log says before each further try.
    static func retryNotice(delay: UInt64, attempt: Int) -> String {
        "Still couldn't reach the internet — trying again in \(delay) s "
            + "(try \(attempt + 1) of \(networkRetryDelays.count + 1))."
    }

    /// What setup says when it couldn't reach the internet, even from the
    /// cache. Replaces "Check the logs", which sent people to forty lines of
    /// DNS errors.
    static let offlineMessage =
        "PsyNeuView couldn't reach the internet to download Python packages. "
        + "Connect to the internet, then click Try Again."

    // MARK: - GitHub refused the download (#160)

    /// What git prints when GitHub answers a public clone with a login
    /// prompt, or turns it away for a while. Seen on a first launch in the
    /// upgrade tests (#160): "could not read Username for
    /// 'https://github.com': terminal prompts disabled", and a minute later
    /// the same repository downloaded fine. Not a network failure: the
    /// network was there, GitHub said no.
    static let gitHubRefusalMarkers = [
        "could not read Username for 'https://github.com'",
        "Authentication failed for 'https://github.com",
        "The requested URL returned error: 429",
        "The requested URL returned error: 403",
        "The requested URL returned error: 502",
        "The requested URL returned error: 503",
    ]

    /// Whether a failed run failed because GitHub refused the download.
    static func isGitHubRefusal(_ output: String) -> Bool {
        gitHubRefusalMarkers.contains { output.localizedCaseInsensitiveContains($0) }
    }

    /// How long to wait before each further try after GitHub refused the
    /// download, in seconds: growing, because a refusal that outlasts the
    /// first wait is more likely a rate limit than a blip. About a minute in
    /// all, with someone watching the step say so.
    static let gitHubRefusalRetryDelays: [UInt64] = [5, 15, 30]

    /// What the step says before each further try.
    static func gitHubRefusalNotice(delay: UInt64, attempt: Int) -> String {
        "GitHub refused the PsyNeuLink download; trying again in \(delay) s "
            + "(try \(attempt + 1) of \(gitHubRefusalRetryDelays.count + 1))."
    }

    /// What setup says when GitHub kept refusing and nothing else was tried.
    static let gitHubRefusalMessage =
        "GitHub refused to let PsyNeuView download PsyNeuLink, several times. "
        + "This usually passes within minutes, so try setup again shortly. The log has "
        + "GitHub's answer on the line that says \"could not read Username\" or similar."

    /// Whether the source is Princeton's own PsyNeuLink repository on GitHub,
    /// whose releases are also on PyPI. A fork's branch is not on PyPI, so it
    /// is never offered a PyPI release in its place.
    static func isPrincetonSource(_ pnlPipArgs: [String]) -> Bool {
        guard case .git(let url) = kind(of: pnlPipArgs) else { return false }
        return url.lowercased().hasPrefix("git+https://github.com/princetonuniversity/psyneulink.git@")
            || url.lowercased().hasPrefix("git+https://github.com/princetonuniversity/psyneulink@")
    }

    /// What to do after GitHub refused the download.
    enum RefusalStep: Equatable, Sendable {
        /// Wait this long, then run the same command again.
        case retry(afterSeconds: UInt64)
        /// The retries are spent and the source is Princeton's: ask whether
        /// to install PsyNeuLink's PyPI release instead.
        case offerPyPI
        /// The retries are spent and there is nothing else to offer.
        case giveUp
    }

    /// The decision after a refusal, with `retriesDone` further tries already
    /// made. Pure, for the tests.
    static func afterGitHubRefusal(retriesDone: Int, pnlPipArgs: [String]) -> RefusalStep {
        if retriesDone < gitHubRefusalRetryDelays.count {
            return .retry(afterSeconds: gitHubRefusalRetryDelays[retriesDone])
        }
        return isPrincetonSource(pnlPipArgs) ? .offerPyPI : .giveUp
    }

    /// The pip arguments for PyPI's release `version`, pinned, so what is
    /// installed is the version the question named.
    static func pypiArgs(version: String) -> [String] {
        ["psyneulink==\(version)"]
    }

    /// The same command, made to replace whatever PsyNeuLink is installed:
    /// the PyPI release taken in place of a refused GitHub download must not
    /// be judged satisfied by a git build with the same version (#160). Only
    /// PsyNeuLink is reinstalled; a pip run that brings dependencies is left
    /// alone, since forcing it would reinstall the whole tree.
    static func replacingPsyNeuLink(_ arguments: [String], tool: Tool) -> [String] {
        switch tool {
        case .uv:
            guard !arguments.contains("--reinstall-package") else { return arguments }
            var out = arguments
            out.insert(contentsOf: ["--reinstall-package", "psyneulink"], at: min(2, out.count))
            return out
        case .pip:
            guard arguments.contains("--no-deps"), !arguments.contains("--force-reinstall") else { return arguments }
            var out = arguments
            out.insert("--force-reinstall", at: min(1, out.count))
            return out
        }
    }

    /// The newest release's version from PyPI's JSON API answer
    /// (`https://pypi.org/pypi/psyneulink/json`), or nil.
    static func pypiVersion(fromJSON data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let info = object["info"] as? [String: Any],
              let version = info["version"] as? String,
              !version.isEmpty else { return nil }
        return version
    }

    static let pypiJSONURL = URL(string: "https://pypi.org/pypi/psyneulink/json")!

    /// The question setup asks before installing the PyPI release instead.
    static func pypiOfferText(version: String) -> (title: String, message: String) {
        ("GitHub refused the PsyNeuLink download",
         "PsyNeuView tried to download PsyNeuLink from Princeton's repository on GitHub "
         + "four times, and GitHub refused each time.\n\n"
         + "Install PsyNeuLink \(version), its latest release on PyPI, instead? "
         + "It is the same project's published release, usually a little older than "
         + "the devel branch. You can switch back to GitHub later in Settings.")
    }

    /// What to do after a run ended.
    enum Outcome: Equatable, Sendable {
        case installed
        /// uv didn't manage it; pip gets the same job, for this reason.
        case retryWithPip(reason: String)
        case failed(reason: String)
    }

    /// uv's failure is pip's turn, whatever the cause — a build backend uv
    /// can't drive, a git it can't run, a cache it can't write. A slow
    /// install is much better than no install (#94), and pip's output says
    /// what uv's didn't. pip's failure is the end.
    static func outcome(exitCode: Int32, tool: Tool, pipAvailable: Bool) -> Outcome {
        if exitCode == 0 { return .installed }
        let reason = "\(tool.name) exited with code \(exitCode)"
        if tool == .uv, pipAvailable { return .retryWithPip(reason: reason) }
        return .failed(reason: reason)
    }

    /// Where uv keeps what it downloads and the git repositories it fetches
    /// from: in the app's own support folder, next to the install, so a
    /// repair or an update reuses every wheel and fetches only new commits.
    /// Not `~/.cache/uv`: a user's own uv (if any) shouldn't be sharing a
    /// cache with the app, and the app's cache should go when the app's
    /// data goes.
    static func cacheDirectory(supportDirectory: URL) -> URL {
        supportDirectory.appendingPathComponent("uv-cache")
    }

    /// The environment uv runs with. A `UV_CACHE_DIR` already in the
    /// environment wins — the release checks and the first-launch profile
    /// set one to measure a cold cache — otherwise the app's own.
    ///
    /// It also asks git to store refs as "reftable" in any repository uv
    /// creates. PsyNeuLink has branches whose names differ only in case
    /// (`models/EGO/testing` and `models/ego/testing`). When uv can't look a
    /// commit up through GitHub's API it fetches every branch, and git 2.52+
    /// on a Mac's case-insensitive disk refuses those names with its default
    /// ref storage, so the install fails. Reftable stores both. This goes
    /// through git's environment config, so the user's own git settings are
    /// untouched; git older than 2.45 ignores the setting.
    static func environment(base: [String: String], supportDirectory: URL) -> [String: String] {
        var env = base
        if env["UV_CACHE_DIR"]?.isEmpty ?? true {
            env["UV_CACHE_DIR"] = cacheDirectory(supportDirectory: supportDirectory).path
        }
        addGitConfig(key: "init.defaultRefFormat", value: "reftable", to: &env)
        return env
    }

    /// Add one `git -c`-style setting through `GIT_CONFIG_COUNT`, after any
    /// the environment already carries. A setting for the same key already
    /// there wins.
    static func addGitConfig(key: String, value: String, to env: inout [String: String]) {
        let count = Int(env["GIT_CONFIG_COUNT"] ?? "") ?? 0
        for i in 0..<max(count, 0) where env["GIT_CONFIG_KEY_\(i)"]?.lowercased() == key.lowercased() {
            return
        }
        let index = max(count, 0)
        env["GIT_CONFIG_KEY_\(index)"] = key
        env["GIT_CONFIG_VALUE_\(index)"] = value
        env["GIT_CONFIG_COUNT"] = String(index + 1)
    }
}

/// A new environment's pip, put in by the bundled uv from the wheel the
/// Python runtime carries for `ensurepip`, rather than by `ensurepip` itself
/// (PsyNeuView#842): the same pip, offline either way, in 0.2 s instead of 1.8.
enum PipWithoutEnsurepip {
    /// `<prefix>/lib/python3.X/ensurepip/_bundled/pip-*.whl` for the
    /// interpreter at `<prefix>/bin/python3`, or nil when there is none.
    static func bundledPipWheel(interpreter: String) -> String? {
        let prefix = URL(fileURLWithPath: interpreter).deletingLastPathComponent().deletingLastPathComponent()
        let lib = prefix.appendingPathComponent("lib")
        let fm = FileManager.default
        guard let versions = try? fm.contentsOfDirectory(atPath: lib.path) else { return nil }
        for version in versions.sorted() where version.hasPrefix("python3") {
            let bundled = lib.appendingPathComponent("\(version)/ensurepip/_bundled")
            let wheels = ((try? fm.contentsOfDirectory(atPath: bundled.path)) ?? [])
                .filter { $0.hasPrefix("pip-") && $0.hasSuffix(".whl") }
                .sorted()
            if let wheel = wheels.last { return bundled.appendingPathComponent(wheel).path }
        }
        return nil
    }

    static func venvArguments(_ venv: String) -> [String] {
        ["-m", "venv", "--without-pip", venv]
    }

    /// Arguments for uv, not pip: run as `uv pip install …`, which installs pip
    /// itself into the environment from the Python's own wheel.
    static func installArguments(python: String, wheel: String) -> [String] {
        ["pip", "install", "--python", python, "--link-mode=\(PsyNeuLinkInstall.linkMode)", "--offline", wheel]
    }
}
