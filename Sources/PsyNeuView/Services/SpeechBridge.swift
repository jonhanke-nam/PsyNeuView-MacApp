import Foundation

/// Whether the app may use speech recognition or the microphone, as macOS
/// says. Only `authorized` lets dictation start.
enum SpeechPermission: String {
    case notDetermined, authorized, denied, restricted
}

/// Why dictation couldn't start, in the bridge's reply.
enum SpeechEngineError: Error, Equatable {
    /// No on-device recognizer for the language on this Mac.
    case unavailable
    /// No microphone, or one macOS won't open.
    case noMicrophone
    /// The audio or recognition couldn't start, with macOS's words.
    case failed(String)
}

/// What `SpeechBridge` needs from speech recognition (PsyNeuView#617). The
/// app's real one is `AppleSpeechEngine`; tests pass a fake, so no test ever
/// opens the microphone or asks macOS for permission.
@MainActor
protocol SpeechEngine: AnyObject {
    var speechPermission: SpeechPermission { get }
    var microphonePermission: SpeechPermission { get }
    /// Asks macOS once; answers on the main thread.
    func requestSpeechPermission(_ done: @escaping (SpeechPermission) -> Void)
    func requestMicrophonePermission(_ done: @escaping (Bool) -> Void)
    /// Whether recognition for `locale` can run on this Mac without a server.
    func supportsOnDevice(locale: String) -> Bool
    /// Opens the microphone and starts recognising, on this Mac only.
    /// `onText` gets the whole transcript so far (`isFinal` for the last);
    /// `onEnd` is called once, with nil or macOS's reason for stopping early.
    func start(
        locale: String, hints: [String],
        onText: @escaping (_ text: String, _ isFinal: Bool) -> Void,
        onEnd: @escaping (_ error: String?) -> Void
    ) throws
    /// Closes the microphone; what was heard still arrives as a final text.
    func stop()
    /// Closes the microphone and drops what was heard.
    func cancel()
}

/// The `pnvSpeech` bridge: press-to-talk dictation for PsyNeuView (#617).
///
/// Speech becomes text with Apple's speech recognition on this Mac only
/// (`requiresOnDeviceRecognition`): no audio or text leaves the Mac, and no
/// audio is kept. The microphone is open only between the page's
/// `startDictation` and `stopDictation` (the user holding or clicking the
/// microphone button), and never longer than `maxSeconds`.
///
/// JS contract (frontend half: jonhanke-nam/PsyNeuView,
/// `frontend/src/utils/dictation/engines.ts`). `postMessage` returns a
/// Promise; a malformed message rejects it.
///
///     { op: "status", locale? }               -> Status (never asks macOS anything)
///     { op: "startDictation", session, locale?, hints? }
///                                             -> { started: true, session }
///                                              | { started: false, reason, message }
///         reason: "unavailable" | "denied" | "noMicrophone" | "failed"
///     { op: "stopDictation", session }        -> { stopped: Bool }
///     { op: "cancelDictation", session }      -> { stopped: Bool }
///
///     Status: { onDevice: Bool, speech: Permission, microphone: Permission,
///               locale, listening: Bool }
///
/// While listening, the text streams back as window events:
///
///     "pnv:dictation" { session, type: "partial" | "final", text }
///     "pnv:dictation" { session, type: "end", error? }   (always last)
@MainActor
final class SpeechBridge {
    static let handlerName = "pnvSpeech"
    static let event = "pnv:dictation"
    static let defaultLocale = "en-US"
    /// The microphone never stays open longer than this, even if the page
    /// never says stop (it crashed mid-press, say).
    static let maxSeconds: TimeInterval = 300
    static let speechSettingsURL =
        "x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition"
    static let microphoneSettingsURL =
        "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"

    typealias Reply = (Any?, String?) -> Void

    private let engine: SpeechEngine
    /// Delivers a script to the page (the web view's evaluateJavaScript).
    private let emit: (String) -> Void
    /// Runs `work` after `seconds` (tests run it at once or never).
    private let after: (TimeInterval, @escaping () -> Void) -> Void
    /// The page's name for the dictation now listening, or nil.
    private(set) var session: String?

    init(
        engine: SpeechEngine,
        emit: @escaping (String) -> Void,
        after: @escaping (TimeInterval, @escaping () -> Void) -> Void = { seconds, work in
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
        }
    ) {
        self.engine = engine
        self.emit = emit
        self.after = after
    }

    /// One message from the page. Only the page's main frame may dictate.
    func handle(body: Any, isMainFrame: Bool, reply: @escaping Reply) {
        guard isMainFrame else {
            reply(nil, "pnvSpeech: only the page itself may dictate")
            return
        }
        guard let fields = body as? [String: Any], let op = fields["op"] as? String else {
            reply(nil, "pnvSpeech: message must be an object with an 'op' field")
            return
        }
        let locale = Self.locale(fields["locale"])
        switch op {
        case "status":
            reply(status(locale: locale), nil)
        case "startDictation":
            guard let id = Self.sessionID(fields["session"]) else {
                reply(nil, "pnvSpeech: 'startDictation' needs a 'session'")
                return
            }
            let hints = (fields["hints"] as? [Any])?.compactMap { $0 as? String } ?? []
            start(id: id, locale: locale, hints: Array(hints.prefix(200)), reply: reply)
        case "stopDictation", "cancelDictation":
            guard let id = Self.sessionID(fields["session"]) else {
                reply(nil, "pnvSpeech: '\(op)' needs a 'session'")
                return
            }
            guard id == session else {
                reply(["stopped": false], nil)
                return
            }
            if op == "stopDictation" {
                engine.stop()
            } else {
                endSession(error: nil, cancel: true)
            }
            reply(["stopped": true], nil)
        default:
            reply(nil, "pnvSpeech: unknown op '\(op)'")
        }
    }

