import SwiftUI
import ScreenplayStudio

struct ScreenplayInsertionRequest: Identifiable, Equatable {
    enum Mode: String, Equatable {
        case insert
        case streamPreview
        case streamCommit
        case streamCancel
        case streamInsertProgress
        case streamInsertFinalize
        case streamInsertCancel
        case voiceRevealPrepare
        case voiceRevealUpdate
        case voiceRevealFinalize
        case voiceRevealCancel
    }

    struct Stream: Equatable {
        let id = UUID()
        let selectionID: UUID
        let documentID: String
    }

    let stream: Stream?
    let id: UUID
    let text: String
    let mode: Mode
    let replacementTarget: ScreenplayPendingReplacementTarget?
    let voiceRevealState: ScreenplayVoiceRevealPresentationState?

    init(
        id: UUID = UUID(),
        text: String,
        mode: Mode = .insert,
        replacementTarget: ScreenplayPendingReplacementTarget? = nil,
        voiceRevealState: ScreenplayVoiceRevealPresentationState? = nil,
        stream: Stream? = nil
    ) {
        self.id = id
        self.stream = stream
        self.text = text
        self.mode = mode
        self.replacementTarget = replacementTarget
        self.voiceRevealState = voiceRevealState
    }
}

struct ScreenplayEditorActionRequest: Identifiable, Equatable {
    enum Action: Equatable {
        case undo
        case redo
        case format(ScreenplayEditorElement, documentID: String, selectionID: UUID)
    }

    let id: UUID
    let action: Action
}

extension ScreenplayLiveDraftBridge {
    func requestParagraphFormat(_ element: ScreenplayEditorElement, documentID: String) {
        requestEditorAction(.format(element, documentID: documentID, selectionID: editorProjectSelectionID))
    }
}

#if os(iOS)
import UIKit

extension IOSCursorInsertTextEditor.Coordinator {
    // Progress frames are cumulative. Keep them on the native page until finalize
    // so SwiftUI cannot acknowledge, restore or autosave a half-written scene.
    struct NativeInsertionFrame {
        let stream: ScreenplayInsertionRequest.Stream?
        let authority: ScreenplayEditorModelAuthority
        let selectionID: UUID?
        let text: String
    }

    func ownsLineStreamFrame(in editor: UITextView) -> Bool {
        guard let frame = lineStreamFrame, let range = streamingInsertRange,
              frame.selectionID == parent.selectionID, frame.authority == parent.modelAuthority,
              frame.authority == parent.renderedModelAuthority,
              parent.text.utf8.elementsEqual(streamingInsertBaseText.utf8),
              let current = editor.text, current.utf8.elementsEqual(frame.text.utf8),
              Range(range, in: current) != nil else { return false }
        return true
    }

    func ownsVoiceFrame(in editor: UITextView) -> Bool {
        guard let frame = voiceFrame, let range = voiceRevealContentRange,
              frame.selectionID == parent.selectionID, frame.authority == parent.modelAuthority,
              frame.authority == parent.renderedModelAuthority,
              parent.text.utf8.elementsEqual(voiceRevealBaseText.utf8),
              let current = editor.text, current.utf8.elementsEqual(frame.text.utf8),
              Range(range, in: current) != nil else { return false }
        return true
    }

