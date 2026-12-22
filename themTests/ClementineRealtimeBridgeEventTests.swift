import XCTest
@testable import them

@MainActor
final class ClementineRealtimeBridgeEventTests: XCTestCase {
    func testAssistantFinalJustBeforeUserTranscriptReachesTheSameTurn() async throws {
        let bridge = ClementineRealtimeWebViewBridge()
        var prompt: String?
        var deliveries: [String] = []
        bridge.onUserSpeechStarted = { _ in prompt = nil }
        bridge.onUserTranscriptFinal = { prompt = $0 }
        let receive: (String) -> Void = { reply in
            guard let user = prompt else { return }
            deliveries.append(user + " " + reply)
            prompt = nil
        }
        bridge.onAssistantTranscriptFinal = receive
        bridge.onAssistantTextFinal = receive
        bridge.receiveBridgeMessage(["type": "connected"])
        for (index, kind) in ["assistant_transcript_final", "assistant_text_final"].enumerated() {
            let id = String(index + 1)
            bridge.receiveBridgeMessage(["type": "user_speech_started", "turnID": id])
            bridge.receiveBridgeMessage(["type": kind, "responseOrdinal": index + 1, "text": "Reply " + id])
            try await Task.sleep(for: .milliseconds(100))
            bridge.receiveBridgeMessage(["type": "user_transcript_final", "text": "Prompt " + id])
            XCTAssertEqual(deliveries.last, "Prompt " + id + " Reply " + id)
        }
        bridge.receiveBridgeMessage(["type": "user_speech_started", "turnID": "3"])
        bridge.receiveBridgeMessage(["type": "user_transcript_final", "text": "Prompt 3"])
        bridge.receiveBridgeMessage(["type": "assistant_text_final", "responseOrdinal": 3, "text": "Reply 3"])
        XCTAssertEqual(deliveries, ["Prompt 1 Reply 1", "Prompt 2 Reply 2", "Prompt 3 Reply 3"])
    }

    func testEarlyFinalDoesNotEscapeItsSpeechTurn() async throws {
        for change in ["new speech", "interrupt", "loss", "disconnect", "expiry"] {
            let bridge = ClementineRealtimeWebViewBridge()
            var replies: [String] = []
            bridge.onUserSpeechStarted = { _ in }
            bridge.onUserTranscriptFinal = { _ in }
            bridge.onAssistantTextFinal = { replies.append($0) }
            bridge.receiveBridgeMessage(["type": "connected"])
            bridge.receiveBridgeMessage(["type": "user_speech_started", "turnID": "first"])
            bridge.receiveBridgeMessage(["type": "assistant_text_final", "responseOrdinal": 1, "text": "Old"])
            switch change {
            case "new speech": bridge.receiveBridgeMessage(["type": "user_speech_started", "turnID": "next"])
            case "interrupt": bridge.receiveBridgeMessage(["type": "assistant_interrupted", "responseOrdinal": 1])
            case "loss": bridge.receiveBridgeMessage(["type": "transport_lost", "cause": "data_channel_closed"])
            case "disconnect": bridge.disconnect()
            default: try await Task.sleep(for: .milliseconds(550))
            }
            bridge.receiveBridgeMessage(["type": "user_transcript_final", "text": "Prompt"])
            XCTAssertTrue(replies.isEmpty, change)
        }
    }

    func testFinalTextDoesNotEndAudioThatIsStillPlaying() {
        let bridge = ClementineRealtimeWebViewBridge()
        var speakingChanges: [Bool] = []
        var finalTexts: [String] = []
        var finalTranscripts: [String] = []
        bridge.onAssistantSpeakingChanged = { speakingChanges.append($0) }
        bridge.onAssistantTextFinal = { finalTexts.append($0) }
        bridge.onAssistantTranscriptFinal = { finalTranscripts.append($0) }

        bridge.receiveBridgeMessage(["type": "bridge_ready"])
        bridge.receiveBridgeMessage(["type": "connected"])
        bridge.receiveBridgeMessage([
            "type": "assistant_speaking",
            "responseOrdinal": 1,
        ])
        bridge.receiveBridgeMessage([
            "type": "assistant_text_final",
            "text": "The scene arrives while the voice continues.",
            "responseOrdinal": 1,
        ])
        bridge.receiveBridgeMessage([
            "type": "assistant_transcript_final",
            "text": "The scene arrives while the voice continues.",
            "responseOrdinal": 1,
        ])

        XCTAssertTrue(bridge.isAssistantSpeaking)
        XCTAssertEqual(speakingChanges, [true])
        XCTAssertEqual(finalTexts, ["The scene arrives while the voice continues."])
        XCTAssertEqual(finalTranscripts, ["The scene arrives while the voice continues."])

        bridge.receiveBridgeMessage([
            "type": "assistant_idle",
            "responseOrdinal": 1,
        ])
        XCTAssertFalse(bridge.isAssistantSpeaking)
        XCTAssertEqual(speakingChanges, [true, false])
    }

