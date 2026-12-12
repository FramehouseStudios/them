import XCTest
import SwiftUI
@testable import them
#if os(iOS)
import UIKit

@MainActor
final class ScreenplayEditorViewportIntegrationTests: XCTestCase {
    private final class EditingTextView: UITextView {
        var editing = true
        override var isFirstResponder: Bool { editing }
    }

    func testManualTypingRevealsCaretThroughTheOuterPaperScrollViewport() async {
        let (scroll, textView, coordinator) = fixture()
        let initialCaret = textView.convert(textView.caretRect(for: textView.selectedTextRange!.end), to: scroll)
        XCTAssertFalse(scroll.bounds.contains(initialCaret), "The fixture must begin with a genuinely clipped caret.")

        typeIntoNativeEditor(textView, coordinator: coordinator)
        scroll.layoutIfNeeded()

        let visibleCaret = textView.convert(textView.caretRect(for: textView.selectedTextRange!.end), to: scroll)
        XCTAssertTrue(scroll.bounds.contains(visibleCaret),
            "Manual typing left the actual UIKit caret outside the paper viewport: caret=\(visibleCaret), viewport=\(scroll.bounds).")
        XCTAssertGreaterThan(scroll.contentOffset.y, 0)
    }

    func testLateUnchangedTextNotificationDoesNotPullPaperBackToTheCaret() async {
        let (scroll, textView, coordinator) = fixture()
        typeIntoNativeEditor(textView, coordinator: coordinator)
        XCTAssertGreaterThan(scroll.contentOffset.y, 0)

        // The writer scrolls away after the same edit reached the binding.
        scroll.setContentOffset(.zero, animated: false)
        let selection = textView.selectedRange
        let caret = textView.caretRect(for: textView.selectedTextRange!.end)
        XCTAssertFalse(scroll.bounds.contains(textView.convert(caret, to: scroll)))
        coordinator.textViewDidChange(textView)

        XCTAssertEqual(scroll.contentOffset, .zero)
        XCTAssertEqual(textView.selectedRange, selection)
        XCTAssertEqual(coordinator.parent.text, "The page keeps this line. Again.")
    }

    func testProgrammaticTextChangesDoNotStealTheWritersPaperScrollPosition() async {
        let (scroll, textView, coordinator) = fixture()
        coordinator.isApplyingProgrammaticChange = true
        coordinator.textViewDidChange(textView)
        XCTAssertEqual(scroll.contentOffset, .zero)
        XCTAssertEqual(textView.text, "The page keeps this line.")
    }

    func testInactiveEditorDoesNotForcePaperFollowing() async {
        let (scroll, textView, coordinator) = fixture()
        textView.editing = false
        coordinator.textViewDidChange(textView)
        XCTAssertEqual(scroll.contentOffset, .zero)
    }

    func testManualReturnRevealsItsNewLineWithoutChangingTheWords() async {
        let (scroll, textView, coordinator) = fixture()
        XCTAssertFalse(coordinator.textView(textView,
            shouldChangeTextIn: textView.selectedRange, replacementText: "\n"))
        XCTAssertTrue(scroll.bounds.contains(
            textView.convert(textView.caretRect(for: textView.selectedTextRange!.end), to: scroll)))
        XCTAssertEqual(textView.text, "The page keeps this line.\n")
    }

    func testAlreadyVisibleCaretDoesNotMoveThePaper() async {
        let (scroll, textView, coordinator) = fixture()
        textView.frame.origin.y = 20
        let selection = textView.selectedRange
        coordinator.textViewDidChange(textView)
        XCTAssertEqual(scroll.contentOffset, .zero)
        XCTAssertEqual(textView.selectedRange, selection)
    }

    func testFollowingDoesNotChangeHorizontalPaperPosition() async {
        let (scroll, textView, coordinator) = fixture()
        scroll.contentSize.width = 800
        scroll.contentOffset.x = 120
        typeIntoNativeEditor(textView, coordinator: coordinator)
        XCTAssertEqual(scroll.contentOffset.x, 120)
        XCTAssertTrue(scroll.bounds.contains(
            textView.convert(textView.caretRect(for: textView.selectedTextRange!.end), to: scroll)))
    }

    func testTypingRevealsCaretThroughNestedScrollViewports() async {
        let (inner, textView, coordinator) = fixture()
        let outer = UIScrollView(frame: CGRect(x: 0, y: 0, width: 375, height: 180))
        outer.contentInsetAdjustmentBehavior = .never
        outer.contentSize = CGSize(width: 375, height: 1_500)
        inner.frame.origin.y = 400
        outer.addSubview(inner)
        typeIntoNativeEditor(textView, coordinator: coordinator)
        let caret = textView.caretRect(for: textView.selectedTextRange!.end)
        XCTAssertTrue(inner.bounds.contains(textView.convert(caret, to: inner)))
        XCTAssertTrue(outer.bounds.contains(textView.convert(caret, to: outer)))
        XCTAssertGreaterThan(inner.contentOffset.y, 0)
        XCTAssertGreaterThan(outer.contentOffset.y, 0)
    }

