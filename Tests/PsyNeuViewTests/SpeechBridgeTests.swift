import XCTest
@testable import PsyNeuView

/// A speech engine that never touches the microphone or asks macOS anything.
@MainActor
private final class FakeSpeechEngine: SpeechEngine {
    var speechPermission: SpeechPermission = .authorized
    var microphonePermission: SpeechPermission = .authorized
    var onDevice = true
    /// What a permission request answers.
    var speechAnswer: SpeechPermission = .authorized
    var microphoneAnswer = true
    var startError: SpeechEngineError?

    var speechRequests = 0
    var microphoneRequests = 0
    var starts: [(locale: String, hints: [String])] = []
    var stops = 0
    var cancels = 0
    var onText: ((String, Bool) -> Void)?
    var onEnd: ((String?) -> Void)?

    func requestSpeechPermission(_ done: @escaping (SpeechPermission) -> Void) {
        speechRequests += 1
        speechPermission = speechAnswer
        done(speechAnswer)
    }

    func requestMicrophonePermission(_ done: @escaping (Bool) -> Void) {
        microphoneRequests += 1
        microphonePermission = microphoneAnswer ? .authorized : .denied
        done(microphoneAnswer)
    }

    func supportsOnDevice(locale: String) -> Bool { onDevice }

    func start(
        locale: String, hints: [String],
        onText: @escaping (String, Bool) -> Void, onEnd: @escaping (String?) -> Void
    ) throws {
        if let startError { throw startError }
        starts.append((locale, hints))
        self.onText = onText
        self.onEnd = onEnd
    }

    func stop() { stops += 1 }
    func cancel() { cancels += 1 }
}

@MainActor
final class SpeechBridgeTests: XCTestCase {
    private var engine: FakeSpeechEngine!
    private var scripts: [String] = []
    private var timers: [() -> Void] = []
    private var bridge: SpeechBridge!

    override func setUp() async throws {
        engine = FakeSpeechEngine()
        scripts = []
        timers = []
        bridge = SpeechBridge(
            engine: engine, emit: { [unowned self] in self.scripts.append($0) },
            after: { [unowned self] _, work in self.timers.append(work) })
    }

    /// Send one message; the reply, or the rejection's message.
    private func send(_ body: Any, isMainFrame: Bool = true) -> (reply: [String: Any]?, error: String?) {
        var result: ([String: Any]?, String?) = (nil, nil)
        bridge.handle(body: body, isMainFrame: isMainFrame) { reply, error in
            result = (reply as? [String: Any], error)
        }
        return result
    }

