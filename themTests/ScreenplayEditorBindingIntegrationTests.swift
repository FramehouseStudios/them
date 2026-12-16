import XCTest
import SwiftUI
import ScreenplayStudio
@testable import them
#if os(iOS)
import UIKit

@MainActor
final class ScreenplayEditorBindingIntegrationTests: XCTestCase {
    private final class FocusedTextView: UITextView {
        override var isFirstResponder: Bool { true }
    }

    func testStudioPreviewCleanupLeavesPageInsertionAloneAndStillCancelsAPreview() {
        let bridge = ScreenplayLiveDraftBridge.shared
        let oldInsertion = bridge.pendingInsertion
        let oldPreview = bridge.isStreamingDraftPreviewActive
        let oldStatus = bridge.autoInsertStatusText
        let oldProgress = bridge.streamingProgress
        defer {
            bridge.pendingInsertion = oldInsertion
            bridge.isStreamingDraftPreviewActive = oldPreview
            bridge.autoInsertStatusText = oldStatus
            bridge.streamingProgress = oldProgress
        }

        // Opening Studio again after the voice reply cleans up any speculative
        // preview. The editor may still be consuming the actual page at that point.
        bridge.isStreamingDraftPreviewActive = false
        for mode in [ScreenplayInsertionRequest.Mode.streamInsertProgress, .streamInsertFinalize] {
            let page = ScreenplayInsertionRequest(text: "A red lamp comes on.", mode: mode)
            bridge.pendingInsertion = page
            bridge.cancelStreamingVoiceTurnPreview()
            XCTAssertEqual(bridge.pendingInsertion, page)
        }

        bridge.cancelStream(reason: .cancel)
        XCTAssertEqual(bridge.pendingInsertion?.mode, .streamInsertCancel, "Stop must still cancel an insertion.")
        bridge.pendingInsertion = ScreenplayInsertionRequest(text: "Preview", mode: .streamPreview)
        bridge.isStreamingDraftPreviewActive = true
        bridge.cancelStreamingVoiceTurnPreview()
        XCTAssertFalse(bridge.isStreamingDraftPreviewActive)
        XCTAssertEqual(bridge.pendingInsertion?.mode, .streamCancel)
    }

    func testUnfocusedSceneSurvivesRefreshAndOnlyPublishesCompleteText() {
        var model = ""
        var changes: [String] = []
        let coordinator = makeCoordinator(text: Binding(get: { model }, set: { model = $0; changes.append($0) }))
        let editor = UITextView()
        coordinator.textView = editor
        editor.text = model
        let opening = "A violet lamp glows."
        let second = opening + "\n\nA light from the window reaches the stairs."
        let page = second + "\n\nThe lamp goes dark."
        for frame in [opening, second] {
            coordinator.applyInsertion(ScreenplayInsertionRequest(text: frame, mode: .streamInsertProgress))
            coordinator.textViewDidChange(editor) // attribute-only notification
            coordinator.reconcileModelText(in: editor, documentDidChange: false)
            XCTAssertFalse(editor.isFirstResponder)
            XCTAssertEqual(editor.text, frame)
            XCTAssertTrue(changes.isEmpty, "The account must never receive a partial scene.")
        }
        coordinator.applyInsertion(ScreenplayInsertionRequest(text: page, mode: .streamInsertFinalize))
        XCTAssertEqual(editor.text, page)
        XCTAssertEqual(changes, [page])
    }

    func testUnfocusedFinalFrameSurvivesRerenderBeforeBindingAcknowledgesIt() async {
        var model = ""
        var active: ScreenplayInsertionRequest?
        let coordinator = makeNativeEditor(text: Binding(get: { model }, set: { model = $0 }),
            insertion: Binding(get: { active }, set: { active = $0 })).makeCoordinator()
        let editor = UITextView()
        coordinator.textView = editor
        editor.text = model
        let page = "A red light.\n\nShe shields her eyes."
        for mode in [ScreenplayInsertionRequest.Mode.streamInsertProgress, .streamInsertFinalize] {
            let frame = ScreenplayInsertionRequest(text: mode == .streamInsertProgress ? "A red light." : page, mode: mode)
            active = frame
            coordinator.beginRepresentableUpdate()
            coordinator.applyInsertion(frame)
            coordinator.endRepresentableUpdate()
            coordinator.reconcileModelText(in: editor, documentDidChange: false)
            XCTAssertEqual(editor.text, frame.text)
            await drainDeferredPublication()
        }
        coordinator.reconcileModelText(in: editor, documentDidChange: false)
        XCTAssertEqual(editor.text, page)
        XCTAssertEqual(model, page)
        XCTAssertNil(active)
    }

    func testReplacedDraftRejectsLateProgressFinishAndRollback() {
        let selection = ScreenplayLiveDraftBridge.shared.editorProjectSelectionID
        let stream = ScreenplayInsertionRequest.Stream(selectionID: selection, documentID: "project-a")
        for replacement in ["", "The newer edit is deliberately longer than the old partial scene.", "Different.", "👩🏻‍🚀"] {
            var model = ""
            let coordinator = makeCoordinator(text: Binding(get: { model }, set: { model = $0 }))
            coordinator.parent.selectionID = selection
            let editor = UITextView()
            coordinator.textView = editor
            editor.text = model
            coordinator.applyInsertion(ScreenplayInsertionRequest(
                text: "A red lamp comes on.", mode: .streamInsertProgress, stream: stream))
            XCTAssertEqual(editor.text, "A red lamp comes on.")
            model = replacement
            coordinator.parent.externalMutationRevision += 1
            coordinator.reconcileModelText(in: editor, documentDidChange: false)
            for mode in [ScreenplayInsertionRequest.Mode.streamInsertProgress, .streamInsertFinalize, .streamInsertCancel] {
                coordinator.applyInsertion(ScreenplayInsertionRequest(text: "Old scene.", mode: mode, stream: stream))
                XCTAssertEqual(editor.text, replacement)
                XCTAssertEqual(model, replacement)
            }
        }
    }

