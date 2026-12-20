import AppKit

/// The question setup asks when GitHub kept refusing the PsyNeuLink download
/// from Princeton's repository (#160): install PsyNeuLink's PyPI release,
/// named by version, instead? Asked, never assumed (consent before change).
@MainActor
enum PyPIFallbackPrompt {
    static func ask(version: String) async -> Bool {
        let text = PsyNeuLinkInstall.pypiOfferText(version: version)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = text.title
        alert.informativeText = text.message
        alert.addButton(withTitle: "Install PsyNeuLink \(version) from PyPI")
        alert.addButton(withTitle: "Don't Install")
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Hook an installer up to this question and to a checklist's step note.
    /// With nobody at the keyboard (PSYNEUVIEW_NONINTERACTIVE) there is no
    /// question: a modal alert would hang the launch check, and switching
    /// source is the user's choice to make.
    static func attach(to installer: Installer, progress: @escaping @MainActor () -> InstallProgress?) {
        if !AppRelocation.isNonInteractive {
            installer.confirmPyPIFallback = { version in await ask(version: version) }
        }
        installer.onStepNote = { step, note in
            progress()?.say(note, on: ProgressStep(step))
        }
    }
}