    // Only revealed characters belong in UITextView. An invisible suffix can leak
    // through typing, Return, copy or accessibility before playback has finished.
    func renderVoiceFrame(_ request: ScreenplayInsertionRequest, in editor: UITextView,
                          state: ScreenplayVoiceRevealPresentationState) {
        guard let source = preparedVoiceInsertion, let old = voiceRevealInsertedRange else { return }
        let full = source.text as NSString
        let end = NSMaxRange(source.core)
        var boundary = request.mode == .voiceRevealFinalize ? end :
            source.core.location + min(source.core.length, max(0, state.visibleUTF16Length))
        if boundary < end {
            boundary = max(source.core.location, full.rangeOfComposedCharacterSequence(at: boundary).location)
        }
        let count = boundary - source.core.location
        let part = count == 0
            ? (voiceRevealBaseText as NSString).substring(with: voiceRevealOriginalSelection)
            : full.replacingCharacters(in: NSRange(location: boundary, length: end - boundary), with: "")
        let updated = NSRange(location: old.location, length: part.utf16.count)
        let core = NSRange(location: old.location + (count == 0 ? 0 : source.core.location), length: count)

        isApplyingProgrammaticChange = true
        defer { isApplyingProgrammaticChange = false }
        if voiceRevealContentRange != core {
            editor.textStorage.replaceCharacters(in: old, with: part)
            editor.selectedRange = count == 0 ? voiceRevealOriginalSelection : NSRange(location: NSMaxRange(core), length: 0)
        }
        voiceRevealInsertedRange = updated
        voiceRevealContentRange = core
        activeVoiceRevealState = state
        voiceFrame = NativeInsertionFrame(stream: request.stream, authority: parent.renderedModelAuthority,
                                          selectionID: parent.selectionID, text: editor.text ?? "")
        refreshScreenplayPresentationAndTyping()
    }

    func acceptsInsertion(_ request: ScreenplayInsertionRequest) -> Bool {
        if let stream = request.stream {
            guard stream.id != retiredLineStreamID, stream.id != retiredVoiceStreamID,
                  stream.documentID == parent.documentID, stream.selectionID == parent.selectionID,
                  stream.selectionID == ScreenplayLiveDraftBridge.shared.editorProjectSelectionID else { return false }
        }
        if let frame = voiceFrame, let next = request.stream, frame.stream != next {
            // A replacement can supersede the cancellation before SwiftUI renders it.
            guard request.mode != .voiceRevealCancel, request.mode != .streamInsertCancel,
                  parent.insertionRequest?.id == request.id, let editor = textView,
                  ownsVoiceFrame(in: editor) else { return false }
            clearVoiceRevealPresentation(in: editor, preserveCurrentText: false, clearTargets: false)
        }
        switch request.mode {
        case .voiceRevealPrepare, .voiceRevealUpdate, .voiceRevealFinalize, .voiceRevealCancel:
            guard let editor = textView, parent.modelAuthority == parent.renderedModelAuthority else { return false }
            guard let frame = voiceFrame else { return true }
            guard ownsVoiceFrame(in: editor) else {
                resetVoiceRevealState()
                return false
            }
            return frame.stream == request.stream && request.mode != .voiceRevealPrepare
        case .streamInsertProgress, .streamInsertFinalize, .streamInsertCancel:
            guard let editor = textView, parent.modelAuthority == parent.renderedModelAuthority else { return false }
            guard streamingInsertRange != nil else { return true }
            guard ownsLineStreamFrame(in: editor) else {
                resetStreamingInsertState()
                return false
            }
            if request.mode != .streamInsertCancel, request.stream != lineStreamFrame?.stream {
                // SwiftUI can coalesce the old cancellation and the next page.
                guard parent.insertionRequest?.id == request.id else { return false }
                cancelStreamingInsert(clearTargets: false)
            }
            return true
        default:
            return true
        }
    }

    func reconcileModelText(in editor: UITextView, documentDidChange: Bool) {
        guard !isApplyingProgrammaticChange else { return }
        if !documentDidChange, awaitsFinalPagePublication(in: editor) { return }
        if voiceFrame != nil {
            if !documentDidChange, ownsVoiceFrame(in: editor) { return }
            resetVoiceRevealState()
        }
        if streamingInsertRange != nil {
            if !documentDidChange, ownsLineStreamFrame(in: editor) { return }
            resetStreamingInsertState()
        }
        if lastKnownActiveElement != parent.activeScreenplayElement {
            applyActiveElementFromBinding(parent.activeScreenplayElement)
        }
        let incoming = parent.text
        let replace = shouldApplyModelText(incomingText: incoming, to: editor, documentDidChange: documentDidChange)
        guard replace || documentDidChange else { return }
        isApplyingProgrammaticChange = true
        if replace {
            let location = min(editor.selectedRange.location, incoming.utf16.count)
            editor.text = incoming
            editor.selectedRange = NSRange(location: location, length: 0)
        }
        explicitCurrentLineElement = nil
        explicitCurrentLineLocation = nil
        primeParagraphElements(for: incoming)
        refreshScreenplayPresentationAndTyping()
        isApplyingProgrammaticChange = false
        textViewDidChangeSelection(editor)
        refreshAnchoredTextRectSnapshot()
    }