    func testInterruptedResponseRejectsLateTextAndSpeakingEvents() {
        let bridge = ClementineRealtimeWebViewBridge()
        var finalTexts: [String] = []
        bridge.onAssistantTextFinal = { finalTexts.append($0) }

        bridge.receiveBridgeMessage(["type": "bridge_ready"])
        bridge.receiveBridgeMessage(["type": "connected"])
        bridge.receiveBridgeMessage([
            "type": "assistant_speaking",
            "responseOrdinal": 1,
        ])
        bridge.receiveBridgeMessage([
            "type": "assistant_interrupted",
            "responseOrdinal": 1,
        ])
        bridge.receiveBridgeMessage([
            "type": "assistant_text_final",
            "text": "stale output",
            "responseOrdinal": 1,
        ])
        bridge.receiveBridgeMessage([
            "type": "assistant_speaking",
            "responseOrdinal": 1,
        ])
        bridge.receiveBridgeMessage([
            "type": "assistant_thinking",
            "responseOrdinal": 1,
        ])

        XCTAssertFalse(bridge.isAssistantSpeaking)
        XCTAssertTrue(finalTexts.isEmpty)
        XCTAssertEqual(bridge.activity, .listening)

        bridge.receiveBridgeMessage([
            "type": "assistant_speaking",
            "responseOrdinal": 2,
        ])
        bridge.receiveBridgeMessage([
            "type": "assistant_text_final",
            "text": "fresh output",
            "responseOrdinal": 2,
        ])

        XCTAssertTrue(bridge.isAssistantSpeaking)
        XCTAssertEqual(finalTexts, ["fresh output"])
    }

    func testReconnectResetsCancelledOrdinalAndRecoversFromFailure() {
        let bridge = ClementineRealtimeWebViewBridge()
        var finalTexts: [String] = []
        bridge.onAssistantTextFinal = { finalTexts.append($0) }

        bridge.receiveBridgeMessage(["type": "bridge_ready"])
        bridge.receiveBridgeMessage(["type": "connected"])
        bridge.receiveBridgeMessage([
            "type": "assistant_interrupted",
            "responseOrdinal": 5,
        ])
        bridge.receiveBridgeMessage([
            "type": "error",
            "message": "Connection dropped.",
        ])
        XCTAssertEqual(bridge.status, .failed("Connection dropped."))

        bridge.receiveBridgeMessage(["type": "connecting"])
        bridge.receiveBridgeMessage(["type": "connected"])
        bridge.receiveBridgeMessage([
            "type": "assistant_speaking",
            "responseOrdinal": 1,
        ])
        bridge.receiveBridgeMessage([
            "type": "assistant_text_final",
            "text": "Recovered response",
            "responseOrdinal": 1,
        ])

        XCTAssertEqual(bridge.status, .live)
        XCTAssertTrue(bridge.isAssistantSpeaking)
        XCTAssertEqual(finalTexts, ["Recovered response"])
    }

