import XCTest
@testable import them

@MainActor
final class StudioResponseStreamingTests: XCTestCase {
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