    func publishEditorText(_ text: String) {
        guard !parent.text.utf8.elementsEqual(text.utf8) else { return }
        pendingEditorPublications.record(text)
        parent.text = text
    }

    func shouldApplyModelText(
        incomingText: String,
        to textView: UITextView,
        documentDidChange: Bool
    ) -> Bool {
        // A Binding reads today's model, even when held by yesterday's parent.
        // Keep the previous render's value independently of that live binding.
        let externalMutationDidChange = parent.externalMutationRevision != lastRenderedExternalMutationRevision
        defer {
            lastRenderedModelText = incomingText
            lastRenderedExternalMutationRevision = parent.externalMutationRevision
        }
        // An external revision wins now, but keep known native receipts until
        // acknowledged: a late old echo must not roll that restore forward.
        if documentDidChange {
            pendingEditorPublications.reset()
        } else if !externalMutationDidChange, pendingEditorPublications.acknowledge(incomingText) {
            return false
        }
        return ScreenplayEditorTextBindingPolicy.shouldApplyModelText(
            incomingText: incomingText,
            currentEditorText: textView.text ?? "",
            lastRenderedModelText: lastRenderedModelText,
            isEditorFocused: textView.isFirstResponder,
            documentDidChange: documentDidChange || externalMutationDidChange
        )
    }

    func canPublishDeferredControl<Value: Equatable>(
        _ pending: DeferredBindingValue<Value?>, current: Value?, generationAccepted: Bool
    ) -> Bool {
        guard current == pending.expected else { return false }
        let authority = parent.modelAuthority
        if pending.value == nil {
            let submissionID = parent.currentReplacementSubmissionID?() ?? ""
            guard submissionID == pending.replacementSubmissionID else { return false }
            // A nil cleanup can retire only this same operation's unchanged
            // control. A reused target UUID does not authorize clearing B.
            if pending.expected != nil, !submissionID.isEmpty,
               pending.authority.documentID == authority.documentID { return true }
        }
        return pending.authority == authority && generationAccepted
    }

    func coalesce<Value: Equatable>(
        _ pending: inout DeferredBindingValue<Value>?,
        current: Value,
        value: Value,
        requestID: UUID? = nil
    ) {
        let generation = activeRepresentableUpdateGeneration ?? representableUpdateGeneration
        let authority = parent.renderedModelAuthority
        let submissionID = parent.currentReplacementSubmissionID?() ?? ""
        if var existing = pending, existing.generation == generation,
           existing.authority == authority, existing.replacementSubmissionID == submissionID {
            existing.value = value
            existing.requestID = requestID ?? existing.requestID
            pending = existing
        } else {
            pending = DeferredBindingValue(
                expected: current,
                value: value,
                generation: generation,
                requestID: requestID, authority: authority,
                replacementSubmissionID: submissionID
            )
        }
        scheduleDeferredPublicationFlush()
    }
}

extension IOSCursorInsertTextEditor {
    var renderedModelAuthority: ScreenplayEditorModelAuthority {
        ScreenplayEditorModelAuthority(documentID: documentID,
            externalMutationRevision: externalMutationRevision)
    }

    var modelAuthority: ScreenplayEditorModelAuthority {
        currentModelAuthority?() ?? renderedModelAuthority
    }
}
#endif