    private func reveal(_ mode: ScreenplayInsertionRequest.Mode,
                        stream: ScreenplayInsertionRequest.Stream, page: String,
                        visible: Int? = nil) -> ScreenplayInsertionRequest {
        let anchor = ScreenplayPageAnchor(projectId: stream.documentID, sceneId: "", beatId: nil,
            scriptNodeId: "", pageIndex: nil, rangeStart: 0, rangeEnd: page.utf16.count,
            anchorLine: 1, anchorEndLine: nil, insertMode: nil)
        let timeline = ScreenplayDialogueTimelineRevision(turnId: "turn", revisionId: "r", audioAssetId: "",
            durationMs: 500, documentRevisionId: "", insertionAnchor: anchor, segments: [])
        let state = ScreenplayVoiceRevealPresentationState(sessionID: stream.id.uuidString, timeline: timeline,
            visibleUTF16Length: visible ?? (mode == .voiceRevealPrepare ? 0 : page.utf16.count),
            activeSegmentID: nil, phase: mode == .voiceRevealFinalize ? .completed : .playing)
        return ScreenplayInsertionRequest(text: page, mode: mode, voiceRevealState: state, stream: stream)
    }

    func testStreamingCommitKeepsAnEmptyUndoBaseAcrossPreviews() async throws {
        var model = ""
        var active: ScreenplayInsertionRequest?
        var write: ScreenplayCommittedWrite?
        let parent = makeNativeEditor(
            text: Binding(get: { model }, set: { model = $0 }),
            insertion: Binding(get: { active }, set: { active = $0 }),
            lastWrite: Binding(get: { write }, set: { write = $0 }))
        let coordinator = parent.makeCoordinator()
        let editor = UITextView()
        coordinator.textView = editor
        for text in ["Rain", "Rain falls", "Rain falls."] {
            let request = ScreenplayInsertionRequest(text: text, mode: text.hasSuffix(".") ? .streamCommit : .streamPreview)
            active = request
            coordinator.applyInsertion(request)
            await drainDeferredPublication()
        }
        let result = try XCTUnwrap(write)
        XCTAssertEqual(result.previousDraft, "")
        XCTAssertEqual(result.committedDraft, model)
        XCTAssertTrue(model.contains("Rain falls."))
    }

    func testSyncedPageSurvivesCoalescedPlaybackAndUnfocusedRenders() async {
        let page = "A red lamp glows.\n\nMARA\nJosé?"
        let stream = ScreenplayInsertionRequest.Stream(
            selectionID: ScreenplayLiveDraftBridge.shared.editorProjectSelectionID, documentID: "project-a")
        var model = ""
        var changes: [String] = []
        var active: ScreenplayInsertionRequest?
        var write: ScreenplayCommittedWrite?
        var parent = makeNativeEditor(
            text: Binding(get: { model }, set: { model = $0; changes.append($0) }),
            insertion: Binding(get: { active }, set: { active = $0 }),
            lastWrite: Binding(get: { write }, set: { write = $0 }))
        parent.selectionID = stream.selectionID
        let coordinator = parent.makeCoordinator()
        let editor = UITextView()
        coordinator.textView = editor
        editor.text = model
        for mode in [ScreenplayInsertionRequest.Mode.voiceRevealPrepare, .voiceRevealUpdate, .voiceRevealFinalize] {
            let request = reveal(mode, stream: stream, page: page)
            active = request
            coordinator.beginRepresentableUpdate()
            coordinator.reconcileModelText(in: editor, documentDidChange: false)
            coordinator.applyInsertion(request)
            coordinator.endRepresentableUpdate()
            coordinator.reconcileModelText(in: editor, documentDidChange: false)
            XCTAssertEqual(editor.text, mode == .voiceRevealPrepare ? "" : page)
            if mode != .voiceRevealPrepare { await drainDeferredPublication() }
        }
        XCTAssertEqual(changes, [page])
        XCTAssertEqual(write?.committedDraft, page)
        XCTAssertEqual(write?.previousDraft, "")
        XCTAssertNil(active)
    }

    func testSupersededVoiceRevealCannotReplaceAnEditOrMoveToAnotherProject() {
        let stream = ScreenplayInsertionRequest.Stream(
            selectionID: ScreenplayLiveDraftBridge.shared.editorProjectSelectionID, documentID: "project-a")
        for project in ["project-a", "project-b"] {
            var model = ""
            let coordinator = makeCoordinator(text: Binding(get: { model }, set: { model = $0 }))
            coordinator.parent.selectionID = stream.selectionID
            let editor = UITextView()
            coordinator.textView = editor
            editor.text = ""
            let page = "A door opens."
            coordinator.applyInsertion(reveal(.voiceRevealUpdate, stream: stream, page: page))
            XCTAssertEqual(editor.text, page)
            model = "A new draft."
            coordinator.parent.documentID = project
            coordinator.parent.externalMutationRevision += 1
            coordinator.reconcileModelText(in: editor, documentDidChange: project != "project-a")
            for mode in [ScreenplayInsertionRequest.Mode.voiceRevealUpdate, .voiceRevealFinalize, .voiceRevealCancel] {
                coordinator.applyInsertion(reveal(mode, stream: stream, page: page))
                XCTAssertEqual(model, "A new draft.")
                XCTAssertEqual(editor.text, model)
            }
        }
    }