    func testExplicitPassageJumpRevealsTheActualGlyphInBothReaderViewports() throws {
        let (paper, textView, coordinator) = fixture()
        textView.editing = false
        let text = (1...115).map { "Action on line \($0)." }.joined(separator: "\n")
        textView.text = text
        textView.selectedRange = NSRange(location: 0, length: 0)
        textView.layoutIfNeeded()
        let range = (text as NSString).range(of: "Action on line 93.")
        let start = try XCTUnwrap(textView.position(from: textView.beginningOfDocument, offset: range.location))
        let end = try XCTUnwrap(textView.position(from: start, offset: 1))
        let glyph = try XCTUnwrap(textView.textRange(from: start, to: end))
        func visible() -> Bool {
            let rect = textView.firstRect(for: glyph)
            return !rect.isEmpty && textView.bounds.contains(rect) && paper.bounds.contains(textView.convert(rect, to: paper))
        }
        XCTAssertFalse(visible())
        coordinator.applyLineJump(.init(id: UUID(), line: 93, revealOnPaper: true))
        XCTAssertTrue(visible(), "The first glyph must be on the visible paper before interaction.")
        XCTAssertEqual(textView.text, text)
        XCTAssertFalse(textView.isFirstResponder)
    }

    func testExistingLineJumpDoesNotTakeFocusOrHijackOuterPaperPosition() async {
        let (scroll, textView, coordinator) = fixture()
        textView.editing = false
        coordinator.applyLineJump(.init(id: UUID(), line: 1))
        XCTAssertEqual(textView.selectedRange, NSRange(location: 0, length: 0))
        XCTAssertFalse(textView.isFirstResponder)
        XCTAssertEqual(scroll.contentOffset, .zero)
        XCTAssertEqual(textView.text, "The page keeps this line.")
    }

    func testGeneratedInsertionDoesNotStealPaperWhileTheEditorRemainsFocused() async {
        let (scroll, textView, coordinator) = fixture()
        coordinator.applyInsertion(.init(text: "She watches the doorway."))
        await Task.yield()
        XCTAssertTrue(textView.isFirstResponder)
        XCTAssertEqual(scroll.contentOffset, .zero)
        XCTAssertTrue(textView.text.hasPrefix("The page keeps this line."))
        XCTAssertTrue(textView.text.contains("She watches the doorway."))
        XCTAssertEqual(coordinator.lastAppliedInsertionID != nil, true)
    }

    func testFocusRequestRevealsAnAlreadyEditingCaretWithoutChangingSelection() async {
        let (scroll, textView, coordinator) = fixture()
        let selection = textView.selectedRange
        coordinator.applyEditorFocus(.init(id: UUID()))
        XCTAssertEqual(textView.selectedRange, selection)
        XCTAssertTrue(scroll.bounds.contains(
            textView.convert(textView.caretRect(for: textView.selectedTextRange!.end), to: scroll)))
        XCTAssertEqual(textView.text, "The page keeps this line.")
    }

    private func typeIntoNativeEditor(
        _ textView: UITextView, coordinator: IOSCursorInsertTextEditor.Coordinator,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        // This detached text view has no delegate. Deliver the callback after UIKit edits its buffer.
        textView.insertText(" Again.")
        coordinator.textViewDidChange(textView)
        XCTAssertEqual(textView.text, "The page keeps this line. Again.", file: file, line: line)
        XCTAssertEqual(coordinator.parent.text, textView.text, file: file, line: line)
    }

    private func fixture() -> (UIScrollView, EditingTextView, IOSCursorInsertTextEditor.Coordinator) {
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 375, height: 200))
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.contentSize = CGSize(width: 375, height: 1_000)
        let textView = EditingTextView(frame: CGRect(x: 28, y: 320, width: 319, height: 660))
        textView.font = .preferredFont(forTextStyle: .body)
        textView.text = "The page keeps this line."
        textView.selectedRange = NSRange(location: (textView.text as NSString).length, length: 0)
        scroll.addSubview(textView)
        textView.layoutIfNeeded()
        var draft = textView.text ?? ""
        let coordinator = IOSCursorInsertTextEditor(
            text: Binding(get: { draft }, set: { draft = $0 }), activeScreenplayElement: .constant(.action),
            insertionRequest: .constant(nil), lineJumpRequest: .constant(nil),
            lineHighlightRequest: .constant(nil), anchoredTextRectRequest: .constant(nil),
            anchoredTextRectSnapshot: .constant(nil), editorFocusRequest: .constant(nil),
            editorActionRequest: .constant(nil), editorSelection: .constant(nil),
            currentCursorLine: .constant(1), lastCommittedWrite: .constant(nil),
            pendingReplacementTarget: .constant(nil), submittedReplacementTarget: .constant(nil)
        ).makeCoordinator()
        coordinator.textView = textView
        coordinator.primeParagraphElements(for: textView.text, attributedText: textView.attributedText)
        return (scroll, textView, coordinator)
    }
}
#endif