    func testLatencyEventsUseTheSameDictionaryAndJSONMessageBoundary() throws {
        let bridge = ClementineRealtimeWebViewBridge()
        var events: [ClementineRealtimeLatencyEvent] = []
        bridge.onLatencyEvent = { events.append($0) }

        bridge.receiveBridgeMessage([
            "type": "latency_turn_started",
            "turnID": "realtime-1",
            "networkClass": "constrained",
        ])
        let json = try XCTUnwrap(
            "{\"type\":\"latency_first_audio\",\"turnID\":\"realtime-1\",\"elapsedMs\":725}"
                .data(using: .utf8)
        )
        bridge.receiveBridgeMessage(try XCTUnwrap(String(data: json, encoding: .utf8)))

        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events[0].kind, .turnStarted)
        XCTAssertEqual(events[0].networkClass, .constrained)
        XCTAssertEqual(events[1].kind, .firstAudio)
        XCTAssertEqual(events[1].elapsedMilliseconds, 725)
    }

    func testTransportLossIsStructuredAndDeduplicatedPerConnection() {
        let bridge = ClementineRealtimeWebViewBridge()
        var losses: [ClementineRealtimeConnectionLoss] = []
        bridge.onConnectionLost = { losses.append($0) }

        bridge.receiveBridgeMessage(["type": "bridge_ready"])
        bridge.receiveBridgeMessage(["type": "connected"])
        let payload: [String: Any] = [
            "type": "transport_lost",
            "cause": "data_channel_closed",
            "message": "event channel closed",
            "connectionGeneration": 4,
            "turnID": "turn-4",
            "userTranscript": "Finish the ferry scene.",
            "transcriptIsFinal": true,
            "assistantResponseActive": true,
            "recoverable": true,
            "credentialRefreshRecommended": true,
        ]
        bridge.receiveBridgeMessage(payload)
        bridge.receiveBridgeMessage(payload)

        XCTAssertEqual(losses.count, 1)
        XCTAssertEqual(losses[0].cause, .dataChannelClosed)
        XCTAssertTrue(losses[0].hasRepairableTurn)
        XCTAssertEqual(bridge.status, .failed("event channel closed"))
    }

    func testIntentionalDisconnectDoesNotRequestRecovery() {
        let bridge = ClementineRealtimeWebViewBridge()
        var lossCount = 0
        bridge.onConnectionLost = { _ in lossCount += 1 }

        bridge.receiveBridgeMessage(["type": "bridge_ready"])
        bridge.receiveBridgeMessage(["type": "connected"])
        bridge.receiveBridgeMessage([
            "type": "disconnected",
            "intentional": true,
            "recoverable": false,
        ])

        XCTAssertEqual(lossCount, 0)
        XCTAssertEqual(bridge.status, .ready)
    }

    func testProjectGroundingUpdateEventsPreserveRevisionAndDoNotDropConnection() {
        let bridge = ClementineRealtimeWebViewBridge()
        var appliedRevisions: [String] = []
        var failures: [(String, String)] = []
        var groundingEvents: [ClementineRealtimeGroundingEvent] = []
        bridge.onProjectGroundingEvent = { groundingEvents.append($0) }
        bridge.onProjectGroundingUpdated = { appliedRevisions.append($0) }
        bridge.onProjectGroundingUpdateFailed = { failures.append(($0, $1)) }

        bridge.receiveBridgeMessage(["type": "bridge_ready"])
        bridge.receiveBridgeMessage(["type": "connected"])
        bridge.receiveBridgeMessage([
            "type": "project_grounding_updated",
            "revision": "memory-v12|screenplay_question_resolved|split-ferries",
            "attempt": 2,
            "elapsedMs": 940,
            "responseDeferred": true,
        ])
        bridge.receiveBridgeMessage([
            "type": "project_grounding_update_failed",
            "revision": "memory-v13|canon_correction|split-ferries",
            "message": "Provider rejected the update.",
        ])

        XCTAssertEqual(
            appliedRevisions,
            ["memory-v12|screenplay_question_resolved|split-ferries"]
        )
        XCTAssertEqual(failures.first?.0, "memory-v13|canon_correction|split-ferries")
        XCTAssertEqual(failures.first?.1, "Provider rejected the update.")
        XCTAssertEqual(groundingEvents.map(\.kind), [.updated, .failed])
        XCTAssertEqual(groundingEvents.first?.attempt, 2)
        XCTAssertEqual(groundingEvents.first?.elapsedMilliseconds, 940)
        XCTAssertEqual(groundingEvents.first?.responseDeferred, true)
        XCTAssertEqual(bridge.status, .live)
    }
}
