import XCTest
@testable import them

@MainActor
final class StudioResponseStreamingTests: XCTestCase {
    func testRealtimeDuplicateFinalCannotRebindClosedStudioTurnToAnotherProject() {
        let bridge = ScreenplayLiveDraftBridge.shared
        let previousModel = bridge.draftEditorModel
        let suite = "RealtimeCompletion.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            bridge.draftEditorModel = previousModel
            defaults.removePersistentDomain(forName: suite)
        }
        func model(_ project: String) -> ScreenplayStudioViewModel {
            let model = ScreenplayStudioViewModel(localDraftRecoveryStore:
                ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: project))
            model.autosaveEnabled = false
            model.selectedProjectID = project
            return model
        }
        var generation = 1
        let backend = BackendClient(persistBackendBaseURL: false, turnIdentity: { _ in
            (BackendAuthRequestIdentity(sessionEpoch: generation, userID: "writer", clientToken: "", accessToken: ""),
             ScreenplayStudioAuthContext(userID: "writer", sessionIntentGeneration: generation))
        })
        func submit(_ transcript: String) -> RealtimePendingTurn {
            RealtimePendingTurn(transcript: transcript, owner: bridge.captureTurnOwner(using: backend))
        }
        var first: ScreenplayStudioViewModel? = model("project-a")
        bridge.draftEditorModel = first
        let original = submit("Continue A")
        var pending: RealtimePendingTurn? = original
        XCTAssertTrue(original.canDeliver(whilePending: pending, using: backend))

        let transport = ClementineRealtimeWebViewBridge()
        var deliveries: [String] = []
        let receive: (String) -> Void = { reply in
            guard let turn = pending, turn.claim(whilePending: pending) else { return }
            if turn.canDeliver(whilePending: pending, using: backend) {
                deliveries.append(turn.transcript + " " + reply)
            }
            pending = nil
        }
        transport.onAssistantTextFinal = receive
        transport.onAssistantTranscriptFinal = receive
        transport.receiveBridgeMessage(["type": "bridge_ready"])
        transport.receiveBridgeMessage(["type": "connected"])
        func send(_ type: String, ordinal: Int) {
            transport.receiveBridgeMessage(["type": type, "text": "Reply", "responseOrdinal": ordinal])
        }

        first = nil
        XCTAssertNil(bridge.draftEditorModel)
        send("assistant_text_final", ordinal: 1) // output_text.done on Home
        XCTAssertTrue(original.claimed)
        XCTAssertNil(pending)
        let second = model("project-b")
        bridge.draftEditorModel = second
        defer { withExtendedLifetime(second) {} }
        send("assistant_text_final", ordinal: 1) // response.done after opening B
        send("assistant_transcript_final", ordinal: 1)
        XCTAssertTrue(deliveries.isEmpty)

        let interrupted = submit("Interrupted")
        var speechOwner: BackendClient.TurnOwner?
        transport.onUserSpeechStarted = { _ in
            pending = nil
            speechOwner = bridge.captureTurnOwner(using: backend)
        }
        transport.onUserTranscriptFinal = { user in
            defer { speechOwner = nil }
            guard let owner = speechOwner, backend.acceptsTurnResult(owner) else { return }
            pending = RealtimePendingTurn(transcript: user, owner: owner)
        }
        transport.receiveBridgeMessage(["type": "user_speech_started", "turnID": "next"])
        transport.receiveBridgeMessage(["type": "user_transcript_final", "text": "Continue B"])
        send("assistant_text_final", ordinal: 1)
        XCTAssertFalse(pending?.claimed ?? true)
        XCTAssertFalse(interrupted.claim(whilePending: pending))
        XCTAssertFalse(interrupted.canDeliver(whilePending: pending, using: backend))
        send("assistant_text_final", ordinal: 2)
        send("assistant_text_final", ordinal: 2)
        pending = submit("Transcript B")
        send("assistant_transcript_final", ordinal: 3)
        send("assistant_text_final", ordinal: 3)
        XCTAssertEqual(deliveries, ["Continue B Reply", "Transcript B Reply"])

        for ordinal in 4...6 {
            transport.receiveBridgeMessage(["type": "user_speech_started", "turnID": String(ordinal)])
            send("assistant_text_final", ordinal: ordinal)
            if ordinal == 4 { second.selectedProjectID = "project-c" }
            if ordinal == 5 { generation += 1 }
            transport.receiveBridgeMessage(["type": "user_transcript_final", "text": "Early " + String(ordinal)])
            XCTAssertNil(pending)
        }
        XCTAssertEqual(deliveries, ["Continue B Reply", "Transcript B Reply", "Early 6 Reply"])
    }

    func testPlaybackCompletionSeparatesDraftOwnershipFromMicrophoneTeardown() {
        let bridge = ScreenplayLiveDraftBridge.shared
        let previousModel = bridge.draftEditorModel
        let suite = "PlaybackCompletion.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let model = ScreenplayStudioViewModel(localDraftRecoveryStore:
            ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: "local-draft"))
        model.autosaveEnabled = false
        model.selectedProjectID = "project-a"
        model.fountainDraft = "Before the turn."
        bridge.draftEditorModel = model
        defer {
            bridge.draftEditorModel = previousModel
            defaults.removePersistentDomain(forName: suite)
        }

        let origin = bridge.streamOrigin()
        func action(goodbye: Bool, remainder: Bool = false, waiting: Bool = false,
                    active: String = "talk-a") -> TalkPlaybackCompletion {
            TalkPlaybackCompletion.resolve(
                turnID: "talk-a", activeTurnID: active, documentIsCurrent: bridge.isCurrent(origin),
                waitingForResponse: waiting, hasRemainder: remainder,
                goodbye: goodbye, loopEnabled: !goodbye
            )
        }
        XCTAssertEqual(action(goodbye: false, waiting: true), .waitForResponse)
        XCTAssertEqual(action(goodbye: true, remainder: true), .playRemainder)
        XCTAssertEqual(action(goodbye: true), .finish(completeDraft: true, stopListening: true))
        XCTAssertEqual(action(goodbye: false), .finish(completeDraft: true, stopListening: false))
        XCTAssertEqual(action(goodbye: true, active: "talk-b"), .superseded)

        model.fountainDraft = "" // Undo while the assistant is still speaking.
        for remainder in [false, true] {
            XCTAssertEqual(action(goodbye: true, remainder: remainder), .finish(completeDraft: false, stopListening: true))
            XCTAssertEqual(action(goodbye: false, remainder: remainder), .finish(completeDraft: false, stopListening: false))
            XCTAssertEqual(action(goodbye: true, remainder: remainder, active: "talk-b"), .superseded)
        }

        let nextOrigin = bridge.streamOrigin()
        model.selectedProjectID = "project-b"
        for remainder in [false, true] {
            let completion = TalkPlaybackCompletion.resolve(
                turnID: "talk-b", activeTurnID: "talk-b", documentIsCurrent: bridge.isCurrent(nextOrigin),
                waitingForResponse: false, hasRemainder: remainder, goodbye: true, loopEnabled: false
            )
            XCTAssertEqual(completion, .finish(completeDraft: false, stopListening: true))
        }
    }

    func testStudioStreamsWheneverTheStudioSurfaceIsActive() {
        XCTAssertTrue(StudioResponseStreamingPolicy.shouldStream(isStudioSurfaceActive: true))
        XCTAssertFalse(StudioResponseStreamingPolicy.shouldStream(isStudioSurfaceActive: false))
    }

    func testStreamingAccumulatorPreservesScreenplayLineBreaksAcrossDeltas() {
        let heading = StudioResponseStreamingPolicy.appending(
            delta: "INT. ARCHIVE - NIGHT\n\n",
            to: ""
        )
        let page = StudioResponseStreamingPolicy.appending(
            delta: "MARA\nThe locker clicks open.",
            to: heading
        )

        XCTAssertEqual(page, "INT. ARCHIVE - NIGHT\n\nMARA\nThe locker clicks open.")
    }

    func testFirstStableSentenceCanSpeakBeforeResponseFinishes() {
        var segmenter = StreamingSpeechSegmenter()

        XCTAssertEqual(segmenter.ingest(cumulativeText: "I think Mara needs"), [])
        XCTAssertEqual(
            segmenter.ingest(cumulativeText: "I think Mara needs to lie here. Then Eli sees the receipt"),
            ["I think Mara needs to lie here."]
        )
        XCTAssertEqual(
            segmenter.ingest(cumulativeText: "I think Mara needs to lie here. Then Eli sees the receipt.", isFinal: true),
            ["Then Eli sees the receipt."]
        )
    }

    func testLongSentenceEmitsAtAWordBoundaryWithoutWaitingForPunctuation() {
        var segmenter = StreamingSpeechSegmenter()
        let partial = "The pressure keeps climbing because Mara has hidden the ferry manifest from Eli while June waits beside the locked gate and the last departure begins pulling away"

        let phrases = segmenter.ingest(cumulativeText: partial)

        XCTAssertEqual(phrases.count, 1)
        XCTAssertFalse(phrases[0].hasSuffix("aw"))
        XCTAssertLessThan(phrases[0].count, partial.count)
    }

    func testFinalFlushDoesNotRepeatAlreadySpokenText() {
        var segmenter = StreamingSpeechSegmenter()

        XCTAssertEqual(
            segmenter.ingest(cumulativeText: "The door opens. Mara freezes"),
            ["The door opens."]
        )
        XCTAssertEqual(
            segmenter.ingest(cumulativeText: "The door opens. Mara freezes.", isFinal: true),
            ["Mara freezes."]
        )
    }

    func testScreenplayMarkupIsCleanedForSpeech() {
        XCTAssertEqual(
            StreamingSpeechSegmenter.speakableText("```fountain\nINT. KITCHEN - NIGHT\n```"),
            "Interior. KITCHEN - NIGHT"
        )
    }

    func testAdaptiveSpeechUsesSmallInitialChunkBeforePlaybackStarts() {
        let estimator = StreamingSpeechNetworkEstimator()

        XCTAssertEqual(estimator.profile, .initial)
        XCTAssertLessThan(
            StreamingSpeechChunkProfile.initial.forcedCharacters,
            StreamingSpeechChunkProfile.balanced.forcedCharacters
        )
    }

    func testAdaptiveSpeechRecognizesFastSteadyStreamAfterPlaybackStarts() {
        var estimator = StreamingSpeechNetworkEstimator()
        let start = Date(timeIntervalSince1970: 1_000)

        estimator.observe(cumulativeText: String(repeating: "a", count: 48), at: start)
        estimator.observe(
            cumulativeText: String(repeating: "a", count: 96),
            at: start.addingTimeInterval(0.10)
        )
        estimator.markPlaybackStarted()

        XCTAssertEqual(estimator.networkClass, .fast)
        XCTAssertEqual(estimator.profile, .fast)
    }

    func testAdaptiveSpeechBuildsLargerBufferForConstrainedStream() {
        var estimator = StreamingSpeechNetworkEstimator()
        let start = Date(timeIntervalSince1970: 1_000)

        estimator.observe(cumulativeText: String(repeating: "a", count: 40), at: start)
        estimator.observe(
            cumulativeText: String(repeating: "a", count: 52),
            at: start.addingTimeInterval(0.60)
        )
        estimator.markPlaybackStarted()

        XCTAssertEqual(estimator.networkClass, .constrained)
        XCTAssertEqual(estimator.profile, .constrained)
        XCTAssertGreaterThan(
            estimator.profile.forcedCharacters,
            StreamingSpeechChunkProfile.fast.forcedCharacters
        )
    }
}
