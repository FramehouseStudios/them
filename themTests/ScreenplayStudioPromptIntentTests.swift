import XCTest
@testable import them

final class ScreenplayStudioPromptIntentTests: XCTestCase {
    @MainActor
    func testTypedSubmissionWaitsForItsOwnWriteAndRejectsLateSuccessOrFailure() async throws {
        let bridge = ScreenplayLiveDraftBridge.shared
        let previous = bridge.draftEditorModel
        let model = ScreenplayStudioViewModel()
        model.autosaveEnabled = false
        model.selectedProjectID = "project-a"
        bridge.draftEditorModel = model
        defer { bridge.draftEditorModel = previous }
        let submission = StudioPromptSubmission(requestID: "typed-a", projectID: "project-a", origin: bridge.streamOrigin())
        func current(_ request: String = "typed-a") -> Bool {
            submission.isCurrent(in: bridge, project: model.selectedProjectID, activeRequest: request)
        }
        func write(_ request: String, project: String = "project-a") -> ScreenplayCommittedWrite {
            ScreenplayCommittedWrite(id: UUID(), studioRequestID: request, writeID: "w", projectID: project,
                previousDraft: "", committedDraft: "Train", insertedText: "Train", replacementApplied: false,
                replacedWriteID: nil, startLine: 1, endLine: 1, committedAt: Date())
        }
        XCTAssertTrue(current())
        XCTAssertFalse(current("typed-b"))
        XCTAssertFalse(submission.matches(write("previous")))
        XCTAssertFalse(submission.matches(write("typed-a", project: "project-b")))
        model.publishNativeEditorDraft("Train")
        await Task.yield()
        XCTAssertTrue(current())
        XCTAssertTrue(submission.matches(write("typed-a")))
        model.selectedProjectID = "project-b"
        await Task.yield()
        XCTAssertFalse(current())
        model.selectedProjectID = "project-a"
        XCTAssertFalse(current())
    }

    @MainActor
    func testRetiringTypedSpeechEndsOnlyItsOwnTurn() async {
        let player = StreamingSpeechPlayer()
        var ended: [String] = []
        player.onPlaybackEnded = { ended.append($0) }
        player.begin(turnID: "old")
        player.cancel(turnID: "old")
        XCTAssertFalse(player.isAcceptingText)
        XCTAssertEqual(ended, ["old"])
        player.begin(turnID: "new")
        player.cancel(turnID: "old")
        XCTAssertTrue(player.isAcceptingText)
        XCTAssertEqual(player.activeTurnID, "new")
        player.cancel(turnID: "new")
        XCTAssertEqual(ended, ["old", "new"])
    }

    #if DEBUG || os(macOS)
    func testDebugPromptsPreferKnownCharactersThenSkipInstructionWords() {
        XCTAssertEqual(debugMentionedCharacterName(from: "Write Lucy and MARA"), "Mara")
        XCTAssertEqual(debugMentionedCharacterName(from: "Rewrite Scene for Nora"), "Nora")
        XCTAssertNil(debugMentionedCharacterName(from: "Continue the Story"))
    }
    #endif

    func testEveryIntentPreparesAUniqueActionableModelInstruction() {
        let prompt = "  Make the midpoint choice harder.  "
        let advice = ScreenplayStudioScreen.StudioPromptIntent.advice.preparing(prompt)
        let rewrite = ScreenplayStudioScreen.StudioPromptIntent.rewrite.preparing(prompt)
        let voicePin = ScreenplayStudioScreen.StudioPromptIntent.voicePin.preparing(prompt)
        let prepared = [advice, rewrite, voicePin]

        XCTAssertEqual(Set(prepared).count, 3)
        XCTAssertTrue(prepared.allSatisfy { $0.contains("Writer request: Make the midpoint choice harder.") })
        XCTAssertTrue(advice.contains("actionable story advice"))
        XCTAssertTrue(rewrite.contains("screenplay-ready rewritten material"))
        XCTAssertTrue(voicePin.contains("companion-side development guidance"))
    }

    func testIntentPreparationRejectsEmptyInputInsteadOfSendingAStyleOnlyPrompt() {
        for intent in ScreenplayStudioScreen.StudioPromptIntent.allCases {
            XCTAssertEqual(intent.preparing(" \n "), "")
        }
    }

    func testIntentCompatibilityNeverCommitsNotesOrAdviceAsPageCopy() {
        XCTAssertEqual(
            ScreenplayStudioScreen.StudioPromptIntent.voicePin.compatible(routesToPage: true),
            .rewrite
        )
        XCTAssertEqual(
            ScreenplayStudioScreen.StudioPromptIntent.advice.compatible(routesToPage: true),
            .rewrite
        )
        XCTAssertEqual(
            ScreenplayStudioScreen.StudioPromptIntent.rewrite.compatible(routesToPage: false),
            .advice
        )
        XCTAssertEqual(
            ScreenplayStudioScreen.StudioPromptIntent.voicePin.compatible(routesToPage: false),
            .voicePin
        )
    }

    func testLivePageWriteStripsSayPrefixAndRoutesToRewriteOnPage() throws {
        let plan = try XCTUnwrap(
            ScreenplayStudioLiveIntentComposerPlanner.make(
                rawPrompt: "Say: write the next beat and make the choice irreversible",
                intentKind: .screenplayPageWrite
            )
        )
        XCTAssertEqual(plan.prompt, "write the next beat and make the choice irreversible")
        XCTAssertEqual(plan.routingMode, .page)
        XCTAssertEqual(plan.intent, .rewrite)
    }

    func testLiveStoryAskStripsAskPrefixAndStaysInAdviceVoicePin() throws {
        let plan = try XCTUnwrap(
            ScreenplayStudioLiveIntentComposerPlanner.make(
                rawPrompt: "ASK: what does this character want most?",
                intentKind: .storyDevelopment
            )
        )
        XCTAssertEqual(plan.prompt, "what does this character want most?")
        XCTAssertEqual(plan.routingMode, .voicePin)
        XCTAssertEqual(plan.intent, .advice)
    }
}