    /// The events sent to the page, as their `detail` objects.
    private func events() -> [[String: Any]] {
        scripts.compactMap { script in
            guard script.contains("\"\(SpeechBridge.event)\""),
                  let start = script.range(of: "detail: "),
                  let end = script.range(of: " }));", options: .backwards)
            else { return nil }
            let json = String(script[start.upperBound..<end.lowerBound])
            return (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
        }
    }

    // MARK: Routing

    func testStatusAsksMacOSNothing() {
        engine.speechPermission = .notDetermined
        engine.microphonePermission = .notDetermined
        let status = send(["op": "status"]).reply
        XCTAssertEqual(status?["onDevice"] as? Bool, true)
        XCTAssertEqual(status?["speech"] as? String, "notDetermined")
        XCTAssertEqual(status?["microphone"] as? String, "notDetermined")
        XCTAssertEqual(status?["locale"] as? String, "en-US")
        XCTAssertEqual(status?["listening"] as? Bool, false)
        XCTAssertEqual(engine.speechRequests + engine.microphoneRequests, 0)
    }

    func testStartStreamsTextAndStopEndsIt() {
        let started = send(["op": "startDictation", "session": "s1", "hints": ["TransferMechanism", 7]]).reply
        XCTAssertEqual(started?["started"] as? Bool, true)
        XCTAssertEqual(started?["session"] as? String, "s1")
        XCTAssertEqual(engine.starts.first?.locale, "en-US")
        XCTAssertEqual(engine.starts.first?.hints, ["TransferMechanism"])
        XCTAssertEqual(bridge.session, "s1")

        engine.onText?("add a transfer", false)
        engine.onText?("add a transfer mechanism", false)
        XCTAssertEqual(send(["op": "stopDictation", "session": "s1"]).reply?["stopped"] as? Bool, true)
        XCTAssertEqual(engine.stops, 1)
        engine.onText?("Add a transfer mechanism.", true)
        engine.onEnd?(nil)

        let sent = events()
        XCTAssertEqual(sent.map { $0["type"] as? String }, ["partial", "partial", "final", "end"])
        XCTAssertEqual(sent[2]["text"] as? String, "Add a transfer mechanism.")
        XCTAssertTrue(sent.allSatisfy { $0["session"] as? String == "s1" })
        XCTAssertNil(sent[3]["error"])
        XCTAssertNil(bridge.session)
    }

    func testStopForAnotherSessionDoesNothing() {
        _ = send(["op": "startDictation", "session": "s1"])
        XCTAssertEqual(send(["op": "stopDictation", "session": "old"]).reply?["stopped"] as? Bool, false)
        XCTAssertEqual(engine.stops, 0)
        XCTAssertEqual(bridge.session, "s1")
    }

    func testCancelDropsTheDictationAndSaysItEnded() {
        _ = send(["op": "startDictation", "session": "s1"])
        XCTAssertEqual(send(["op": "cancelDictation", "session": "s1"]).reply?["stopped"] as? Bool, true)
        XCTAssertEqual(engine.cancels, 1)
        XCTAssertEqual(events().last?["type"] as? String, "end")
        // Text arriving after the cancel is not delivered.
        engine.onText?("late", true)
        XCTAssertEqual(events().count, 1)
    }

    func testANewPressReplacesOneStillOpen() {
        _ = send(["op": "startDictation", "session": "s1"])
        _ = send(["op": "startDictation", "session": "s2"])
        XCTAssertEqual(engine.cancels, 1)
        XCTAssertEqual(bridge.session, "s2")
        XCTAssertEqual(events().first?["session"] as? String, "s1")
        XCTAssertEqual(events().first?["type"] as? String, "end")
    }

    func testTheMicrophoneNeverStaysOpenPastTheLimit() {
        _ = send(["op": "startDictation", "session": "s1"])
        XCTAssertEqual(timers.count, 1)
        timers[0]()
        XCTAssertEqual(engine.stops, 1)
        // A timer from an earlier dictation leaves a later one alone.
        engine.onEnd?(nil)
        _ = send(["op": "startDictation", "session": "s2"])
        timers[0]()
        XCTAssertEqual(engine.stops, 1)
    }

    func testClosingTheWindowClosesTheMicrophone() {
        _ = send(["op": "startDictation", "session": "s1"])
        bridge.cancelAll()
        XCTAssertEqual(engine.cancels, 1)
        XCTAssertNil(bridge.session)
    }

    func testMalformedMessagesAreRefused() {
        XCTAssertNotNil(send("startDictation").error)
        XCTAssertNotNil(send(["op": "startDictation"]).error)
        XCTAssertNotNil(send(["op": "startDictation", "session": ""]).error)
        XCTAssertNotNil(send(["op": "startDictation", "session": String(repeating: "x", count: 65)]).error)
        XCTAssertNotNil(send(["op": "stopDictation"]).error)
        XCTAssertEqual(send(["op": "record"]).error, "pnvSpeech: unknown op 'record'")
        XCTAssertTrue(engine.starts.isEmpty)
    }

    func testOnlyThePageItselfMayDictate() {
        XCTAssertNotNil(send(["op": "startDictation", "session": "s1"], isMainFrame: false).error)
        XCTAssertTrue(engine.starts.isEmpty)
    }

    func testAnOddLocaleIsTheDefault() {
        XCTAssertEqual(SpeechBridge.locale("en-GB"), "en-GB")
        XCTAssertEqual(SpeechBridge.locale("en_US"), "en_US")
        XCTAssertEqual(SpeechBridge.locale("../etc"), "en-US")
        XCTAssertEqual(SpeechBridge.locale(nil), "en-US")
    }

    // MARK: Permissions and refusals

    func testDeniedSpeechPermissionRefusesWithoutAskingAgainOrOpeningTheMicrophone() {
        engine.speechPermission = .denied
        let reply = send(["op": "startDictation", "session": "s1"]).reply
        XCTAssertEqual(reply?["started"] as? Bool, false)
        XCTAssertEqual(reply?["reason"] as? String, "denied")
        XCTAssertTrue((reply?["message"] as? String ?? "").contains("Speech Recognition"))
        XCTAssertEqual(reply?["settingsURL"] as? String, SpeechBridge.speechSettingsURL)
        XCTAssertEqual(engine.speechRequests, 0)
        XCTAssertEqual(engine.microphoneRequests, 0)
        XCTAssertTrue(engine.starts.isEmpty)
        XCTAssertNil(bridge.session)
    }

    func testDeniedMicrophoneRefuses() {
        engine.microphonePermission = .restricted
        let reply = send(["op": "startDictation", "session": "s1"]).reply
        XCTAssertEqual(reply?["reason"] as? String, "denied")
        XCTAssertEqual(reply?["settingsURL"] as? String, SpeechBridge.microphoneSettingsURL)
        XCTAssertTrue(engine.starts.isEmpty)
    }

    func testTheFirstPressAsksAndADenialRefuses() {
        engine.speechPermission = .notDetermined
        engine.speechAnswer = .denied
        let reply = send(["op": "startDictation", "session": "s1"]).reply
        XCTAssertEqual(engine.speechRequests, 1)
        XCTAssertEqual(reply?["reason"] as? String, "denied")
        XCTAssertTrue(engine.starts.isEmpty)
    }

    func testTheFirstPressAsksBothAndStartsWhenAllowed() {
        engine.speechPermission = .notDetermined
        engine.microphonePermission = .notDetermined
        let reply = send(["op": "startDictation", "session": "s1"]).reply
        XCTAssertEqual(engine.speechRequests, 1)
        XCTAssertEqual(engine.microphoneRequests, 1)
        XCTAssertEqual(reply?["started"] as? Bool, true)
    }

    func testNoOnDeviceRecognizerRefusesRatherThanUseAServer() {
        engine.onDevice = false
        let reply = send(["op": "startDictation", "session": "s1"]).reply
        XCTAssertEqual(reply?["reason"] as? String, "unavailable")
        XCTAssertEqual(engine.speechRequests, 0)
        XCTAssertTrue(engine.starts.isEmpty)
    }

    func testAnEngineThatCantStartSaysWhy() {
        engine.startError = .noMicrophone
        let reply = send(["op": "startDictation", "session": "s1"]).reply
        XCTAssertEqual(reply?["reason"] as? String, "noMicrophone")
        XCTAssertNil(bridge.session)
    }

    func testAnEarlyEndCarriesMacOSReason() {
        _ = send(["op": "startDictation", "session": "s1"])
        engine.onEnd?("The audio device stopped")
        XCTAssertEqual(events().last?["error"] as? String, "The audio device stopped")
        XCTAssertNil(bridge.session)
    }

    // MARK: The bundle

    /// macOS ends an app that asks for the microphone or speech recognition
    /// without saying why in its Info.plist, so both reasons must be there.
    func testInfoPlistSaysWhyItWantsTheMicrophoneAndSpeech() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("Resources/Info.plist"))
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        for key in ["NSMicrophoneUsageDescription", "NSSpeechRecognitionUsageDescription"] {
            let text = try XCTUnwrap(plist[key] as? String, key)
            XCTAssertTrue(text.contains("on this Mac"), key)
        }
        let entitlements = try Data(contentsOf: root.appendingPathComponent("Resources/entitlements.plist"))
        let granted = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: entitlements, format: nil) as? [String: Any])
        XCTAssertEqual(granted["com.apple.security.device.audio-input"] as? Bool, true)
    }
}
