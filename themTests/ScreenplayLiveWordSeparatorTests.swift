import XCTest
import SwiftUI
import ScreenplayStudio
@testable import them
#if os(iOS)
import UIKit

@MainActor
final class ScreenplayLiveWordSeparatorTests: XCTestCase {
    private final class Draft {
        var text: String
        init(_ text: String) { self.text = text }
    }

    func testCharacterTypingPreservesTheSeparatorBetweenNames() async {
        let (editor, coordinator, draft) = fixture("JOHN", element: .character)
        for fragment in [" ", "DOE"] {
            editor.text += fragment
            editor.selectedRange = NSRange(location: (editor.text as NSString).length, length: 0)
            coordinator.textViewDidChange(editor)
        }
        XCTAssertEqual(editor.text, "JOHN DOE")
        XCTAssertEqual(draft.text, "JOHN DOE")
    }

    func testSceneHeadingTypingKeepsItsNextWordSeparator() async {
        let raw = "EXT. PIER - NIGHT "
        let (editor, coordinator, draft) = fixture(raw, element: .sceneHeading)
        coordinator.textViewDidChange(editor)
        XCTAssertEqual(editor.text, raw)
        XCTAssertEqual(draft.text, raw)
    }

    func testActionBindingRefreshDoesNotConsumeTheNextWordSeparator() async {
        let raw = "She counts seven red lights "
        let (editor, coordinator, draft) = fixture(raw, element: .action)
        coordinator.applyActiveElementFromBinding(.action)
        XCTAssertEqual(editor.text, raw)
        XCTAssertEqual(draft.text, raw)
    }

    func testDialogueBindingRefreshPreservesTrailingSpacesAndTab() async {
        let raw = "We still have time.  \t"
        let (editor, coordinator, draft) = fixture(raw, element: .dialogue)
        coordinator.applyActiveElementFromBinding(.dialogue)
        XCTAssertEqual(editor.text, raw)
        XCTAssertEqual(draft.text, raw)
    }

    func testOrdinaryActionDelegateAlreadyPreservesItsSeparator() async {
        let raw = "She counts seven red lights "
        let (editor, coordinator, draft) = fixture(raw, element: .action)
        coordinator.textViewDidChange(editor)
        XCTAssertEqual(editor.text, raw)
        XCTAssertEqual(draft.text, raw)
    }

    func testCompletedLineFormattingStillHasItsExistingTrimContract() async {
        XCTAssertEqual(FountainFormatter.normalizeEditorLine("JOHN ", as: .character), "JOHN")
    }

    func testPasteAcceptsOnlyTheFirstDownBeforeVIsReleased() {
        var cycle = ScreenplayPasteKeyCycle()
        XCTAssertTrue(cycle.begin(keyCode: .keyboardV))
        XCTAssertFalse(cycle.begin(keyCode: .keyboardV))
        XCTAssertFalse(cycle.begin(keyCode: .keyboardV))
    }

    func testCommandReleaseDoesNotRearmAHeldPasteKey() {
        var cycle = ScreenplayPasteKeyCycle()
        XCTAssertTrue(cycle.begin(keyCode: .keyboardV))
        cycle.end(keyCode: .keyboardLeftGUI)
        XCTAssertFalse(cycle.begin(keyCode: .keyboardV))
        cycle.end(keyCode: .keyboardV)
        XCTAssertTrue(cycle.begin(keyCode: .keyboardV))
    }

    func testSecondDeliberatePasteIsAcceptedImmediatelyWhileCommandRemainsDown() {
        var cycle = ScreenplayPasteKeyCycle()
        XCTAssertTrue(cycle.begin(keyCode: .keyboardV))
        cycle.end(keyCode: .keyboardV)
        XCTAssertTrue(cycle.begin(keyCode: .keyboardV))
        XCTAssertFalse(cycle.begin(keyCode: .keyboardV))
    }

    func testCancelledPressCanResetWithoutReceivingAKeyUp() {
        var cycle = ScreenplayPasteKeyCycle()
        XCTAssertTrue(cycle.begin(keyCode: .keyboardV))
        cycle.reset()
        XCTAssertTrue(cycle.begin(keyCode: .keyboardV))
        XCTAssertFalse(cycle.begin(keyCode: .keyboardV))
    }

    func testRepeatedNativePasteActionIsAcceptedOncePerKeyPress() {
        var cycle = ScreenplayPasteKeyCycle()
        XCTAssertTrue(cycle.begin(keyCode: .keyboardV))
        XCTAssertTrue(cycle.acceptPasteAction())
        XCTAssertFalse(cycle.acceptPasteAction())
        XCTAssertFalse(cycle.begin(keyCode: .keyboardV))
        XCTAssertFalse(cycle.acceptPasteAction())
        cycle.end(keyCode: .keyboardV)
        XCTAssertTrue(cycle.begin(keyCode: .keyboardV))
        XCTAssertTrue(cycle.acceptPasteAction())
    }

