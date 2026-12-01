import Foundation

/// First launch with nobody at the keyboard (#174).
///
/// A first launch shows the Setup Wizard and waits for someone to press
/// Install. The release's launch check starts the built app on a fresh CI
/// runner, where nobody ever will — so the app sat on the wizard, never started
/// its server, and the check timed out without a word about why.
///
/// With `PSYNEUVIEW_NONINTERACTIVE=1` and a bundled PsyNeuView to install, the
/// app now does what the wizard does when you accept every default: install the
/// bundled tree, then start. That is a real user's first launch, minus the
/// clicks, which is what the launch check means to test.
///
/// A normal launch never has the variable set, so nothing changes for users.
enum UnattendedSetup {
    /// The wizard's default PsyNeuLink choice: GitHub, `devel` (#47). The
    /// wizard starts from these, so an unattended install matches what someone
    /// clicking straight through would get.
    static let defaultSource: PsyNeuLinkSource = .github
    static let defaultBranch = "devel"

    static var defaultPipArgs: [String] {
        defaultSource.pipInstallArgs(branch: defaultBranch)
    }

    /// Names one commit (or tag) of PsyNeuLink for an unattended install to
    /// use in place of the `devel` branch (#96). The release workflow resolves
    /// `devel` once and sets this, so every check in a run installs the same
    /// PsyNeuLink, the log records which, and a retry from the cache can work:
    /// offline, uv can install a commit it has seen but can't look up a branch.
    static let pinnedRefVariable = "PSYNEUVIEW_PNL_REF"

    /// What an unattended install installs: the default source, at the ref in
    /// `PSYNEUVIEW_PNL_REF` when one is set and looks like a git ref.
    static func pipArgs(environment: [String: String]) -> [String] {
        guard let ref = pinnedRef(environment: environment) else { return defaultPipArgs }
        return defaultSource.pipInstallArgs(branch: ref)
    }

    /// The ref in `PSYNEUVIEW_PNL_REF`, or nil when it is unset, empty, or not
    /// something a git URL can carry safely (no spaces, no `..`, no `@`).
    static func pinnedRef(environment: [String: String]) -> String? {
        guard let raw = environment[pinnedRefVariable] else { return nil }
        let ref = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ref.isEmpty, !ref.contains(".."),
              ref.range(of: #"^[A-Za-z0-9][A-Za-z0-9._/-]*$"#, options: .regularExpression) != nil
        else { return nil }
        return ref
    }

    /// Whether a launch with no setup should install by itself rather than
    /// show the wizard. Only when nobody can answer the wizard, and only from a
    /// bundled PsyNeuView: cloning needs choices the defaults can't make.
    static func shouldInstall(
        setupCompleted: Bool,
        nonInteractive: Bool,
        useBundledApp: Bool,
        hasBundledArchive: Bool
    ) -> Bool {
        !setupCompleted && nonInteractive && useBundledApp && hasBundledArchive
    }
}