    func testTakingBackThePageNeverPublishesUnplayedWords() {
        let stream = ScreenplayInsertionRequest.Stream(
            selectionID: ScreenplayLiveDraftBridge.shared.editorProjectSelectionID, documentID: "project-a")
        let page = "A bell rings. The hidden ending."
        for key in ["!", "\n", "replacement", "stop"] {
            var model = "The lights go out."
            var active: ScreenplayInsertionRequest?
            let coordinator = makeNativeEditor(text: Binding(get: { model }, set: { model = $0 }),
                insertion: Binding(get: { active }, set: { active = $0 })).makeCoordinator()
            coordinator.parent.selectionID = stream.selectionID
            let editor = UITextView()
            editor.text = model
            editor.selectedRange = NSRange(location: 0, length: 0)
            coordinator.textView = editor
            let partial = reveal(.voiceRevealUpdate, stream: stream, page: page, visible: 13)
            active = partial
            coordinator.applyInsertion(partial)
            XCTAssertEqual(model, "The lights go out.")
            XCTAssertTrue(editor.text.hasPrefix("A bell rings."))
            XCTAssertFalse(editor.text.contains("hidden"))
            if key == "replacement" {
                let next = ScreenplayInsertionRequest(text: "A knock.", mode: .streamInsertFinalize,
                    stream: .init(selectionID: stream.selectionID, documentID: stream.documentID))
                active = next
                coordinator.applyInsertion(next)
                XCTAssertTrue(model.contains("A knock."))
                XCTAssertFalse(model.contains("bell"))
            } else if key == "stop" {
                coordinator.applyInsertion(ScreenplayInsertionRequest(text: "", mode: .streamInsertCancel))
                XCTAssertEqual(model, "The lights go out.")
            } else {
                editor.selectedRange = NSRange(location: 13, length: 0)
                if coordinator.textView(editor, shouldChangeTextIn: editor.selectedRange, replacementText: key) {
                    editor.insertText(key)
                    coordinator.textViewDidChange(editor)
                }
                XCTAssertTrue(model.hasPrefix("A bell rings." + key))
            }
            let afterTakeover = model
            coordinator.applyInsertion(reveal(.voiceRevealFinalize, stream: stream, page: page))
            XCTAssertEqual(editor.text, afterTakeover)
            XCTAssertEqual(model, afterTakeover)
            XCTAssertFalse(model.contains("hidden"))
            XCTAssertTrue(model.hasSuffix("The lights go out."))
        }
    }

    func testShortVoiceInsertionStaysWithItsOriginalDraft() throws {
        let bridge = ScreenplayLiveDraftBridge.shared
        let previousProject = bridge.preferredProjectID
        let previousInsertion = bridge.pendingInsertion
        let previousStatus = bridge.autoInsertStatusText
        let previousProgress = bridge.streamingProgress
        defer {
            bridge.preferredProjectID = previousProject
            bridge.pendingInsertion = previousInsertion
            bridge.autoInsertStatusText = previousStatus
            bridge.streamingProgress = previousProgress
        }

        bridge.preferredProjectID = "project-a"
        let selection = bridge.editorProjectSelectionID
        let line = "The dial clicks."
        bridge.streamInsert(line)
        let request = try XCTUnwrap(bridge.pendingInsertion)

        func deliver(to project: String, selectionID: UUID, expected: String) {
            var draft = ""
            let coordinator = makeNativeEditor(
                text: Binding(get: { draft }, set: { draft = $0 }), documentID: project,
                insertion: .constant(request)
            ).makeCoordinator()
            coordinator.parent.selectionID = selectionID
            let editor = UITextView()
            editor.text = ""
            coordinator.textView = editor
            coordinator.applyInsertion(request)
            XCTAssertEqual(editor.text, expected, project)
            XCTAssertEqual(draft, expected, project)
        }

        deliver(to: "project-b", selectionID: selection, expected: "")
        deliver(to: "project-a", selectionID: selection, expected: line)
        bridge.preferredProjectID = "project-b"
        bridge.preferredProjectID = "project-a"
        deliver(to: "project-a", selectionID: selection, expected: "")
    }

    func testFirstFrameCannotCrossProjectWhileSelectionIsCatchingUp() {
        var model = "B."
        let selection = ScreenplayLiveDraftBridge.shared.editorProjectSelectionID
        let stream = ScreenplayInsertionRequest.Stream(selectionID: selection, documentID: "project-a")
        let coordinator = makeNativeEditor(text: Binding(get: { model }, set: { model = $0 }),
                                           documentID: "project-b").makeCoordinator()
        coordinator.parent.selectionID = selection
        let editor = UITextView()
        editor.text = model
        coordinator.textView = editor
        coordinator.applyInsertion(ScreenplayInsertionRequest(text: "A.", mode: .streamInsertFinalize, stream: stream))
        XCTAssertEqual(editor.text, "B.")
        XCTAssertEqual(model, "B.")
    }

    private func openUnboundFirstPage() async -> ScreenplayLiveDraftBridge {
        let bridge = ScreenplayLiveDraftBridge.shared
        let old = (bridge.preferredProjectID, bridge.projectBinding, bridge.draftText, bridge.lastCommittedWrite)
        let oldContext = (bridge.preferredVersionID, bridge.latestPhase, bridge.featureSpine)
        let oldPending = (bridge.pendingReplacementTarget, bridge.submittedReplacementTarget,
                          bridge.firstPageInsertionSelection, bridge.promotedPageWrite)
        addTeardownBlock { @MainActor in
            bridge.preferredProjectID = old.0
            (bridge.preferredVersionID, bridge.latestPhase, bridge.featureSpine) = oldContext
            if bridge.lastCommittedWrite?.id != old.3?.id { bridge.lastCommittedWrite = old.3 }
            bridge.draftText = old.2
            bridge.projectBinding = old.1
            (bridge.pendingReplacementTarget, bridge.submittedReplacementTarget,
             bridge.firstPageInsertionSelection, bridge.promotedPageWrite) = oldPending
        }
        // Reproduce leaving a named project even when this test runs alone.
        // Editing rebuilds the binding snapshot from the live context, so clear
        // the selection through Studio instead of overwriting the snapshot.
        let model = makeModel()
        model.refreshLiveDraftBridgeContext()
        XCTAssertEqual(bridge.projectBinding.projectID, "project-a")
        await model.selectProject("")
        XCTAssertTrue(bridge.committedWriteProjectIDSnapshot().isEmpty)
        bridge.pendingReplacementTarget = nil
        bridge.submittedReplacementTarget = nil
        return bridge
    }