    func testMenuPastesRemainIndependentAfterKeyboardPasteOrCancellation() {
        var cycle = ScreenplayPasteKeyCycle()
        XCTAssertTrue(cycle.begin(keyCode: .keyboardV))
        XCTAssertTrue(cycle.acceptPasteAction())
        cycle.end(keyCode: .keyboardV)
        XCTAssertTrue(cycle.acceptPasteAction())
        XCTAssertTrue(cycle.acceptPasteAction())
        XCTAssertTrue(cycle.begin(keyCode: .keyboardV))
        cycle.reset()
        XCTAssertTrue(cycle.acceptPasteAction())
    }

    func testPlainTextPastePublishesExactSourceAtSelection() {
        let original = "prefix [selection] suffix"
        let selection = (original as NSString).range(of: "[selection]")
        for pasted in ["\tEXT. Pier – dusk  \r\n\r\nI move carefully\n===\n\n", "a", "\n", "Cafe\u{301}  "] {
            let editor = HollywoodScreenplayUITextView()
            let (_, coordinator, draft) = fixture(original, element: .character, editor: editor)
            editor.delegate = coordinator
            editor.selectedRange = selection
            editor.pastePlainText(pasted)
            let expected = (original as NSString).replacingCharacters(in: selection, with: pasted)
            XCTAssertEqual(Data(editor.text.utf8), Data(expected.utf8))
            XCTAssertEqual(Data(draft.text.utf8), Data(expected.utf8))
            XCTAssertEqual(editor.selectedRange, NSRange(location: selection.location + pasted.utf16.count, length: 0))
        }
    }

    func testReopenedAuthoredPageStylesActionSeparatelyFromSpokenLines() {
        let source = "JUNE\n(quietly)\nUse my credit.\nKeep the rest.\n\n===\n\nNow the room goes up.\n\nHAL\nI get to keep this face?\n"
        let (editor, coordinator, draft) = fixture(source, element: .action)
        XCTAssertEqual(coordinator.paragraphElements, [
            .character, .parenthetical, .dialogue, .dialogue, nil, .action, nil, .action, nil, .character, .dialogue, nil,
        ])
        XCTAssertEqual(Data(editor.text.utf8), Data(source.utf8))
        XCTAssertEqual(Data(draft.text.utf8), Data(source.utf8))
    }

    func testNativeReconcileEndsDialogueAtBlankLinesAndRetainsChosenFormat() {
        let prefix = "HAL\n(quietly)\nKeep it.\n\n"
        let source = prefix + "Now the room goes up.\n\nJUNE\nTake the corner.\n\nShe nods."
        let (editor, coordinator, draft) = fixture(prefix, element: .action)
        editor.text = source
        editor.selectedRange = NSRange(location: 0, length: 0)
        coordinator.textViewDidChange(editor)
        XCTAssertEqual(coordinator.paragraphElements, [
            .character, .parenthetical, .dialogue, nil, .action, nil, .character, .dialogue, nil, .action,
        ])

        // The writer can still choose dialogue deliberately after a blank.
        let lastLine = (source as NSString).range(of: "She nods.")
        editor.selectedRange = NSRange(location: lastLine.location, length: 0)
        coordinator.applyShortcutElement(.dialogue)
        coordinator.primeParagraphElements(for: source, attributedText: editor.attributedText)
        XCTAssertEqual(coordinator.paragraphElements.last ?? nil, .dialogue)
        XCTAssertEqual(Data(editor.text.utf8), Data(source.utf8))
        XCTAssertEqual(Data(draft.text.utf8), Data(source.utf8))
    }

    private func fixture(
        _ text: String,
        element: ScreenplayEditorElement,
        editor: UITextView = UITextView(frame: CGRect(x: 0, y: 0, width: 227, height: 200))
    )
        -> (UITextView, IOSCursorInsertTextEditor.Coordinator, Draft) {
        let draft = Draft(text)
        let coordinator = IOSCursorInsertTextEditor(
            text: Binding(get: { draft.text }, set: { draft.text = $0 }),
            documentID: "word-separator-project", activeScreenplayElement: .constant(element),
            insertionRequest: .constant(nil), lineJumpRequest: .constant(nil),
            lineHighlightRequest: .constant(nil), anchoredTextRectRequest: .constant(nil),
            anchoredTextRectSnapshot: .constant(nil), editorFocusRequest: .constant(nil),
            editorActionRequest: .constant(nil), editorSelection: .constant(nil),
            currentCursorLine: .constant(1), lastCommittedWrite: .constant(nil),
            pendingReplacementTarget: .constant(nil), submittedReplacementTarget: .constant(nil)
        ).makeCoordinator()
        editor.text = text
        editor.selectedRange = NSRange(location: (text as NSString).length, length: 0)
        coordinator.textView = editor
        coordinator.primeParagraphElements(for: text, attributedText: editor.attributedText)
        return (editor, coordinator, draft)
    }
}
#endif
