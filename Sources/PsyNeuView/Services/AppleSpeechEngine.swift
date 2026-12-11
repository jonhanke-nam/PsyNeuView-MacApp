import AVFoundation
import Foundation
import Speech

/// Apple's speech recognition, on this Mac only (PsyNeuView#617).
///
/// `SFSpeechRecognizer` with `requiresOnDeviceRecognition`: no audio or text
/// is sent to Apple, and nothing is recorded to disk; the audio buffers go
/// straight from the microphone to the recognizer and are dropped. The
/// recognizer is given the PsyNeuLink names the page sends (`hints`) as
/// `contextualStrings`, which helps it spell them as in code.
///
/// macOS 26's SpeechAnalyzer is the later step (the 8 December test on #617):
/// it needs the macOS 26 SDK, which the build machines don't have yet.
@MainActor
final class AppleSpeechEngine: SpeechEngine {
    private var audioEngine: AVAudioEngine?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    /// Bumped on every start and cancel, so a late callback from an earlier
    /// dictation is ignored.
    private var generation = 0
    /// The page asked to stop: an error after that is the end, not a failure.
    private var stopping = false

    var speechPermission: SpeechPermission {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: return .authorized
        case .denied: return .denied
        case .restricted: return .restricted
        case .notDetermined: return .notDetermined
        @unknown default: return .notDetermined
        }
    }

    var microphonePermission: SpeechPermission {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return .authorized
        case .denied: return .denied
        case .restricted: return .restricted
        case .notDetermined: return .notDetermined
        @unknown default: return .notDetermined
        }
    }

    func requestSpeechPermission(_ done: @escaping (SpeechPermission) -> Void) {
        SFSpeechRecognizer.requestAuthorization { status in
            DispatchQueue.main.async {
                done(status == .authorized ? .authorized : status == .notDetermined ? .notDetermined : .denied)
            }
        }
    }

    func requestMicrophonePermission(_ done: @escaping (Bool) -> Void) {
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            DispatchQueue.main.async { done(granted) }
        }
    }

    func supportsOnDevice(locale: String) -> Bool {
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: locale)) else { return false }
        return recognizer.supportsOnDeviceRecognition
    }

    func start(
        locale: String, hints: [String],
        onText: @escaping (String, Bool) -> Void,
        onEnd: @escaping (String?) -> Void
    ) throws {
        cancel()
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: locale)),
              recognizer.supportsOnDeviceRecognition
        else { throw SpeechEngineError.unavailable }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.contextualStrings = hints
        request.addsPunctuation = true

        let audio = AVAudioEngine()
        let input = audio.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw SpeechEngineError.noMicrophone }
        // The buffers go to the recognizer and nowhere else: no audio is kept.
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            request.append(buffer)
        }
        audio.prepare()
        do {
            try audio.start()
        } catch {
            input.removeTap(onBus: 0)
            throw SpeechEngineError.failed(error.localizedDescription)
        }

        generation += 1
        let mine = generation
        stopping = false
        self.audioEngine = audio
        self.request = request
        var heard = false
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let reason = error?.localizedDescription
            DispatchQueue.main.async {
                guard let self, self.generation == mine else { return }
                if let text {
                    heard = heard || !text.isEmpty
                    onText(text, isFinal)
                }
                guard isFinal || reason != nil else { return }
                let stopped = self.stopping
                self.teardown()
                // Silence, or an error once the page said stop, is a plain end.
                onEnd(isFinal || stopped || !heard ? nil : reason)
            }
        }
    }

    func stop() {
        stopping = true
        closeMicrophone()
        request?.endAudio()
    }

    func cancel() {
        generation += 1
        task?.cancel()
        teardown()
    }

    private func closeMicrophone() {
        guard let audio = audioEngine else { return }
        audio.stop()
        audio.inputNode.removeTap(onBus: 0)
        audioEngine = nil
    }

    private func teardown() {
        closeMicrophone()
        request = nil
        task = nil
        stopping = false
    }
}