    func testFirstPageLeadInWaitsForNativeCommitAndOnlyItsReceiptTransfersUndo() async {
        let bridge = await openUnboundFirstPage()
        let lead = "EXT. PIER - DUSK\n"
        let page = lead + "\nA bus arrives.\n"
        bridge.draftText = lead
        XCTAssertTrue(bridge.committedWriteProjectIDSnapshot().isEmpty)
        XCTAssertNil(bridge.stageFirstProjectDraft(page, responseProjectID: ""))
        XCTAssertEqual(bridge.draftText, lead)
        let write = bridge.makeCommittedWrite(id: UUID(), previousDraft: lead, committedDraft: page,
            insertedText: "A bus arrives.", replacementApplied: false, replacedWriteID: nil, startLine: 3, endLine: 3)
        XCTAssertTrue(write.normalizedProjectID.isEmpty)
        XCTAssertTrue(write.normalizedVersionID.isEmpty)
        bridge.draftText = page
        bridge.lastCommittedWrite = write
        XCTAssertFalse(bridge.consumeFirstPageInsertion(whileCreating: true))
        XCTAssertTrue(bridge.consumeFirstPageInsertion(whileCreating: false))
        XCTAssertFalse(bridge.consumeFirstPageInsertion(whileCreating: false))
        bridge.rememberPromotedPageWrite(project: "new", version: "v1",
            promotion: ScreenplayFirstPagePromotion(bridge: bridge, draft: String(page.dropLast())))
        XCTAssertFalse(bridge.ownsPageWrite(write, project: "new", version: "v1"))
        let promotion = ScreenplayFirstPagePromotion(bridge: bridge, draft: page)
        bridge.rememberPromotedPageWrite(project: "new", version: "v1", promotion: promotion)
        XCTAssertTrue(bridge.ownsPageWrite(write, project: "new", version: "v1"))
        XCTAssertFalse(bridge.ownsPageWrite(write, project: "other", version: "v1"))
        XCTAssertFalse(bridge.ownsPageWrite(write, project: "new", version: "v2"))
        bridge.draftText = ""
        XCTAssertNil(bridge.stageFirstProjectDraft(page, responseProjectID: "", awaitingEditor: true))
        XCTAssertTrue(bridge.draftText.isEmpty)
        XCTAssertFalse(bridge.consumeFirstPageInsertion(whileCreating: false))
        let newWrite = bridge.makeCommittedWrite(id: UUID(), previousDraft: "", committedDraft: page,
            insertedText: page, replacementApplied: false, replacedWriteID: nil, startLine: 1, endLine: 3)
        bridge.draftText = page
        bridge.lastCommittedWrite = newWrite
        XCTAssertTrue(bridge.consumeFirstPageInsertion(whileCreating: false))
        XCTAssertFalse(promotion.isCurrent(in: bridge))
        bridge.rememberPromotedPageWrite(project: "new", version: "v1", promotion: promotion)
        XCTAssertFalse(bridge.ownsPageWrite(newWrite, project: "new", version: "v1"))
    }

    func testPendingFirstPageCreationCannotReselectAfterUndoOrProjectSwitch() async {
        let bridge = await openUnboundFirstPage()
        let seed = "The last bus leaves.\n"
        bridge.draftText = seed
        let promotion = ScreenplayFirstPagePromotion(bridge: bridge, draft: seed)
        XCTAssertTrue(promotion.isCurrent(in: bridge))
        bridge.draftText = ""
        XCTAssertFalse(promotion.isCurrent(in: bridge))
        bridge.draftText = String(seed.dropLast())
        XCTAssertFalse(promotion.isCurrent(in: bridge))
        bridge.draftText = seed
        bridge.preferredProjectID = "elsewhere"
        bridge.preferredProjectID = ""
        XCTAssertFalse(promotion.isCurrent(in: bridge))
    }

    func testFirstPageOnNamedDraftHasOneNativeInsertion() async {
        let bridge = ScreenplayLiveDraftBridge.shared
        let oldDraft = bridge.draftText
        let oldProject = bridge.preferredProjectID
        let oldVersion = bridge.preferredVersionID
        let oldPhase = bridge.latestPhase
        let oldSpine = bridge.featureSpine
        let oldBinding = bridge.projectBinding
        let oldPending = bridge.pendingReplacementTarget
        let oldSubmitted = bridge.submittedReplacementTarget
        defer {
            bridge.preferredProjectID = oldProject
            bridge.preferredVersionID = oldVersion
            bridge.latestPhase = oldPhase
            bridge.featureSpine = oldSpine
            bridge.draftText = oldDraft
            bridge.projectBinding = oldBinding
            bridge.pendingReplacementTarget = oldPending
            bridge.submittedReplacementTarget = oldSubmitted
        }
        let model = makeModel()
        bridge.draftText = ""
        await model.selectProject("")
        bridge.pendingReplacementTarget = nil
        bridge.submittedReplacementTarget = nil
        let line = "A red lamp comes on."
        let page = line + "\n\nThe pilot reaches for the switch."
        XCTAssertNil(bridge.stageFirstProjectDraft(page, responseProjectID: "project-a"))
        XCTAssertTrue(bridge.committedWriteProjectIDSnapshot().isEmpty)
        model.selectedProjectID = "project-a"
        model.refreshLiveDraftBridgeContext()
        XCTAssertNil(bridge.stageFirstProjectDraft(page, responseProjectID: ""))

        var draft = bridge.draftText
        let coordinator = makeCoordinator(text: Binding(get: { draft }, set: { draft = $0 }))
        let editor = FocusedTextView()
        coordinator.textView = editor
        editor.text = draft
        editor.selectedRange = NSRange(location: draft.utf16.count, length: 0)
        coordinator.applyInsertion(ScreenplayInsertionRequest(text: line, mode: .streamInsertProgress))
        coordinator.applyInsertion(ScreenplayInsertionRequest(text: page, mode: .streamInsertFinalize))
        XCTAssertEqual(editor.text, page)
        coordinator.applyInsertion(ScreenplayInsertionRequest(text: page, mode: .insert))
        XCTAssertEqual(editor.text, page + "\n\n" + page, "A separate intentional insertion may repeat the page.")

        bridge.preferredProjectID = ""
        XCTAssertEqual(bridge.projectBinding.projectID, "project-a")
        XCTAssertNil(bridge.stageFirstProjectDraft(page, responseProjectID: ""))

        // Studio also takes the empty-selection path when the writer has no projects.
        await model.selectProject("")
        XCTAssertTrue(bridge.committedWriteProjectIDSnapshot().isEmpty)
        XCTAssertTrue(bridge.draftText.isEmpty)
        XCTAssertEqual(bridge.stageFirstProjectDraft(page, responseProjectID: ""), page)
        XCTAssertEqual(bridge.draftText, page)
    }

