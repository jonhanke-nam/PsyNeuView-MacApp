import Foundation

/// What a Check for Updates the person asked for found, for the page's
/// update notice to say (PsyNeuView#739, #120).
///
/// PsyNeuView ▸ Check for App Updates… and the page's own Check now (the
/// bridge's `checkNow`) used to answer in Sparkle's window or a native alert.
/// Under the thin-wrapper policy the page says it instead: "Checking…",
/// "You're up to date (0.6.21-rc4)", "Found 0.6.21-rc6" with Restart to
/// update to 0.6.21-rc6, or what went wrong, in plain words.
///
/// Each result is a window event, `pnv:app-update-check`, delivered like
/// About PsyNeuView: the script evaluates to whether the page takes it (the
/// page sets `window.__pnvHandlesUpdateCheck`). With no page, or a page from
/// before this, the app answers natively as it did before: Sparkle's window
/// for the check, or a short alert for a result.
///
/// Reporting only: how a check runs, downloads, stages or replaces an update
/// is unchanged.
enum UpdateCheckReport {
    /// The page event. Detail: `{ state, running, version?, readyToInstall?,
    /// message? }`, `state` one of "checking", "upToDate", "found", "error".
    static let event = "pnv:app-update-check"

    /// Posted to send a result to a window's page; the object is the window,
    /// userInfo["result"] a `Result`, userInfo["done"] a `(Bool) -> Void`
    /// told whether the page took it.
    static let requested = Notification.Name("PsyNeuView.appUpdateCheckReport")

    /// How long a window has to say whether its page took a result before
    /// the app answers natively.
    static let pageAnswerTimeout: TimeInterval = 3

    enum Result: Equatable {
        /// The check has started.
        case checking(running: String)
        /// Nothing newer than what runs.
        case upToDate(running: String)
        /// A newer version. `readyToInstall`: downloaded, so Restart to update
        /// installs it. `message`: the app's own words when it has more to say
        /// (an update already waiting, #120).
        case found(version: String, readyToInstall: Bool, message: String?)
        /// The check couldn't run or didn't finish, in plain words.
        /// `opensSettings`: the fix is a setting (GitHub turned off).
        case failed(message: String, opensSettings: Bool)

        var state: String {
            switch self {
            case .checking: return "checking"
            case .upToDate: return "upToDate"
            case .found: return "found"
            case .failed: return "error"
            }
        }
    }

    /// The event's detail.
    static func detail(_ result: Result, running: String) -> [String: Any] {
        var d: [String: Any] = ["state": result.state, "running": running]
        switch result {
        case .checking, .upToDate:
            break
        case .found(let version, let ready, let message):
            d["version"] = version
            d["readyToInstall"] = ready
            if let message { d["message"] = message }
        case .failed(let message, let opensSettings):
            d["message"] = message
            d["opensSettings"] = opensSettings
        }
        return d
    }

    /// Delivers the result and evaluates to whether the page handles it. The
    /// flag holds the newest result for a page whose listener isn't attached
    /// yet.
    static func script(_ result: Result, running: String) -> String {
        let detail = detail(result, running: running)
        var json = "null"
        if let data = try? JSONSerialization.data(withJSONObject: detail, options: [.sortedKeys]),
           let s = String(data: data, encoding: .utf8) {
            json = s
        }
        return "window.__pnvUpdateCheck = \(json); "
            + SettingsBridge.eventScript(event, detail: detail)
            + " !!window.__pnvHandlesUpdateCheck;"
    }

    /// The native answer when no page takes the result: a short alert, the
    /// same kind as "GitHub is turned off". None for "Checking…", which only
    /// the page shows (natively, Sparkle's window does the checking).
    struct Fallback: Equatable {
        enum Button: Equatable { case restart, settings }
        var title: String
        var message: String
        var button: Button?
    }

    static func fallback(_ result: Result) -> Fallback? {
        switch result {
        case .checking:
            return nil
        case .upToDate(let running):
            return Fallback(title: "You're up to date",
                            message: "PsyNeuView \(running) is the newest version.", button: nil)
        case .found(let version, let ready, let message):
            let text = message ?? (ready
                ? "PsyNeuView \(version) is downloaded and installs when you quit."
                : "PsyNeuView \(version) is available.")
            return Fallback(title: "App update", message: text, button: ready ? .restart : nil)
        case .failed(let message, let opensSettings):
            return Fallback(title: "Couldn't check for updates", message: message,
                            button: opensSettings ? .settings : nil)
        }
    }

    // MARK: Errors in plain words

    /// Sparkle's error domain and the codes this reads (`SUErrors.h`).
    static let sparkleErrorDomain = "SUSparkleErrorDomain"
    static let noUpdateCode = 1001
    static let installationCanceledCode = 4007

    /// Not a failure: "no update" is answered by `updaterDidNotFindUpdate`,
    /// and a cancel was the person's choice.
    static func isQuiet(_ error: NSError) -> Bool {
        error.domain == sparkleErrorDomain
            && (error.code == noUpdateCode || error.code == installationCanceledCode)
    }

