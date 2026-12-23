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

    func testStreamCancellationRestoresSelectionAndCommitSurvivesLateCancel() {
        let original = "Interior 🌒\nCafe\u{301} closes.\n"
        let selected = (original as NSString).range(of: "Cafe\u{301} closes.")
        typealias Mode = ScreenplayInsertionRequest.Mode
        for (progress, cancel, finish) in [(Mode.streamPreview, Mode.streamCancel, Mode.streamCommit),
                                          (.streamInsertProgress, .streamInsertCancel, .streamInsertFinalize)] {
            var draft = original
            let coordinator = makeCoordinator(text: Binding(get: { draft }, set: { draft = $0 }))
            let editor = FocusedTextView()
            editor.text = draft
            coordinator.textView = editor
            editor.selectedRange = selected
            coordinator.applyInsertion(.init(text: "Door opens.", mode: progress))
            XCTAssertTrue(draft.contains("Door opens."))
            coordinator.applyInsertion(.init(text: "", mode: cancel))
            XCTAssertEqual(Data(draft.utf8), Data(original.utf8))
            XCTAssertEqual(editor.selectedRange, NSRange(location: NSMaxRange(selected), length: 0))

            editor.selectedRange = selected
            coordinator.applyInsertion(.init(text: "Door opens.", mode: progress))
            coordinator.applyInsertion(.init(text: "Door closes.", mode: finish))
            let committed = draft
            XCTAssertTrue(committed.contains("Door closes."))
            XCTAssertFalse(committed.contains("Door opens."))
            coordinator.applyInsertion(.init(text: "", mode: cancel))
            XCTAssertEqual(Data(draft.utf8), Data(committed.utf8))
            XCTAssertEqual(editor.text, committed)
        }
    }

    func testQueuedCancelRestoresOnlyThePreviewStillDisplayedWhenNextRequestStarts() async throws {
        let bridge = ScreenplayLiveDraftBridge.shared
        let oldRequest = bridge.pendingInsertion
        let oldVoice = bridge.latestVoiceTurn
        let oldUpdatedAt = bridge.lastUpdatedAt
        let oldStatus = bridge.autoInsertStatusText
        defer {
            bridge.interruptDraftPreview(operationID: bridge.draftPreviewOperationID)
            bridge.pendingInsertion = oldRequest
            bridge.latestVoiceTurn = oldVoice
            bridge.lastUpdatedAt = oldUpdatedAt
            bridge.autoInsertStatusText = oldStatus
        }
        let original = "A writer waits.\nThe door closes."
        for coalesced in [false, true] {
            let model = makeModel()
            model.fountainDraft = original
            let (coordinator, editor) = prepareDeferredTyping(model: model)
            editor.selectedRange = NSRange(location: original.utf16.count, length: 0)
            let first = bridge.beginDraftPreviewOperation()
            bridge.previewVoiceTurn("First partial.", pack: bridge.latestPack, phase: bridge.latestPhase,
                                    projectId: bridge.preferredProjectID, versionId: bridge.preferredVersionID)
            coordinator.applyPendingRequests(from: coordinator.parent)
            XCTAssertTrue(editor.text.contains("First partial."))
            bridge.cancelStreamingVoiceTurnPreview()
            let cancel = try XCTUnwrap(bridge.pendingInsertion)
            XCTAssertEqual(cancel.previewOperationID, first)
            XCTAssertEqual(cancel.mode, .streamCancel)
            let next = bridge.beginDraftPreviewOperation()
            editor.selectedRange = NSRange(location: 0, length: 0)
            coordinator.beginRepresentableUpdate()
            if !coalesced {
                // No frame arrives from the next request.
                bridge.finishDraftPreviewRequest(next)
                coordinator.applyPendingRequests(from: coordinator.parent)
                XCTAssertEqual(editor.text, original)
            } else {
                // SwiftUI can coalesce the queued cancel and the new first frame.
                bridge.pendingInsertion = .init(text: "Second partial.", mode: .streamPreview, previewOperationID: next)
                coordinator.applyPendingRequests(from: coordinator.parent)
                XCTAssertTrue(editor.text.hasPrefix("Second partial."))
                XCTAssertTrue(editor.text.hasSuffix(original))
                XCTAssertFalse(editor.text.contains("First partial."))
                let displayed = editor.text
                coordinator.applyInsertion(cancel)
                XCTAssertEqual(editor.text, displayed)
            }
            coordinator.endRepresentableUpdate()
            await drainDeferredPublication()
            XCTAssertEqual(model.fountainDraft, editor.text)
        }
    }

    func testLineSupersessionPreservesMovedSelectionAndNewTargetThroughQueuedOrCoalescedCancel() async {
        let bridge = ScreenplayLiveDraftBridge.shared
        let original = "🎬 A writer waits.\nThe door closes."
        for queued in [true, false] {
            var draft = original
            var active: ScreenplayInsertionRequest?
            var pending: ScreenplayPendingReplacementTarget?
            let coordinator = makeNativeEditor(
                text: Binding(get: { draft }, set: { draft = $0 }),
                insertionRequest: Binding(get: { active }, set: { active = $0 }),
                pendingReplacementTarget: Binding(get: { pending }, set: { pending = $0 })
            ).makeCoordinator()
            let editor = FocusedTextView()
            editor.text = draft
            coordinator.textView = editor
            editor.selectedRange = NSRange(location: original.utf16.count, length: 0)
            let first = bridge.beginLineInsertion()
            coordinator.applyInsertion(.init(text: "First.", mode: .streamInsertProgress, lineOperationID: first))
            XCTAssertTrue(editor.text.hasSuffix("First."))
            let cancel = ScreenplayInsertionRequest(text: "", mode: .streamInsertCancel, lineOperationID: first)
            editor.selectedRange = NSRange(location: 0, length: 0)
            let second = bridge.beginLineInsertion()
            coordinator.beginRepresentableUpdate()
            if queued {
                active = cancel
                coordinator.applyInsertion(cancel)
                XCTAssertEqual(editor.selectedRange, NSRange(location: 0, length: 0))
            }
            let frame = ScreenplayInsertionRequest(text: "Second.", mode: .streamInsertProgress, lineOperationID: second)
            active = frame
            coordinator.applyInsertion(frame)
            XCTAssertTrue(editor.text.hasPrefix("Second."))
            XCTAssertTrue(editor.text.hasSuffix(original))
            XCTAssertFalse(editor.text.contains("First."))
            let displayed = editor.text
            coordinator.applyInsertion(cancel)
            coordinator.endRepresentableUpdate()
            let target = ScreenplayPendingReplacementTarget(id: UUID(), sourceWriteID: "second",
                startLine: 1, endLine: 1, currentText: "Second.")
            pending = target
            await drainDeferredPublication()
            XCTAssertEqual(pending, target)
            XCTAssertEqual(draft, displayed)
            XCTAssertEqual(editor.text, displayed)
        }
    }

    func testSupersedingShortInsertTranslatesSelectionAfterThePreviousPartial() {
        let bridge = ScreenplayLiveDraftBridge.shared
        var draft = "One.\nTwo 🎬."
        let coordinator = makeCoordinator(text: Binding(get: { draft }, set: { draft = $0 }))
        let editor = FocusedTextView()
        editor.text = draft
        coordinator.textView = editor
        editor.selectedRange = NSRange(location: 0, length: 0)
        coordinator.applyInsertion(.init(text: "Long partial.", mode: .streamInsertProgress,
                                         lineOperationID: bridge.beginLineInsertion()))
        editor.selectedRange = (editor.text as NSString).range(of: "Two 🎬.")
        coordinator.applyInsertion(.init(text: "New.", mode: .insert, lineOperationID: bridge.beginLineInsertion()))
        XCTAssertEqual(draft, "One.\n\nNew.")
    }

    func testDelayedCancelAndCommitClearOnlyTheOriginalReplacementSubmission() async {
        let bridge = ScreenplayLiveDraftBridge.shared
        for mode in [ScreenplayInsertionRequest.Mode.streamInsertCancel, .streamInsertFinalize, .insert, .streamCommit] {
            for supersede in [false, true] {
                var draft = "Original."
                let target = ScreenplayPendingReplacementTarget(id: UUID(), sourceWriteID: "old",
                    startLine: 1, endLine: 1, currentText: draft)
                var pending: ScreenplayPendingReplacementTarget? = target
                var submitted: ScreenplayPendingReplacementTarget? = target
                var submission = "first"
                let coordinator = makeNativeEditor(
                    text: Binding(get: { draft }, set: { draft = $0 }),
                    currentReplacementSubmissionID: { submission },
                    pendingReplacementTarget: Binding(get: { pending }, set: { pending = $0 }),
                    submittedReplacementTarget: Binding(get: { submitted }, set: { submitted = $0 })
                ).makeCoordinator()
                let editor = FocusedTextView()
                editor.text = draft
                coordinator.textView = editor
                let preview = mode == .streamCommit ? bridge.beginDraftPreviewOperation() : nil
                let lines = mode == .streamCommit ? nil : bridge.beginLineInsertion()
                if mode != .insert {
                    coordinator.applyInsertion(.init(text: "Partial.", mode: preview == nil ? .streamInsertProgress : .streamPreview,
                                                     previewOperationID: preview, lineOperationID: lines))
                }
                coordinator.applyInsertion(.init(text: "Final.", mode: mode, previewOperationID: preview, lineOperationID: lines))
                if supersede { submission = "second" } // Same UUID, different owner.
                await drainDeferredPublication()
                XCTAssertEqual(pending, supersede ? target : nil)
                XCTAssertEqual(submitted, supersede ? target : nil)
                if let preview { bridge.interruptDraftPreview(operationID: preview) }
            }
        }
    }

    func testFinalOnlyPageCommitPreservesTheTypedSubmissionID() throws {
        let text = "A train leaves the station without a sound."
        for mode in [ScreenplayInsertionRequest.Mode.streamCommit, .streamInsertFinalize] {
            var draft = ""
            var write: ScreenplayCommittedWrite?
            let coordinator = makeNativeEditor(
                text: Binding(get: { draft }, set: { draft = $0 }),
                lastCommittedWrite: Binding(get: { write }, set: { write = $0 })
            ).makeCoordinator()
            let editor = FocusedTextView()
            coordinator.textView = editor
            let request = ScreenplayInsertionRequest(studioRequestID: "typed-final", text: text, mode: mode)
            coordinator.applyInsertion(request)
            let committed = try XCTUnwrap(write)
            XCTAssertEqual(committed.id, request.id)
            XCTAssertEqual(committed.studioRequestID, request.studioRequestID, mode.rawValue)
            XCTAssertEqual(committed.committedDraft, text)
            XCTAssertEqual(committed.previousDraft, "")
        }
    }

    private func deliverPageFrames(for submission: StudioPromptSubmission,
                                   using coordinator: IOSCursorInsertTextEditor.Coordinator) async throws {
        let bridge = ScreenplayLiveDraftBridge.shared
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        while ContinuousClock.now < deadline {
            if let frame = bridge.pendingInsertion, frame.studioRequestID == submission.requestID {
                coordinator.applyPendingRequests(from: coordinator.parent)
                if frame.mode == .streamInsertFinalize { break }
            }
            try await Task.sleep(for: .milliseconds(40))
        }
    }

    func testTypedPageWaitsForAllLinesEvenWhenInsertionExceedsEightSeconds() async throws {
        let bridge = ScreenplayLiveDraftBridge.shared
        let prior = (bridge.pendingInsertion, bridge.lastCommittedWrite, bridge.autoInsertStatusText,
                     bridge.draftEditorModel, bridge.preferredProjectID, bridge.projectBinding)
        // Every native frame refreshes the project binding from the last loaded outline.
        let project = "project-a"
        bridge.preferredProjectID = project
        bridge.draftEditorModel = nil
        defer {
            bridge.cancelStream()
            bridge.pendingInsertion = prior.0
            bridge.lastCommittedWrite = prior.1
            bridge.autoInsertStatusText = prior.2
            bridge.draftEditorModel = prior.3
            bridge.projectBinding = prior.5
            bridge.preferredProjectID = prior.4
        }
        let submission = StudioPromptSubmission(requestID: UUID().uuidString, projectID: project, origin: bridge.streamOrigin())
        var draft = ""
        let coordinator = makeNativeEditor(
            text: Binding(get: { draft }, set: { draft = $0 }), documentID: project,
            lastCommittedWrite: Binding(get: { bridge.lastCommittedWrite }, set: { bridge.lastCommittedWrite = $0 }),
            insertionRequest: Binding(get: { bridge.pendingInsertion }, set: { bridge.pendingInsertion = $0 })
        ).makeCoordinator()
        let editor = FocusedTextView()
        coordinator.textView = editor
        let text = (1...25).map { "The train passes station \($0)." }.joined(separator: "\n")
        bridge.streamInsert(text, studioRequestID: submission.requestID)
        let receipt = Task { @MainActor in
            await submission.waitForPageWrite(in: bridge) {
                submission.isCurrent(in: bridge, project: project, activeRequest: submission.requestID)
            }
        }
        defer { receipt.cancel() }
        try await deliverPageFrames(for: submission, using: coordinator)
        XCTAssertTrue(bridge.isCurrent(submission.origin))
        XCTAssertEqual(bridge.committedWriteProjectIDSnapshot(), project)
        XCTAssertEqual(draft, text)
        let result = await receipt.value
        XCTAssertEqual(result?.insertedText, text)
        XCTAssertEqual(result?.studioRequestID, submission.requestID)
    }

    func testFirstProjectUsesTheMountedEditorsCompletedPage() async throws {
        let bridge = ScreenplayLiveDraftBridge.shared
        let prior = (bridge.pendingInsertion, bridge.lastCommittedWrite, bridge.autoInsertStatusText,
                     bridge.draftEditorModel, bridge.preferredProjectID, bridge.projectBinding, bridge.draftText,
                     bridge.preferredVersionID, bridge.latestPhase)
        defer {
            bridge.cancelStream()
            bridge.pendingInsertion = prior.0
            bridge.lastCommittedWrite = prior.1
            bridge.autoInsertStatusText = prior.2
            bridge.draftEditorModel = prior.3
            bridge.preferredProjectID = prior.4
            bridge.draftText = prior.6
            bridge.projectBinding = prior.5
            bridge.preferredVersionID = prior.7
            bridge.latestPhase = prior.8
        }
        bridge.draftEditorModel = nil
        bridge.preferredProjectID = ""
        bridge.bindStructuredDraftToProject(projectID: "", projectTitle: "", versionID: "",
                                            phase: "", outline: .empty, projectCharacters: [])
        bridge.draftText = ""
        let model = makeModel(projectID: "")
        let (coordinator, editor) = prepareDeferredTyping(model: model)
        let submission = StudioPromptSubmission(requestID: UUID().uuidString, projectID: "", origin: bridge.streamOrigin())
        let text = (1...25).map { "The train passes station \($0)." }.joined(separator: "\n")
        bridge.streamInsert(text, studioRequestID: submission.requestID)
        let receipt = Task { @MainActor in
            await submission.waitForPageWrite(in: bridge) { bridge.isCurrent(submission.origin) }
        }
        defer { receipt.cancel() }
        try await deliverPageFrames(for: submission, using: coordinator)
        let result = await receipt.value
        let write = try XCTUnwrap(result)
        XCTAssertEqual(write.committedDraft, text)
        XCTAssertEqual(model.fountainDraft, text)
        XCTAssertEqual(editor.text, text)
        XCTAssertTrue(bridge.isCurrent(submission.origin))
        let later = text + "\nOne more station."
        editor.text = later
        coordinator.textViewDidChange(editor)
        await drainDeferredPublication()
        XCTAssertTrue(bridge.isCurrent(submission.origin))
        let project = try JSONDecoder().decode(BackendScreenplayProjectSummary.self,
            from: Data(#"{"id":"created","title":"Train","activeVersionId":"v1"}"#.utf8))
        let owner = BackendAuthClient.currentStudioAuthContext()
        let credential = BackendAuthClient.verifiedCredentialOwner()
        let stale = ScreenplayStudioAuthContext(userID: owner.userID, sessionIntentGeneration: owner.sessionIntentGeneration &+ 1)
        XCTAssertFalse(model.adoptFirstStudioProject(project, versionID: "v1", savedDraft: write.committedDraft,
                                                     expectedOwner: stale, credential: credential))
        XCTAssertEqual(model.selectedProjectID, "")
        XCTAssertTrue(model.adoptFirstStudioProject(project, versionID: "v1", savedDraft: write.committedDraft,
                                                    expectedOwner: owner, credential: credential))
        XCTAssertFalse(bridge.isCurrent(submission.origin))
        XCTAssertEqual(model.selectedProjectID, project.id)
        XCTAssertEqual(model.latestVersionID, "v1")
        XCTAssertEqual(bridge.preferredProjectID, project.id)
        XCTAssertEqual(model.fountainDraft, later)
        XCTAssertEqual(editor.text, later)
        XCTAssertTrue(model.hasUnsavedDraftChanges)
    }

    func testFirstSaveSurvivesToastUndoAndReopeningTheSameEditor() async throws {
        let bridge = ScreenplayLiveDraftBridge.shared
        let prior = (bridge.pendingInsertion, bridge.lastCommittedWrite, bridge.autoInsertStatusText,
                     bridge.draftEditorModel, bridge.preferredProjectID, bridge.projectBinding, bridge.draftText,
                     bridge.preferredVersionID, bridge.latestPhase)
        defer {
            bridge.cancelStream()
            bridge.pendingInsertion = prior.0
            bridge.lastCommittedWrite = prior.1
            bridge.autoInsertStatusText = prior.2
            bridge.draftEditorModel = prior.3
            bridge.preferredProjectID = prior.4
            bridge.draftText = prior.6
            bridge.projectBinding = prior.5
            bridge.preferredVersionID = prior.7
            bridge.latestPhase = prior.8
        }
        bridge.draftEditorModel = nil
        bridge.preferredProjectID = ""
        bridge.bindStructuredDraftToProject(projectID: "", projectTitle: "", versionID: "",
                                            phase: "", outline: .empty, projectCharacters: [])
        bridge.draftText = ""

        let suite = "first-undo." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: "first")
        let model = ScreenplayStudioViewModel(localDraftRecoveryStore: store)
        model.autosaveEnabled = false
        let (coordinator, editor) = prepareDeferredTyping(model: model)
        let client = BackendClient(persistBackendBaseURL: false)
        let render = bridge.captureTurnOwner(using: client)
        let first = "The doors open."
        coordinator.applyInsertion(.init(studioRequestID: "A", text: first, mode: .insert))
        await drainDeferredPublication()
        let write = try XCTUnwrap(bridge.lastCommittedWrite)
        XCTAssertEqual(write.studioRequestID, "A")
        XCTAssertEqual(editor.text, first)
        let owner = try XCTUnwrap(bridge.confirmedPageOwner(using: client, original: render))
        let save = StudioFirstProjectSave(selectionID: bridge.editorProjectSelectionID, draft: write.committedDraft,
                                          title: "Train", phase: "scene_draft", requestID: "A", owner: owner.context,
                                          credential: BackendAuthClient.verifiedCredentialOwner())
        save.retainEditor(model)
        var links: [String] = []
        save.appendHistory { _ in
            XCTAssertTrue(client.acceptsTurnResult(owner))
            let returning = try XCTUnwrap(save.returningEditor(in: bridge))
            await returning.load()
            let (_, mounted) = self.prepareDeferredTyping(model: returning)
            XCTAssertTrue(mounted.text.isEmpty)
            XCTAssertTrue(client.acceptsTurnResult(owner))
            links.append("A")
        }
        let result = try await retryFirstVersion(save, whileCurrent: { client.acceptsTurnResult(owner) }) {
            model.undoCommittedPage(write)
            bridge.clearLastCommittedWrite()
            XCTAssertFalse(client.acceptsTurnResult(render))
            XCTAssertTrue(client.acceptsTurnResult(owner))
            XCTAssertTrue(save.returningEditor(in: bridge) === model)
            XCTAssertNil(bridge.confirmedPageOwner(using: client, original: render))
        }
        let saved = try XCTUnwrap(result)
        XCTAssertEqual(links, ["A"])
        XCTAssertTrue(model.adoptFirstStudioProject(saved.project, versionID: saved.versionID,
                                                    savedDraft: first, expectedOwner: save.owner, credential: save.credential))
        XCTAssertFalse(client.acceptsTurnResult(owner))
        XCTAssertNil(save.returningEditor(in: bridge))
        XCTAssertTrue(model.fountainDraft.isEmpty && model.hasUnsavedDraftChanges)
        XCTAssertEqual(model.latestVersionID, "original-v1")
        let object: [String: Any] = ["id": save.projectID, "title": "Train", "activeVersionId": saved.versionID,
                                     "versions": [["id": saved.versionID, "draft": first]]]
        let project = try JSONDecoder().decode(BackendScreenplayProjectSummary.self,
                                                from: JSONSerialization.data(withJSONObject: object))
        let reopened = ScreenplayStudioViewModel(localDraftRecoveryStore: store)
        reopened.autosaveEnabled = false
        reopened.selectedProjectID = project.id
        reopened.selectedProject = project
        _ = await reopened.hydrateDraftRestoringQueuedSaves(from: project)
        XCTAssertTrue(reopened.fountainDraft.isEmpty && reopened.hasUnsavedDraftChanges)
        let (next, view) = prepareDeferredTyping(model: reopened)
        next.applyInsertion(.init(studioRequestID: "B", text: "She leaves.", mode: .insert))
        await drainDeferredPublication()
        XCTAssertEqual(view.text, "She leaves.")
        XCTAssertEqual(reopened.latestVersionID, "original-v1")
        XCTAssertEqual(bridge.lastCommittedWrite?.studioRequestID, "B")
        XCTAssertEqual(bridge.lastCommittedWrite?.projectID, project.id)
    }

    func testReceiptOwnerRejectsProjectRoundTripAndSignInChange() throws {
        let bridge = ScreenplayLiveDraftBridge.shared
        let prior = bridge.draftEditorModel
        defer { bridge.draftEditorModel = prior }
        let model = makeModel(projectID: "")
        bridge.draftEditorModel = model
        var session = 1
        let client = BackendClient(persistBackendBaseURL: false, turnIdentity: { _ in
            (.init(sessionEpoch: session, userID: "writer", clientToken: "", accessToken: ""),
             .init(userID: "writer", sessionIntentGeneration: session))
        })
        let original = bridge.captureTurnOwner(using: client)
        let first = try XCTUnwrap(bridge.confirmedPageOwner(using: client, original: original))
        model.selectedProjectID = "other"
        model.selectedProjectID = ""
        XCTAssertFalse(client.acceptsTurnResult(first))
        let second = try XCTUnwrap(bridge.confirmedPageOwner(using: client, original: bridge.captureTurnOwner(using: client)))
        session += 1
        XCTAssertFalse(client.acceptsTurnResult(second))
    }

    func testTypingBeforeFirstPollKeepsBothReadersOfThePageReceipt() async throws {
        let bridge = ScreenplayLiveDraftBridge.shared
        let prior = (bridge.draftEditorModel, bridge.lastCommittedWrite, bridge.draftText)
        defer {
            bridge.draftEditorModel = prior.0
            bridge.lastCommittedWrite = prior.1
            bridge.draftText = prior.2
        }
        let model = makeModel(projectID: bridge.committedWriteProjectIDSnapshot())
        let (coordinator, editor) = prepareDeferredTyping(model: model)
        let request = UUID().uuidString
        let page = StudioPromptSubmission(requestID: request, projectID: model.selectedProjectID, origin: bridge.streamOrigin())
        bridge.trackPageReceipt(request, waiting: true)
        coordinator.applyInsertion(.init(studioRequestID: request, text: "Doors open.", mode: .insert))
        await drainDeferredPublication()
        let original = try XCTUnwrap(bridge.lastCommittedWrite)
        editor.text += " Now."
        coordinator.textViewDidChange(editor)
        await drainDeferredPublication()
        bridge.clearLastCommittedWrite()
        XCTAssertNil(bridge.lastCommittedWrite)
        XCTAssertNil(bridge.pageReceipt(for: "unrelated"))
        for _ in 0..<2 {
            let found = await page.waitForPageWrite(in: bridge, timeout: .zero) { bridge.isCurrent(page.origin) }
            XCTAssertEqual(found, original)
        }
        bridge.trackPageReceipt(request, waiting: false)
        XCTAssertNil(bridge.pageReceipt(for: request))
        XCTAssertEqual(model.fountainDraft, "Doors open. Now.")
    }

    func testDelayedHistoryKeepsTheReceiptSceneWhenTypingMovesItsLines() async throws {
        let bridge = ScreenplayLiveDraftBridge.shared
        let prior = (bridge.draftEditorModel, bridge.lastCommittedWrite, bridge.preferredVersionID, bridge.draftText)
        defer {
            bridge.draftEditorModel = prior.0
            bridge.lastCommittedWrite = prior.1
            bridge.preferredVersionID = prior.2
            bridge.draftText = prior.3
        }
        let model = makeModel(projectID: bridge.committedWriteProjectIDSnapshot())
        let (coordinator, editor) = prepareDeferredTyping(model: model)
        bridge.preferredVersionID = "train-base"
        let original = "INT. TRAIN - DAY\nThe doors open."
        let request = ScreenplayInsertionRequest(studioRequestID: "train", text: original, mode: .insert)
        coordinator.applyInsertion(request)
        await drainDeferredPublication()
        let receipt = try XCTUnwrap(bridge.lastCommittedWrite)
        XCTAssertEqual(receipt.studioRequestID, request.studioRequestID)
        let anchor = StudioDialogueAnchorMetadata.receipt(receipt, in: bridge)
        editor.text = "EXT. DOCK - NIGHT\nShe waits.\n" + original
        coordinator.textViewDidChange(editor)
        await drainDeferredPublication()
        bridge.preferredVersionID = "dock-base"
        XCTAssertTrue(model.fountainDraft.hasPrefix("EXT. DOCK"))
        let late = StudioDialogueAnchorMetadata.receipt(receipt, in: bridge)
        XCTAssertEqual(anchor.sceneLabel, "INT. TRAIN - DAY")
        XCTAssertEqual(late.sceneLabel, anchor.sceneLabel)
        XCTAssertEqual(late.documentRevisionID, "train-base")
        XCTAssertFalse(late.hasMatchingContext)
        XCTAssertTrue(late.draftSceneID.isEmpty && late.outlineBeatIDs.isEmpty && late.outlineSceneID.isEmpty)
    }

    func testNewRequestWithIdenticalTextAfterUndoGetsItsOwnReceipt() async throws {
        let bridge = ScreenplayLiveDraftBridge.shared
        let prior = (bridge.pendingInsertion, bridge.lastCommittedWrite, bridge.draftEditorModel, bridge.draftText,
                     bridge.latestVoiceTurn, bridge.latestUserTranscript, bridge.latestPack, bridge.latestPhase,
                     bridge.autoInsertStatusText, bridge.lastUpdatedAt)
        defer {
            bridge.cancelStream()
            bridge.pendingInsertion = prior.0
            bridge.lastCommittedWrite = prior.1
            bridge.draftEditorModel = prior.2
            bridge.draftText = prior.3
            bridge.latestVoiceTurn = prior.4
            bridge.latestUserTranscript = prior.5
            bridge.latestPack = prior.6
            bridge.latestPhase = prior.7
            bridge.autoInsertStatusText = prior.8
            bridge.lastUpdatedAt = prior.9
        }
        let model = makeModel(projectID: bridge.committedWriteProjectIDSnapshot())
        let (coordinator, editor) = prepareDeferredTyping(model: model)
        let line = "The doors close."
        var previousID: String?
        for _ in 0..<2 {
            let page = StudioPromptSubmission(requestID: UUID().uuidString, projectID: model.selectedProjectID,
                                              origin: bridge.streamOrigin())
            bridge.ingestVoiceTurn(line, pack: "scene", phase: "draft", projectId: bridge.preferredProjectID,
                                   versionId: bridge.preferredVersionID, forceInsert: true, studioRequestID: page.requestID)
            XCTAssertEqual(model.fountainDraft, "")
            XCTAssertTrue(bridge.isCurrent(page.origin))
            let frame = try XCTUnwrap(bridge.pendingInsertion)
            XCTAssertEqual(frame.studioRequestID, page.requestID)
            coordinator.applyInsertion(frame)
            await drainDeferredPublication()
            let receipt = await page.waitForPageWrite(in: bridge, timeout: .zero) { bridge.isCurrent(page.origin) }
            let write = try XCTUnwrap(receipt)
            XCTAssertEqual(write.committedDraft, line)
            XCTAssertNotEqual(previousID, write.writeID)
            previousID = write.writeID
            editor.text = write.previousDraft
            coordinator.textViewDidChange(editor)
            await drainDeferredPublication()
            XCTAssertEqual(model.fountainDraft, "")
        }
    }

    func testExpiredPageWaitRejectsDelayedFramesAndPreservesNewWork() async throws {
        let bridge = ScreenplayLiveDraftBridge.shared
        let prior = (bridge.pendingInsertion, bridge.autoInsertStatusText)
        defer {
            bridge.cancelStream()
            bridge.pendingInsertion = prior.0
            bridge.autoInsertStatusText = prior.1
        }
        let submission = StudioPromptSubmission(requestID: "expired", projectID: "project-a", origin: bridge.streamOrigin())
        var draft = ""
        let coordinator = makeCoordinator(text: Binding(get: { draft }, set: { draft = $0 }))
        let editor = FocusedTextView()
        coordinator.textView = editor
        for mode in [ScreenplayInsertionRequest.Mode.streamCommit, .streamInsertFinalize] {
            let preview = mode == .streamCommit
            let frame = ScreenplayInsertionRequest(studioRequestID: submission.requestID, text: "Late.", mode: mode,
                previewOperationID: preview ? bridge.beginDraftPreviewOperation() : nil,
                lineOperationID: preview ? nil : bridge.beginLineInsertion())
            bridge.pendingInsertion = frame
            let result = await submission.waitForPageWrite(in: bridge, timeout: .zero) { true }
            XCTAssertNil(result)
            coordinator.applyInsertion(frame)
            XCTAssertEqual(draft, "")
        }
        bridge.streamInsert("Opening line of a scene.\nA train arrives.", studioRequestID: submission.requestID)
        let waiter = Task { @MainActor in
            await submission.waitForPageWrite(in: bridge) { true }
        }
        waiter.cancel()
        let cancelled = await waiter.value
        XCTAssertNil(cancelled)
        XCTAssertFalse(bridge.isStreamingPageWrite(submission.requestID))
        bridge.streamInsert("Keep this new line.", studioRequestID: "next")
        let fresh = try XCTUnwrap(bridge.pendingInsertion)
        let expired = await submission.waitForPageWrite(in: bridge) {
            submission.isCurrent(in: bridge, project: "project-b", activeRequest: "next")
        }
        XCTAssertNil(expired)
        XCTAssertEqual(bridge.pendingInsertion, fresh)
        coordinator.applyInsertion(fresh)
        XCTAssertEqual(draft, "Keep this new line.")
    }

    func testFirstStreamCommitOnEmptyPageKeepsEmptyUndoDraft() throws {
        typealias Mode = ScreenplayInsertionRequest.Mode
        for (progress, final) in [(Mode.streamPreview, Mode.streamCommit), (.streamInsertProgress, .streamInsertFinalize)] {
            var draft = ""
            var write: ScreenplayCommittedWrite?
            let coordinator = makeNativeEditor(
                text: Binding(get: { draft }, set: { draft = $0 }),
                lastCommittedWrite: Binding(get: { write }, set: { write = $0 })
            ).makeCoordinator()
            let editor = FocusedTextView()
            coordinator.textView = editor
            coordinator.applyInsertion(.init(text: "Partial.", mode: progress))
            XCTAssertEqual(draft, "Partial.")
            coordinator.applyInsertion(.init(studioRequestID: "typed-request", text: "Final.", mode: final))
            let committed = try XCTUnwrap(write)
            XCTAssertEqual(committed.studioRequestID, "typed-request")
            XCTAssertEqual(committed.committedDraft, "Final.")
            XCTAssertEqual(committed.previousDraft, "")
        }
    }

    func testSynchronizedCancelRetainsRevealModeAndRestoresOriginalText() throws {
        let bridge = ScreenplayLiveDraftBridge.shared
        let oldRequest = bridge.pendingInsertion
        let oldStatus = bridge.autoInsertStatusText
        let oldCallback = bridge.onSyncedInsertLifecycleEvent
        bridge.onSyncedInsertLifecycleEvent = nil
        defer {
            bridge.cancelStream()
            bridge.resetSyncedVoiceTurnTracking()
            bridge.pendingInsertion = oldRequest
            bridge.autoInsertStatusText = oldStatus
            bridge.onSyncedInsertLifecycleEvent = oldCallback
        }
        let model = makeModel()
        let original = "Writer's page."
        model.fountainDraft = original
        let (coordinator, editor) = prepareDeferredTyping(model: model)
        let anchor = ScreenplayPageAnchor(projectId: model.selectedProjectID, sceneId: "scene", beatId: nil,
            scriptNodeId: "node", pageIndex: nil, rangeStart: 0, rangeEnd: 7, anchorLine: 1, anchorEndLine: 1, insertMode: nil)
        let timeline = ScreenplayDialogueTimelineRevision(turnId: "turn", revisionId: "revision",
            audioAssetId: "audio", durationMs: 1000, documentRevisionId: "draft", insertionAnchor: anchor, segments: [])
        let plan = bridge.streamInsertSynced("Reveal.", audioDuration: 1, timeline: timeline, requestID: "turn",
            timingSource: "test", playbackTimeProvider: { nil }, playbackObservationProvider: { nil })
        XCTAssertNotNil(plan)
        coordinator.applyPendingRequests(from: coordinator.parent)
        XCTAssertNotNil(coordinator.voiceRevealContentRange)
        XCTAssertTrue(editor.text.contains("Reveal."))
        bridge.cancelStream()
        let cancel = try XCTUnwrap(bridge.pendingInsertion)
        XCTAssertEqual(cancel.mode, .voiceRevealCancel)
        coordinator.applyInsertion(cancel)
        XCTAssertNil(coordinator.voiceRevealContentRange)
        XCTAssertNil(coordinator.activeVoiceRevealState)
        XCTAssertEqual(editor.text, original)
        XCTAssertEqual(model.fountainDraft, original)
    }

    func testDelayedHomeTurnAndMountedStudioTurnReachTheSameOpeningEditor() async {
        let bridge = ScreenplayLiveDraftBridge.shared
        let prior = (bridge.draftEditorModel, bridge.preferredProjectID, bridge.projectBinding, bridge.draftText)
        defer {
            bridge.draftEditorModel = prior.0
            bridge.preferredProjectID = prior.1
            bridge.draftText = prior.3
            bridge.projectBinding = prior.2
        }
        var session = 1
        let client = BackendClient(persistBackendBaseURL: false, turnIdentity: { _ in
            (.init(sessionEpoch: session, userID: "writer", clientToken: "", accessToken: ""),
             .init(userID: "writer", sessionIntentGeneration: session))
        })
        for projectID in ["", "project-a"] {
            bridge.draftEditorModel = nil
            bridge.preferredProjectID = projectID
            // Reset the outline context too, or syncing the new editor restores the last project.
            bridge.bindStructuredDraftToProject(
                projectID: projectID, projectTitle: "", versionID: "", phase: "",
                outline: .empty, projectCharacters: []
            )
            bridge.draftText = ""
            XCTAssertEqual(bridge.committedWriteProjectIDSnapshot(), projectID)
            let selection = bridge.editorProjectSelectionID
            let noOpening = bridge.streamOrigin()
            let allowedOnHome = await bridge.waitForOpeningEditor(noOpening)
            XCTAssertTrue(allowedOnHome)
            let origin = bridge.streamOrigin(requiresMount: projectID.isEmpty)
            let home = bridge.captureTurnOwner(using: client, origin: origin)
            let preview = bridge.beginDraftPreviewOperation()
            defer { bridge.interruptDraftPreview(operationID: preview) }
            XCTAssertEqual(client.acceptsTurnResult(home), !projectID.isEmpty)
            let model = makeModel(projectID: projectID)
            let (coordinator, editor) = prepareDeferredTyping(model: model)
            let studio = bridge.captureTurnOwner(using: client)
            await drainDeferredPublication()
            let ready = await bridge.waitForOpeningEditor(origin, timeout: .seconds(1))
            XCTAssertTrue(ready)
            XCTAssertEqual(bridge.editorProjectSelectionID, selection, projectID)
            XCTAssertEqual(bridge.committedWriteProjectIDSnapshot(), projectID)
            XCTAssertEqual(model.selectedProjectID, projectID)
            XCTAssertTrue(client.acceptsTurnResult(home), "project=\(projectID) revision=\(model.editorExternalDraftMutationRevision) bytes=\(model.fountainDraft.utf8.count)")
            XCTAssertTrue(client.acceptsTurnResult(studio))
            XCTAssertTrue(bridge.acceptsDraftPreview(preview))
            coordinator.applyInsertion(.init(text: "A train arrives.", mode: .streamPreview, previewOperationID: preview))
            XCTAssertTrue(editor.text.contains("A train arrives."))
            coordinator.parent = makeModelNativeEditor(model)
            XCTAssertTrue(client.acceptsTurnResult(home))
            XCTAssertTrue(client.acceptsTurnResult(studio))
            session += 1
            XCTAssertFalse(client.acceptsTurnResult(home))
            XCTAssertFalse(client.acceptsTurnResult(studio))
        }
    }

    func testHomeTurnBindsOnlyToTheFirstRestoredActiveProject() async throws {
        let bridge = ScreenplayLiveDraftBridge.shared
        let prior = (bridge.draftEditorModel, bridge.preferredProjectID, bridge.projectBinding, bridge.draftText,
                     bridge.preferredVersionID, bridge.latestPhase)
        defer {
            bridge.draftEditorModel = prior.0
            bridge.preferredProjectID = prior.1
            bridge.draftText = prior.3
            bridge.projectBinding = prior.2
            bridge.preferredVersionID = prior.4
            bridge.latestPhase = prior.5
        }
        let saved = "INT. CABIN - DAY\nThe train slows."
        let data = try JSONSerialization.data(withJSONObject: [
            "screenplayActiveProjectId": "active", "screenplayProjects": [
                ["id": "active", "title": "Train", "activeVersionId": "v1",
                 "versions": [["id": "v1", "draft": saved]]]
            ]
        ])
        let list = try JSONDecoder().decode(BackendScreenplayProjectsResponse.self, from: data)
        let project = try XCTUnwrap(list.screenplayProjects.first)
        for change in ["restore", "manual", "project round trip", "selection round trip", "native undo"] {
            bridge.draftEditorModel = nil
            bridge.preferredProjectID = ""
            bridge.bindStructuredDraftToProject(projectID: "", projectTitle: "", versionID: "",
                                                phase: "", outline: .empty, projectCharacters: [])
            bridge.draftText = ""
            XCTAssertTrue(bridge.committedWriteProjectIDSnapshot().isEmpty)
            let origin = bridge.streamOrigin(requiresMount: true)
            let model = makeModel(projectID: "")
            model.isLoading = true
            let (coordinator, editor) = prepareDeferredTyping(model: model)
            let delivery = Task { @MainActor in
                await bridge.waitForOpeningEditor(origin, timeout: .seconds(1))
            }
            if change == "manual" {
                model.selectedProjectID = project.id
            } else {
                model.restoreProjectSelection(from: list)
                XCTAssertEqual(model.initialListSelection?.selectionID, origin.selectionID)
                XCTAssertEqual(model.initialListSelection?.projectID, project.id)
            }
            XCTAssertEqual(model.selectedProjectID, project.id)
            try await Task.sleep(for: .milliseconds(45))
            XCTAssertEqual(bridge.editorProjectSelectionID, origin.selectionID)
            XCTAssertEqual(model.editorExternalDraftMutationRevision, 1)
            XCTAssertFalse(bridge.isCurrent(origin))
            model.selectedProject = project
            model.hydrateDraft(from: project)
            XCTAssertEqual(model.editorExternalDraftMutationRevision, 2)
            XCTAssertEqual(bridge.preferredProjectID, project.id)
            switch change {
            case "project round trip":
                model.selectedProjectID = "other"
                model.selectedProjectID = project.id
            case "selection round trip":
                bridge.preferredProjectID = "other"
                bridge.preferredProjectID = project.id
            case "native undo":
                model.publishNativeEditorDraft("Changed")
                model.publishNativeEditorDraft(saved)
            default: break
            }
            model.isLoading = false
            coordinator.parent = makeModelNativeEditor(model)
            coordinator.reconcileModelText(in: editor, documentDidChange: true)
            let ready = await delivery.value
            XCTAssertEqual(ready, change == "restore", change)
            XCTAssertEqual(bridge.isCurrent(origin), change == "restore", change)
            if ready {
                editor.selectedRange = NSRange(location: saved.utf16.count, length: 0)
                coordinator.applyInsertion(.init(text: "Doors open.", mode: .insert))
            }
            XCTAssertTrue(editor.text.hasPrefix(saved), change)
            XCTAssertEqual(editor.text.contains("Doors open."), change == "restore", change)
        }
    }

    func testHomeResponseWaitsForSavedProjectDetailAndRejectsInterveningChanges() async throws {
        let bridge = ScreenplayLiveDraftBridge.shared
        let prior = (bridge.draftEditorModel, bridge.preferredProjectID, bridge.projectBinding, bridge.draftText,
                     bridge.preferredVersionID, bridge.latestPhase)
        defer {
            bridge.draftEditorModel = prior.0
            bridge.preferredProjectID = prior.1
            bridge.draftText = prior.3
            bridge.projectBinding = prior.2
            bridge.preferredVersionID = prior.4
            bridge.latestPhase = prior.5
        }
        let saved = "EXT. STATION - DAWN\nThe platform is deserted."
        let data = try JSONSerialization.data(withJSONObject: ["id": "saved-a", "title": "Train",
            "activeVersionId": "v1", "versions": [["id": "v1", "draft": saved]]])
        let project = try JSONDecoder().decode(BackendScreenplayProjectSummary.self, from: data)
        let client = BackendClient(persistBackendBaseURL: false)
        for change in ["none", "project round trip", "undo", "native undo", "cancel", "timeout"] {
            bridge.draftEditorModel = nil
            bridge.preferredProjectID = project.id
            bridge.draftText = ""
            let origin = bridge.streamOrigin(requiresMount: true)
            let owner = bridge.captureTurnOwner(using: client, origin: origin)
            XCTAssertFalse(client.acceptsTurnResult(owner))
            let delivery = Task { @MainActor in
                await bridge.waitForOpeningEditor(origin, timeout: change == "timeout" ? .zero : .seconds(2))
            }
            await drainDeferredPublication()
            let model = makeModel(projectID: "")
            model.isLoading = true
            let (coordinator, editor) = prepareDeferredTyping(model: model)
            XCTAssertTrue(editor.text.isEmpty)
            XCTAssertFalse(client.acceptsTurnResult(owner))
            model.selectedProjectID = project.id
            model.selectedProject = project
            XCTAssertFalse(client.acceptsTurnResult(owner))
            if change == "cancel" { delivery.cancel() }
            model.hydrateDraft(from: project)
            XCTAssertEqual(model.fountainDraft, saved)
            XCTAssertFalse(client.acceptsTurnResult(owner))
            switch change {
            case "project round trip":
                model.selectedProjectID = "other"
                model.selectedProjectID = project.id
            case "undo":
                model.fountainDraft = "Replacement"
                model.fountainDraft = saved
            case "native undo":
                model.publishNativeEditorDraft("Changed")
                model.publishNativeEditorDraft(saved)
            default: break
            }
            model.isLoading = false
            coordinator.parent = makeModelNativeEditor(model)
            coordinator.reconcileModelText(in: editor, documentDidChange: true)
            let ready = await delivery.value
            XCTAssertEqual(ready, change == "none", change)
            XCTAssertEqual(client.acceptsTurnResult(owner), change == "none", change)
            if client.acceptsTurnResult(owner) {
                editor.selectedRange = NSRange(location: saved.utf16.count, length: 0)
                coordinator.applyInsertion(.init(text: "A train arrives.", mode: .insert))
            }
            XCTAssertTrue(editor.text.hasPrefix(saved), change)
            XCTAssertEqual(editor.text.contains("A train arrives."), change == "none", change)
        }
    }

    func testHomeTurnCannotAdoptAReplacementBeforeFirstDelivery() async {
        let bridge = ScreenplayLiveDraftBridge.shared
        let prior = (bridge.draftEditorModel, bridge.preferredProjectID, bridge.draftText)
        defer {
            bridge.draftEditorModel = prior.0
            bridge.preferredProjectID = prior.1
            bridge.draftText = prior.2
        }
        bridge.preferredProjectID = "project-a"
        bridge.draftText = ""
        let client = BackendClient(persistBackendBaseURL: false)
        for change in ["different project", "project round trip", "replacement", "undo", "remount", "selection"] {
            bridge.draftEditorModel = nil
            let home = bridge.captureTurnOwner(using: client)
            let preview = bridge.beginDraftPreviewOperation()
            defer { bridge.interruptDraftPreview(operationID: preview) }
            let model = makeModel()
            _ = makeModelNativeEditor(model)
            let replacement = makeModel()
            switch change {
            case "different project": model.selectedProjectID = "project-b"
            case "project round trip":
                model.selectedProjectID = "project-b"
                model.selectedProjectID = "project-a"
            case "replacement": model.fountainDraft = "Writer's page."
            case "undo":
                model.fountainDraft = "Writer's page."
                model.fountainDraft = ""
            case "remount": _ = makeModelNativeEditor(replacement)
            default:
                bridge.preferredProjectID = "project-b"
                bridge.preferredProjectID = "project-a"
            }
            await drainDeferredPublication()
            withExtendedLifetime((model, replacement)) {
                XCTAssertFalse(client.acceptsTurnResult(home), change)
                XCTAssertFalse(bridge.acceptsDraftPreview(preview), change)
                XCTAssertTrue(client.acceptsTurnResult(bridge.captureTurnOwner(using: client)), change)
            }
        }
    }

    func testOriginalAuthorityRequiredBeforeFirstPreviewOrCommitAfterRerender() {
        let bridge = ScreenplayLiveDraftBridge.shared
        for mode in [ScreenplayInsertionRequest.Mode.streamPreview, .streamCommit] {
            let model = makeModel()
            model.fountainDraft = "Old."
            let (coordinator, editor) = prepareDeferredTyping(model: model)
            let operation = bridge.beginDraftPreviewOperation()
            model.fountainDraft = "Replacement."
            coordinator.parent = makeModelNativeEditor(model)
            coordinator.reconcileModelText(in: editor, documentDidChange: false)
            coordinator.applyInsertion(.init(text: "Late.", mode: mode, previewOperationID: operation))
            XCTAssertEqual(editor.text, "Replacement.")
            XCTAssertEqual(model.fountainDraft, "Replacement.")
            XCTAssertFalse(bridge.acceptsDraftPreview(operation))
            let next = bridge.beginDraftPreviewOperation()
            XCTAssertTrue(bridge.acceptsDraftPreview(next))
            bridge.interruptDraftPreview(operationID: next)
        }
    }

    func testLineStreamRejectsFirstFrameProgressFinalAndRollbackAcrossReplacementOrProjectSwitch() {
        let bridge = ScreenplayLiveDraftBridge.shared
        for projectSwitch in [false, true] {
            for started in [false, true] {
                for mode in [ScreenplayInsertionRequest.Mode.streamInsertProgress, .streamInsertFinalize, .streamInsertCancel] {
                    let model = makeModel()
                    model.fountainDraft = "An old draft with a very long last line."
                    let (coordinator, editor) = prepareDeferredTyping(model: model)
                    editor.selectedRange = NSRange(location: editor.text.utf16.count, length: 0)
                    let operation = bridge.beginLineInsertion()
                    if started {
                        coordinator.applyInsertion(.init(text: "First.", mode: .streamInsertProgress, lineOperationID: operation))
                        XCTAssertTrue(editor.text.contains("First."))
                    }
                    if projectSwitch {
                        model.selectedProjectID = "project-b"
                    } else {
                        model.fountainDraft = "X"
                    }
                    let saved = model.fountainDraft
                    coordinator.parent = makeModelNativeEditor(model)
                    coordinator.reconcileModelText(in: editor, documentDidChange: projectSwitch)
                    coordinator.applyInsertion(.init(text: "Late.", mode: mode, lineOperationID: operation))
                    coordinator.applyInsertion(.init(text: "Fallback.", mode: .streamInsertFinalize, lineOperationID: operation))
                    XCTAssertEqual(editor.text, saved)
                    XCTAssertEqual(model.fountainDraft, saved)
                    XCTAssertNil(coordinator.streamingInsert.range)
                }
            }
        }
    }

    func testShorteningPreviewRejectsLateFramesButAllowsAnIdenticalNewRequest() async {
        let bridge = ScreenplayLiveDraftBridge.shared
        let previous = bridge.onPageGenerationInterrupted
        var interruptions = 0
        bridge.onPageGenerationInterrupted = { if $0 == .manualTyping { interruptions += 1 } }
        defer { bridge.onPageGenerationInterrupted = previous }
        var draft = "Long intro 🎬\nA writer at the desk."
        let coordinator = makeCoordinator(text: Binding(get: { draft }, set: { draft = $0 }))
        let editor = FocusedTextView()
        coordinator.textView = editor
        editor.text = draft
        editor.selectedRange = NSRange(location: draft.utf16.count, length: 0)
        let old = bridge.beginDraftPreviewOperation()
        coordinator.beginRepresentableUpdate()
        coordinator.applyInsertion(.init(text: "Door opens.", mode: .streamPreview, previewOperationID: old))
        XCTAssertTrue(editor.text.contains("Door opens."))
        coordinator.textViewDidChange(editor) // Attribute notification before the binding has caught up.
        XCTAssertEqual(bridge.draftPreviewOperationID, old)
        editor.text = "Mine."
        coordinator.textViewDidChange(editor)
        coordinator.endRepresentableUpdate()
        await drainDeferredPublication()
        XCTAssertEqual(interruptions, 1)
        XCTAssertNil(bridge.draftPreviewOperationID)
        assertLateFramesIgnored(old, coordinator: coordinator, editor: editor)
        XCTAssertEqual(draft, "Mine.")

        let fresh = bridge.beginDraftPreviewOperation()
        defer { bridge.interruptDraftPreview(operationID: fresh) }
        coordinator.applyInsertion(.init(text: "Door opens.", mode: .streamPreview, previewOperationID: fresh))
        XCTAssertTrue(editor.text.contains("Door opens."))
        assertLateFramesIgnored(old, coordinator: coordinator, editor: editor)
        coordinator.applyInsertion(.init(text: "Door closes.", mode: .streamCommit, previewOperationID: fresh))
        XCTAssertTrue(draft.contains("Door closes."))
        XCTAssertTrue(draft.contains("Mine."))
        XCTAssertFalse(draft.contains("Door opens."))
    }

    func testWriterEditDuringOneShotFallbackRetiresOnlyThatRequest() {
        let bridge = ScreenplayLiveDraftBridge.shared
        let previous = bridge.onPageGenerationInterrupted
        bridge.onPageGenerationInterrupted = nil
        defer { bridge.onPageGenerationInterrupted = previous }
        var draft = "Before."
        let coordinator = makeCoordinator(text: Binding(get: { draft }, set: { draft = $0 }))
        coordinator.parent.selectionID = bridge.editorProjectSelectionID
        let editor = FocusedTextView()
        editor.text = draft
        coordinator.textView = editor
        let old = bridge.beginDraftPreviewOperation()
        coordinator.applyInsertion(.init(text: "Partial.", mode: .streamPreview, previewOperationID: old))
        coordinator.applyInsertion(.init(text: "", mode: .streamCancel, previewOperationID: old))
        XCTAssertEqual(draft, "Before.")
        editor.text = "Writer."
        coordinator.textViewDidChange(editor)
        XCTAssertNil(bridge.draftPreviewOperationID)
        assertLateFramesIgnored(old, coordinator: coordinator, editor: editor)
        let fresh = bridge.beginDraftPreviewOperation()
        defer { bridge.interruptDraftPreview(operationID: fresh) }
        bridge.finishDraftPreviewRequest(old)
        XCTAssertTrue(bridge.draftPreviewRequestInFlight)
        coordinator.applyInsertion(.init(text: "Final.", mode: .streamCommit, previewOperationID: fresh))
        XCTAssertTrue(draft.contains("Writer."))
        XCTAssertTrue(draft.contains("Final."))
    }

    func testPreviewRejectsExternalNativeReplacementEvenWithoutAnEditNotification() {
        for replacement in ["X", "Cafe\u{301}!", "Other"] {
            var draft = "Before"
            let coordinator = makeCoordinator(text: Binding(get: { draft }, set: { draft = $0 }))
            let editor = FocusedTextView()
            editor.text = draft
            editor.selectedRange = NSRange(location: 0, length: draft.utf16.count)
            coordinator.textView = editor
            let operation = ScreenplayLiveDraftBridge.shared.beginDraftPreviewOperation()
            coordinator.applyInsertion(.init(text: "Café!", mode: .streamPreview, previewOperationID: operation))
            draft = replacement
            editor.text = draft
            assertLateFramesIgnored(operation, coordinator: coordinator, editor: editor)
            XCTAssertNil(coordinator.streamingPreview.range)
            XCTAssertEqual(Data(draft.utf8), Data(replacement.utf8))
        }
    }

    func testPreviewRejectsProjectOrAuthorityChangeEvenWithIdenticalText() {
        for changeProject in [true, false] {
            var draft = "Same page."
            let binding = Binding(get: { draft }, set: { draft = $0 })
            var authority = ScreenplayEditorModelAuthority(documentID: "project-a", externalMutationRevision: 0)
            let coordinator = makeNativeEditor(text: binding, currentModelAuthority: { authority }).makeCoordinator()
            let editor = FocusedTextView()
            editor.text = draft
            coordinator.textView = editor
            let operation = ScreenplayLiveDraftBridge.shared.beginDraftPreviewOperation()
            coordinator.applyInsertion(.init(text: "A door.", mode: .streamPreview, previewOperationID: operation))
            let saved = draft
            if changeProject {
                coordinator.parent = makeNativeEditor(text: binding, documentID: "project-b")
                coordinator.reconcileModelText(in: editor, documentDidChange: true)
            } else {
                authority.externalMutationRevision += 1 // Before the next representable render.
            }
            assertLateFramesIgnored(operation, coordinator: coordinator, editor: editor)
            XCTAssertNil(coordinator.streamingPreview.range)
            XCTAssertEqual(draft, saved)
        }
    }

    func testUndoDuringPreviewCannotTriggerCommitFallback() {
        final class UndoableEditor: UITextView {
            let history = UndoManager()
            override var undoManager: UndoManager? { history }
        }
        let bridge = ScreenplayLiveDraftBridge.shared
        let previous = bridge.onPageGenerationInterrupted
        bridge.onPageGenerationInterrupted = nil
        defer { bridge.onPageGenerationInterrupted = previous }
        var draft = "A page."
        let coordinator = makeCoordinator(text: Binding(get: { draft }, set: { draft = $0 }))
        let editor = UndoableEditor()
        editor.text = draft
        coordinator.textView = editor
        let operation = bridge.beginDraftPreviewOperation()
        coordinator.applyInsertion(.init(text: "A door.", mode: .streamPreview, previewOperationID: operation))
        editor.history.registerUndo(withTarget: editor) { $0.text = "Undo." }
        coordinator.applyEditorAction(.init(id: UUID(), action: .undo))
        assertLateFramesIgnored(operation, coordinator: coordinator, editor: editor)
        XCTAssertEqual(draft, "Undo.")
    }

    private func assertLateFramesIgnored(
        _ operation: UUID, coordinator: IOSCursorInsertTextEditor.Coordinator, editor: UITextView
    ) {
        let bytes = Data(editor.text.utf8)
        let selection = editor.selectedRange
        for mode in [ScreenplayInsertionRequest.Mode.streamPreview, .streamCommit, .streamCancel] {
            coordinator.applyInsertion(.init(text: "Late.", mode: mode, previewOperationID: operation))
            XCTAssertEqual(Data(editor.text.utf8), bytes)
            XCTAssertEqual(editor.selectedRange, selection)
        }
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
        model.applyStructuralUITestDraft(saved, versionID: "saved")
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

        // A slow layout can let the 900 ms draft comparison run before the selection echo settles.
        await model.handleDraftDebouncedChange(model.fountainDraft)
        XCTAssertFalse(model.hasUnsavedDraftChanges)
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
        coordinator.streamingInsert.range = NSRange(location: 0, length: 1)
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

    private func makeModel(projectID: String = "project-a") -> ScreenplayStudioViewModel {
        let suite = "ScreenplayEditorBindingIntegrationTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let model = ScreenplayStudioViewModel(localDraftRecoveryStore:
            ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: "local-draft"))
        model.autosaveEnabled = false
        model.selectedProjectID = projectID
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
                                  currentModelAuthority: (() -> ScreenplayEditorModelAuthority)? = nil,
                                  currentReplacementSubmissionID: (() -> String)? = nil,
                                  lastCommittedWrite: Binding<ScreenplayCommittedWrite?> = .constant(nil),
                                  insertionRequest: Binding<ScreenplayInsertionRequest?> = .constant(nil),
                                  pendingReplacementTarget: Binding<ScreenplayPendingReplacementTarget?> = .constant(nil),
                                  submittedReplacementTarget: Binding<ScreenplayPendingReplacementTarget?> = .constant(nil))
        -> IOSCursorInsertTextEditor {
        IOSCursorInsertTextEditor(
            text: text, documentID: documentID, externalMutationRevision: externalRevision,
            currentModelAuthority: currentModelAuthority,
            currentReplacementSubmissionID: currentReplacementSubmissionID,
            activeScreenplayElement: .constant(.action),
            insertionRequest: insertionRequest, lineJumpRequest: .constant(nil),
            lineHighlightRequest: .constant(nil), anchoredTextRectRequest: .constant(nil),
            anchoredTextRectSnapshot: .constant(nil), editorFocusRequest: .constant(nil),
            editorActionRequest: .constant(nil), editorSelection: .constant(nil),
            currentCursorLine: .constant(1), lastCommittedWrite: lastCommittedWrite,
            pendingReplacementTarget: pendingReplacementTarget, submittedReplacementTarget: submittedReplacementTarget
        )
    }
}
#endif