    func testColdHydrationAndDelayedSelectionEchoNeverPublishAWriterEdit() async {
        let model = makeModel()
        let bridge = ScreenplayLiveDraftBridge.shared
        let previousElement = bridge.activeScreenplayElement
        defer { bridge.activeScreenplayElement = previousElement }
        bridge.activeScreenplayElement = .sceneHeading
        let editor = HollywoodScreenplayUITextView()
        let coordinator = makeModelNativeEditor(model).makeCoordinator()
        coordinator.textView = editor
        editor.delegate = coordinator
        coordinator.primeParagraphElements(for: "")
        coordinator.applyShortcutElement(.sceneHeading)

        let saved = "The retirement cake has two square holes in it.\n\n===\n\nSid props up the sampler.\n"
        model.fountainDraft = saved
        var writerEdits = 0
        var rendered = makeModelNativeEditor(model)
        var nativePublications = 0
        let observer = model.$fountainDraft.dropFirst().sink { _ in nativePublications += 1 }
        defer { observer.cancel() }
        rendered.onUserEdit = {
            writerEdits += 1
            model.noteManualDraftEdit()
        }
        coordinator.parent = rendered
        coordinator.beginRepresentableUpdate()
        coordinator.reconcileModelText(in: editor, documentDidChange: true)
        XCTAssertEqual(coordinator.paragraphElements.first ?? nil, .action)
        XCTAssertNil(coordinator.explicitCurrentLineElement)
        editor.selectedRange = NSRange(location: (saved as NSString).range(of: "Sid props").location, length: 0)
        coordinator.textViewDidChangeSelection(editor)
        // UIKit inferred Action, while SwiftUI still exposes the held heading value.
        XCTAssertEqual(coordinator.lastKnownActiveElement, .action)
        XCTAssertEqual(rendered.activeScreenplayElement, .sceneHeading)
        coordinator.reconcileModelText(in: editor, documentDidChange: false)
        coordinator.textViewDidChange(editor) // An attribute-only text notification.
        coordinator.endRepresentableUpdate()
        await drainDeferredPublication()
        XCTAssertEqual(Data(editor.text.utf8), Data(saved.utf8))
        XCTAssertEqual(Data(model.fountainDraft.utf8), Data(saved.utf8))
        XCTAssertEqual(nativePublications, 0)
        XCTAssertEqual(writerEdits, 0)
        XCTAssertFalse(model.isManualDraftEditing)
        XCTAssertFalse(model.hasUnsavedDraftChanges)
        XCTAssertEqual(model.queuedDraftSaveCount, 0)
    }

    func testExplicitFormatCommandTargetsOnlyItsCurrentProjectAndSelection() async throws {
        let model = makeModel()
        let bridge = ScreenplayLiveDraftBridge.shared
        let previousElement = bridge.activeScreenplayElement
        let previousAction = bridge.pendingEditorAction
        defer {
            bridge.activeScreenplayElement = previousElement
            bridge.pendingEditorAction = previousAction
        }
        let saved = "Sid props up the sampler.\n\nHal watches."
        model.fountainDraft = saved
        let (coordinator, editor) = prepareDeferredTyping(model: model)
        editor.selectedRange = NSRange(location: 2, length: 0)
        bridge.requestParagraphFormat(.sceneHeading, documentID: "other-project")
        coordinator.applyEditorAction(try XCTUnwrap(bridge.pendingEditorAction))
        XCTAssertEqual(model.fountainDraft, saved)
        let staleSelection = ScreenplayEditorActionRequest(id: UUID(),
            action: .format(.sceneHeading, documentID: model.selectedProjectID, selectionID: UUID()))
        coordinator.applyEditorAction(staleSelection)
        XCTAssertEqual(editor.text, saved)
        XCTAssertFalse(model.isManualDraftEditing)

        bridge.requestParagraphFormat(.sceneHeading, documentID: model.selectedProjectID)
        let requested = try XCTUnwrap(bridge.pendingEditorAction)
        coordinator.applyEditorAction(requested)
        let formatted = "INT. SID PROPS UP THE SAMPLER.\n\nHal watches."
        XCTAssertEqual(editor.text, formatted)
        XCTAssertEqual(model.fountainDraft, formatted)
        XCTAssertTrue(model.isManualDraftEditing)
        editor.selectedRange = NSRange(location: (formatted as NSString).range(of: "Hal watches.").location, length: 0)
        coordinator.applyEditorAction(requested)
        XCTAssertEqual(editor.text, formatted)
        await drainDeferredPublication()
        XCTAssertNil(bridge.pendingEditorAction)
    }