    /// What went wrong, for people. Sparkle's own descriptions name its
    /// internals ("appcast"); these say what it means and what to do.
    static func plainMessage(_ error: NSError) -> String {
        if isOffline(error) {
            return "PsyNeuView couldn't reach the update list. Check your internet connection, then try again."
        }
        guard error.domain == sparkleErrorDomain else {
            return "The update check didn't finish. Try again in a few minutes."
        }
        switch error.code {
        case 1000, 1002, 1004:
            return "PsyNeuView couldn't read the update list. Try again in a few minutes."
        case 1003, 1005:
            return "PsyNeuView can't update itself while it runs from the disk image. "
                + "Move it to Applications, open it from there, then check again."
        case 2000, 2001:
            return "The update didn't download. Check your internet connection, then try again."
        case 3000, 3001, 3002, 4009:
            return "The downloaded update didn't pass its safety check, so it wasn't installed. "
                + "Try again in a few minutes."
        default:
            return "The update check didn't finish. Try again in a few minutes."
        }
    }

    /// Why a download stopped (#130), and what to do.
    static func downloadMessage(_ error: NSError, version: String?) -> String {
        let what = version.map { "PsyNeuView \($0)" } ?? "The update"
        let codes = urlErrorCodes(error)
        if codes.contains(NSURLErrorNotConnectedToInternet) {
            return "\(what) didn't download: this Mac is offline. Connect to the internet, then try again."
        }
        if codes.contains(NSURLErrorTimedOut) {
            return "The download of \(what) stopped: nothing arrived for a minute. "
                + "Check your internet connection, then try again."
        }
        if isOffline(error) {
            return "The download of \(what) was cut off. Check your internet connection, then try again."
        }
        if isDiskFull(error) {
            return "\(what) didn't download: this Mac's disk is full. Free some space, then try again."
        }
        guard error.domain == sparkleErrorDomain else {
            return "\(what) didn't download. Try again in a few minutes."
        }
        switch error.code {
        case 2000, 2001:
            return "\(what) didn't download: the server didn't send it. Try again in a few minutes."
        case 4007:
            return "\(what) wasn't installed, because the password wasn't given. Try again to be asked for it."
        case 4000, 4005, 4006, 4012:
            return "\(what) downloaded, but it couldn't be prepared to install. Try again."
        default:
            return plainMessage(error)
        }
    }

    /// The network error codes in `error` and the errors it wraps.
    private static func urlErrorCodes(_ error: NSError) -> [Int] {
        let own = error.domain == NSURLErrorDomain ? [error.code] : []
        return own + ((error.userInfo[NSUnderlyingErrorKey] as? NSError).map(urlErrorCodes) ?? [])
    }

    private static func isDiskFull(_ error: NSError) -> Bool {
        if error.domain == NSCocoaErrorDomain, error.code == NSFileWriteOutOfSpaceError { return true }
        if error.domain == NSPOSIXErrorDomain, error.code == Int(ENOSPC) { return true }
        return (error.userInfo[NSUnderlyingErrorKey] as? NSError).map(isDiskFull) ?? false
    }

    /// Offline, timed out, or the server couldn't be found, here or in the
    /// error Sparkle wraps.
    static func isOffline(_ error: NSError) -> Bool {
        let offline: Set<Int> = [
            NSURLErrorNotConnectedToInternet, NSURLErrorTimedOut, NSURLErrorCannotFindHost,
            NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost, NSURLErrorDNSLookupFailed,
        ]
        if error.domain == NSURLErrorDomain, offline.contains(error.code) { return true }
        if let inner = error.userInfo[NSUnderlyingErrorKey] as? NSError { return isOffline(inner) }
        return false
    }
}

/// Follows one Check for Updates the person asked for through Sparkle's
/// delegate calls and sends each result once (PsyNeuView#739). Checks the app
/// runs on its own (launch, hourly) report nothing: only a check that was
/// started here is waited on.
@MainActor
final class UpdateCheckReporter {
    /// Sends a result to the page (or its fallback).
    var send: (UpdateCheckReport.Result) -> Void

    /// A check the person asked for, not answered yet.
    private(set) var waiting = false
    /// A found update that is downloading for this check; its "ready" is sent too.
    private(set) var downloading: String?

    init(send: @escaping (UpdateCheckReport.Result) -> Void) {
        self.send = send
    }

    /// The check has started; "Checking…" was already sent.
    func started() {
        waiting = true
        downloading = nil
    }

    /// A found update that is already downloading (Sparkle was busy with it).
    func waitForDownload(of version: String) {
        waiting = false
        downloading = version
    }

    /// What Sparkle's check found (nil: nothing newer). `downloads`: this
    /// check downloads what it finds (automatic install is on), so a
    /// "ready" follows.
    func heard(found: AppUpdateWatch.Found?, running: String, downloads: Bool) {
        guard waiting else { return }
        waiting = false
        guard let found else {
            send(.upToDate(running: running))
            return
        }
        if downloads { downloading = found.version }
        send(.found(version: found.version, readyToInstall: false, message: nil))
    }

    /// The update downloaded and installs on quit.
    func heardReady(version: String) {
        guard waiting || downloading != nil else { return }
        waiting = false
        downloading = nil
        send(.found(version: version, readyToInstall: true, message: nil))
    }

    /// Sparkle stopped with an error. "No update" and a cancel are not failures.
    func heard(error: NSError) {
        guard waiting || downloading != nil, !UpdateCheckReport.isQuiet(error) else { return }
        waiting = false
        downloading = nil
        send(.failed(message: UpdateCheckReport.plainMessage(error), opensSettings: false))
    }
}