    /// The window is closing: close the microphone and drop what was heard.
    func cancelAll() {
        if session != nil { endSession(error: nil, cancel: true) }
    }

    func status(locale: String) -> [String: Any] {
        [
            "onDevice": engine.supportsOnDevice(locale: locale),
            "speech": engine.speechPermission.rawValue,
            "microphone": engine.microphonePermission.rawValue,
            "locale": locale,
            "listening": session != nil,
        ]
    }

    // MARK: Starting

    private func start(id: String, locale: String, hints: [String], reply: @escaping Reply) {
        // One dictation at a time: a new press replaces one still open.
        if session != nil { endSession(error: nil, cancel: true) }
        guard engine.supportsOnDevice(locale: locale) else {
            reply(Self.refused("unavailable",
                "On-device speech recognition isn't available for this language on this Mac."), nil)
            return
        }
        withSpeechPermission { [weak self] speechOK in
            guard let self else { return }
            guard speechOK else {
                reply(Self.refused("denied",
                    "PsyNeuView isn't allowed to use speech recognition. Turn it on in System Settings ▸ "
                        + "Privacy & Security ▸ Speech Recognition.", settings: Self.speechSettingsURL), nil)
                return
            }
            self.withMicrophonePermission { [weak self] micOK in
                guard let self else { return }
                guard micOK else {
                    reply(Self.refused("denied",
                        "PsyNeuView isn't allowed to use the microphone. Turn it on in System Settings ▸ "
                            + "Privacy & Security ▸ Microphone.", settings: Self.microphoneSettingsURL), nil)
                    return
                }
                self.begin(id: id, locale: locale, hints: hints, reply: reply)
            }
        }
    }

    private func begin(id: String, locale: String, hints: [String], reply: @escaping Reply) {
        if session != nil { endSession(error: nil, cancel: true) }
        session = id
        do {
            try engine.start(
                locale: locale, hints: hints,
                onText: { [weak self] text, isFinal in
                    guard let self, self.session == id else { return }
                    self.send(["session": id, "type": isFinal ? "final" : "partial", "text": text])
                },
                onEnd: { [weak self] error in
                    guard let self, self.session == id else { return }
                    self.endSession(error: error, cancel: false)
                })
        } catch let error as SpeechEngineError {
            session = nil
            reply(Self.refusal(for: error), nil)
            return
        } catch {
            session = nil
            reply(Self.refused("failed", error.localizedDescription), nil)
            return
        }
        // The microphone never stays open by mistake.
        after(Self.maxSeconds) { [weak self] in
            guard let self, self.session == id else { return }
            self.engine.stop()
        }
        reply(["started": true, "session": id], nil)
    }

    private func endSession(error: String?, cancel: Bool) {
        guard let id = session else { return }
        session = nil
        if cancel { engine.cancel() }
        var detail: [String: Any] = ["session": id, "type": "end"]
        if let error { detail["error"] = error }
        send(detail)
    }

    private func send(_ detail: [String: Any]) {
        emit(SettingsBridge.eventScript(Self.event, detail: detail))
    }

    // MARK: Permissions

    /// Asks macOS only when it hasn't been asked: the first press, never
    /// before. Denied or restricted answers no without asking again.
    private func withSpeechPermission(_ next: @escaping (Bool) -> Void) {
        switch engine.speechPermission {
        case .authorized: next(true)
        case .denied, .restricted: next(false)
        case .notDetermined: engine.requestSpeechPermission { next($0 == .authorized) }
        }
    }

    private func withMicrophonePermission(_ next: @escaping (Bool) -> Void) {
        switch engine.microphonePermission {
        case .authorized: next(true)
        case .denied, .restricted: next(false)
        case .notDetermined: engine.requestMicrophonePermission(next)
        }
    }

    // MARK: Parsing

    /// A short id from the page, or nil.
    static func sessionID(_ raw: Any?) -> String? {
        guard let s = raw as? String, !s.isEmpty, s.count <= 64 else { return nil }
        return s
    }

    /// A locale like "en-US"; anything else is the default.
    static func locale(_ raw: Any?) -> String {
        guard let s = raw as? String,
              s.range(of: #"^[A-Za-z]{2,3}([-_][A-Za-z0-9]{2,8})*$"#, options: .regularExpression) != nil
        else { return defaultLocale }
        return s
    }

    static func refusal(for error: SpeechEngineError) -> [String: Any] {
        switch error {
        case .unavailable:
            return refused("unavailable",
                "On-device speech recognition isn't available for this language on this Mac.")
        case .noMicrophone:
            return refused("noMicrophone", "No microphone was found. Connect one, or choose one in System Settings ▸ Sound.")
        case .failed(let why):
            return refused("failed", "Dictation couldn't start: \(why)")
        }
    }

    private static func refused(_ reason: String, _ message: String, settings: String? = nil) -> [String: Any] {
        var reply: [String: Any] = ["started": false, "reason": reason, "message": message]
        if let settings { reply["settingsURL"] = settings }
        return reply
    }
}