    func testFreshModelValueUsesHistoricalRenderNotLiveBinding() {
        var model = "Original draft"
        let coordinator = makeCoordinator(text: Binding(get: { model }, set: { model = $0 }))
        let editor = FocusedTextView()
        editor.text = "Original draft with local typing"
        model = "A genuinely new rewrite"

        XCTAssertTrue(coordinator.shouldApplyModelText(
            incomingText: model, to: editor, documentDidChange: false
        ), "The old parent Binding already reads the new model; it is not a historical snapshot.")
    }

    func testUnchangedEchoDoesNotOverwriteFocusedTyping() {
        let coordinator = makeCoordinator(text: .constant("motel sig"))
        let editor = FocusedTextView()
        editor.text = "motel sign"

        XCTAssertFalse(coordinator.shouldApplyModelText(
            incomingText: "motel sig", to: editor, documentDidChange: false
        ))
    }

    func testSnapshotAdvancesAfterNewModelThenProtectsLaterTyping() {
        var model = "Original draft"
        let coordinator = makeCoordinator(text: Binding(get: { model }, set: { model = $0 }))
        let editor = FocusedTextView()
        editor.text = "Original draft"
        model = "Rewritten draft"
        XCTAssertTrue(coordinator.shouldApplyModelText(
            incomingText: model, to: editor, documentDidChange: false
        ))
        editor.text = "Rewritten draft with newer typing"
        XCTAssertFalse(coordinator.shouldApplyModelText(
            incomingText: model, to: editor, documentDidChange: false
        ))
    }

    func testDelayedPublishedEchoDoesNotReplaceNewerNativeTyping() {
        let (coordinator, editor) = typingTwoValues()
        XCTAssertFalse(coordinator.shouldApplyModelText(
            incomingText: "motel sig", to: editor, documentDidChange: false
        ), "An older published keystroke is not a genuinely new rewrite.")
    }

    func testDelayedEchoRemainsLocalAfterFocusLeavesThePage() {
        let (coordinator, editor) = typingTwoValues(focused: false)
        XCTAssertFalse(coordinator.shouldApplyModelText(
            incomingText: "motel sig", to: editor, documentDidChange: false
        ))
    }

    func testGenuineRewriteStillAppliesWithUnacknowledgedTyping() {
        let (coordinator, editor) = typingTwoValues()
        XCTAssertTrue(coordinator.shouldApplyModelText(
            incomingText: "The genuine replacement scene.", to: editor, documentDidChange: false
        ))
    }

    func testProjectSwitchStillAppliesEvenWhenTextMatchesAPendingEcho() {
        let (coordinator, editor) = typingTwoValues()
        XCTAssertTrue(coordinator.shouldApplyModelText(
            incomingText: "motel sig", to: editor, documentDidChange: true
        ))
    }

    func testLaterAcknowledgedLocalTextCanBecomeAGenuineUndo() {
        let (coordinator, editor) = typingTwoValues()
        XCTAssertFalse(coordinator.shouldApplyModelText(
            incomingText: "motel sign", to: editor, documentDidChange: false
        ))
        XCTAssertTrue(coordinator.shouldApplyModelText(
            incomingText: "motel sig", to: editor, documentDidChange: false
        ), "Acknowledged local history must not block a later explicit undo.")
    }

    func testUnrelatedRewriteDoesNotConsumeAnOlderUnacknowledgedEcho() {
        let (coordinator, editor) = typingTwoValues()
        XCTAssertTrue(coordinator.shouldApplyModelText(
            incomingText: "The genuine replacement scene.", to: editor, documentDidChange: false
        ))
        editor.text = "The genuine replacement scene."
        XCTAssertFalse(coordinator.shouldApplyModelText(
            incomingText: "motel sig", to: editor, documentDidChange: false
        ))
    }

    func testWholeTextAssignmentPublishesExactWordsOnlyFromTheCurrentEditor() {
        let model = makeModel()
        let heading = "INT. EMPTY HALL - NIGHT"
        let source = heading + "\r\n\r\nI move carefully\n===\nCafe\u{301}.  \n"
        model.applyStructuralUITestDraft(heading, versionID: "saved")
        let coordinator = makeModelNativeEditor(model).makeCoordinator()
        let editor = HollywoodScreenplayUITextView()
        editor.text = heading
        editor.delegate = coordinator
        coordinator.textView = editor
        coordinator.primeParagraphElements(for: heading, attributedText: editor.attributedText)

        // UIKit sets this property during a whole-value accessibility edit.
        editor.text = source
        XCTAssertEqual(Data(model.fountainDraft.utf8), Data(source.utf8))
        XCTAssertEqual(Data(editor.text.utf8), Data(source.utf8))
        XCTAssertTrue(model.hasUnsavedDraftChanges)
        XCTAssertEqual(model.autosaveStatusText, "Unsaved changes")

        coordinator.isApplyingProgrammaticChange = true
        editor.text = "A temporary preview."
        coordinator.isApplyingProgrammaticChange = false
        XCTAssertEqual(Data(model.fountainDraft.utf8), Data(source.utf8))

        model.selectedProjectID = "project-b"
        model.applyStructuralUITestDraft("Other project.", versionID: "other")
        editor.text = "A late accessibility edit."
        XCTAssertEqual(model.fountainDraft, "Other project.")
        XCTAssertEqual(editor.text, "A temporary preview.")
        XCTAssertFalse(model.hasUnsavedDraftChanges)
    }

    func testRealModelRestoreMatchingPendingNativeTextHasExternalAuthority() {
        let model = makeModel()
        model.fountainDraft = "motel si"
        let revision = model.editorExternalDraftMutationRevision
        let coordinator = makeModelNativeEditor(model).makeCoordinator()
        let editor = FocusedTextView()
        editor.text = model.fountainDraft
        coordinator.textView = editor
        coordinator.primeParagraphElements(for: editor.text, attributedText: editor.attributedText)
        for value in ["motel sig", "motel sign"] {
            editor.text = value
            editor.selectedRange = NSRange(location: (value as NSString).length, length: 0)
            coordinator.textViewDidChange(editor)
        }
        XCTAssertEqual(model.fountainDraft, "motel sign")
        XCTAssertEqual(model.editorExternalDraftMutationRevision, revision,
                       "Real native binding publications must not masquerade as restores.")

        model.fountainDraft = "motel sig"
        XCTAssertEqual(model.editorExternalDraftMutationRevision, revision + 1)
        coordinator.parent = makeModelNativeEditor(model)
        XCTAssertTrue(coordinator.shouldApplyModelText(
            incomingText: model.fountainDraft, to: editor, documentDidChange: false
        ), "An explicit restore must win even when its bytes equal an unacknowledged native value.")
        editor.text = model.fountainDraft
        XCTAssertFalse(coordinator.shouldApplyModelText(
            incomingText: "motel sign", to: editor, documentDidChange: false
        ), "Late native acknowledgements must not roll the restored page forward again.")
    }

    func testRealNativeUnicodeEditAndExternalUnicodeRestoreKeepExactBytes() {
        let model = makeModel()
        let composed = "Caf\u{00e9} hums."
        let decomposed = "Cafe\u{0301} hums."
        XCTAssertEqual(composed, decomposed)
        XCTAssertNotEqual(Data(composed.utf8), Data(decomposed.utf8))
        model.fountainDraft = composed
        let revision = model.editorExternalDraftMutationRevision
        let coordinator = makeModelNativeEditor(model).makeCoordinator()
        let editor = FocusedTextView()
        editor.text = composed
        coordinator.textView = editor
        coordinator.primeParagraphElements(for: composed, attributedText: editor.attributedText)
        editor.text = decomposed
        editor.selectedRange = NSRange(location: (decomposed as NSString).length, length: 0)
        coordinator.textViewDidChange(editor)
        XCTAssertEqual(Data(model.fountainDraft.utf8), Data(decomposed.utf8))
        XCTAssertEqual(model.editorExternalDraftMutationRevision, revision)

        model.fountainDraft = composed
        XCTAssertEqual(model.editorExternalDraftMutationRevision, revision + 1)
        coordinator.parent = makeModelNativeEditor(model)
        XCTAssertTrue(coordinator.shouldApplyModelText(
            incomingText: model.fountainDraft, to: editor, documentDidChange: false
        ))
    }

    func testNativeMarkerCannotAuthorizeALaterExternalAssignment() {
        let model = makeModel()
        let binding = CursorInsertTextEditor.modelTextBinding(for: model)
        let revision = model.editorExternalDraftMutationRevision
        binding.wrappedValue = "Native words"
        XCTAssertEqual(model.editorExternalDraftMutationRevision, revision)
        model.fountainDraft = "An explicit rewrite"
        XCTAssertEqual(model.editorExternalDraftMutationRevision, revision + 1)
        binding.wrappedValue = "More native words"
        XCTAssertEqual(model.editorExternalDraftMutationRevision, revision + 1)
        model.fountainDraft = "Native words"
        XCTAssertEqual(model.editorExternalDraftMutationRevision, revision + 2)
    }

    func testDeferredNativePublicationCannotWinAfterExternalAwayAndBack() async {
        let model = makeModel()
        model.fountainDraft = "Original page."
        let (coordinator, editor) = prepareDeferredTyping(model: model)
        let revision = model.editorExternalDraftMutationRevision
        coordinator.beginRepresentableUpdate()
        editor.text = "Queued native page."
        coordinator.textViewDidChange(editor)
        coordinator.endRepresentableUpdate()
        model.fountainDraft = "Explicit replacement."
        model.fountainDraft = "Original page."
        await drainDeferredPublication()
        XCTAssertEqual(model.editorExternalDraftMutationRevision, revision + 2)
        XCTAssertEqual(Data(model.fountainDraft.utf8), Data("Original page.".utf8),
                       "Equal bytes cannot authorize a write queued before two external mutations.")
    }

    func testDeferredNativePublicationCannotCrossProjectAwayAndBack() async {
        let model = makeModel()
        model.fountainDraft = "Original page."
        let (coordinator, editor) = prepareDeferredTyping(model: model)
        let revision = model.editorExternalDraftMutationRevision
        coordinator.beginRepresentableUpdate()
        editor.text = "Queued native page."
        coordinator.textViewDidChange(editor)
        coordinator.endRepresentableUpdate()
        model.selectedProjectID = "project-b"
        model.selectedProjectID = "project-a"
        await drainDeferredPublication()
        XCTAssertEqual(model.editorExternalDraftMutationRevision, revision + 2)
        XCTAssertEqual(Data(model.fountainDraft.utf8), Data("Original page.".utf8))
    }

    func testCurrentDeferredNativePublicationStillReachesTheRealModel() async {
        let model = makeModel()
        model.fountainDraft = "Original page."
        let (coordinator, editor) = prepareDeferredTyping(model: model)
        let revision = model.editorExternalDraftMutationRevision
        coordinator.beginRepresentableUpdate()
        editor.text = "Queued native page."
        coordinator.textViewDidChange(editor)
        coordinator.endRepresentableUpdate()
        await drainDeferredPublication()
        XCTAssertEqual(Data(model.fountainDraft.utf8), Data("Queued native page.".utf8))
        XCTAssertEqual(model.editorExternalDraftMutationRevision, revision)
    }

    func testInterruptedRewriteCleanupRetiresOnlyItsOriginalTargetAfterExternalEdit() async {
        await exerciseInterruptedRewriteCleanup(startNewSubmission: false)
    }

    func testInterruptedRewriteCleanupPreservesNewSubmissionReusingTheSameTarget() async {
        await exerciseInterruptedRewriteCleanup(startNewSubmission: true)
    }

    private func exerciseInterruptedRewriteCleanup(startNewSubmission: Bool) async {
        let bridge = ScreenplayLiveDraftBridge.shared
        let oldPending = bridge.pendingReplacementTarget
        let oldSubmitted = bridge.submittedReplacementTarget
        let oldSubmission = bridge.replacementSubmissionID
        let oldInterruption = bridge.onPageGenerationInterrupted
        bridge.onPageGenerationInterrupted = nil
        defer {
            bridge.pendingReplacementTarget = oldPending
            bridge.capturePendingPageWriteReplacementForSubmission(requestID: oldSubmission)
            bridge.submittedReplacementTarget = oldSubmitted
            bridge.onPageGenerationInterrupted = oldInterruption
        }
        bridge.prepareNextPageWriteReplacement(startLine: 1, currentText: "Original page.")
        bridge.capturePendingPageWriteReplacementForSubmission(requestID: "operation-a")
        let target = bridge.pendingReplacementTarget
        XCTAssertNotNil(target)
        let model = makeModel()
        model.fountainDraft = "Original page."
        let (coordinator, editor) = prepareDeferredTyping(model: model)
        coordinator.streamingInsertRange = NSRange(location: 0, length: 1)
        coordinator.beginRepresentableUpdate()
        editor.text = "Manual interruption."
        coordinator.textViewDidChange(editor)
        coordinator.endRepresentableUpdate()
        model.fountainDraft = "Explicit replacement."
        if startNewSubmission {
            bridge.capturePendingPageWriteReplacementForSubmission(requestID: "operation-b")
            XCTAssertEqual(bridge.submittedReplacementTarget, target,
                           "The newer request deliberately reuses the identical target UUID.")
        }
        await drainDeferredPublication()
        XCTAssertEqual(Data(model.fountainDraft.utf8), Data("Explicit replacement.".utf8))
        if startNewSubmission {
            XCTAssertEqual(bridge.pendingReplacementTarget, target)
            XCTAssertEqual(bridge.submittedReplacementTarget, target)
            XCTAssertEqual(bridge.replacementSubmissionID, "operation-b")
        } else {
            XCTAssertNil(bridge.pendingReplacementTarget,
                         "A stale text receipt must not strand its unchanged retired rewrite target.")
            XCTAssertNil(bridge.submittedReplacementTarget)
        }
    }

    private func prepareDeferredTyping(model: ScreenplayStudioViewModel)
        -> (IOSCursorInsertTextEditor.Coordinator, UITextView) {
        let coordinator = makeModelNativeEditor(model).makeCoordinator()
        let editor = FocusedTextView()
        editor.text = model.fountainDraft
        coordinator.textView = editor
        coordinator.primeParagraphElements(for: editor.text, attributedText: editor.attributedText)
        return (coordinator, editor)
    }

    private func drainDeferredPublication() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func makeModelNativeEditor(_ model: ScreenplayStudioViewModel) -> IOSCursorInsertTextEditor {
        CursorInsertTextEditor(model: model, bridge: .shared, onSaveDraft: {}).nativeIOSEditor
    }

    private func makeModel() -> ScreenplayStudioViewModel {
        let suite = "ScreenplayEditorBindingIntegrationTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let model = ScreenplayStudioViewModel(localDraftRecoveryStore:
            ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: "local-draft"))
        model.autosaveEnabled = false
        model.selectedProjectID = "project-a"
        return model
    }

    private func typingTwoValues(focused: Bool = true)
        -> (IOSCursorInsertTextEditor.Coordinator, UITextView) {
        var model = "motel si"
        let coordinator = makeCoordinator(text: Binding(get: { model }, set: { model = $0 }))
        let editor: UITextView = focused ? FocusedTextView() : UITextView()
        editor.text = model
        coordinator.textView = editor
        coordinator.primeParagraphElements(for: model, attributedText: editor.attributedText)
        for value in ["motel sig", "motel sign"] {
            editor.text = value
            editor.selectedRange = NSRange(location: (value as NSString).length, length: 0)
            coordinator.textViewDidChange(editor)
        }
        XCTAssertEqual(model, "motel sign")
        return (coordinator, editor)
    }

    private func makeCoordinator(text: Binding<String>, externalRevision: UInt64 = 0)
        -> IOSCursorInsertTextEditor.Coordinator {
        makeNativeEditor(text: text, externalRevision: externalRevision).makeCoordinator()
    }

    private func makeNativeEditor(text: Binding<String>, externalRevision: UInt64 = 0,
                                  documentID: String = "project-a",
                                  insertion: Binding<ScreenplayInsertionRequest?> = .constant(nil),
                                  lastWrite: Binding<ScreenplayCommittedWrite?> = .constant(nil),
                                  currentModelAuthority: (() -> ScreenplayEditorModelAuthority)? = nil,
                                  currentReplacementSubmissionID: (() -> String)? = nil)
        -> IOSCursorInsertTextEditor {
        IOSCursorInsertTextEditor(
            text: text, documentID: documentID, externalMutationRevision: externalRevision,
            currentModelAuthority: currentModelAuthority,
            currentReplacementSubmissionID: currentReplacementSubmissionID,
            activeScreenplayElement: .constant(.action),
            insertionRequest: insertion, lineJumpRequest: .constant(nil),
            lineHighlightRequest: .constant(nil), anchoredTextRectRequest: .constant(nil),
            anchoredTextRectSnapshot: .constant(nil), editorFocusRequest: .constant(nil),
            editorActionRequest: .constant(nil), editorSelection: .constant(nil),
            currentCursorLine: .constant(1), lastCommittedWrite: lastWrite,
            pendingReplacementTarget: .constant(nil), submittedReplacementTarget: .constant(nil)
        )
    }
}
#endif
