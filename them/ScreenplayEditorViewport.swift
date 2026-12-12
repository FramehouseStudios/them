import Foundation

struct ScreenplayLineJumpRequest: Identifiable, Equatable {
    let id: UUID
    let line: Int
    var revealOnPaper = false
}

/// Coordinates in the original UTF-16 text, including the width of CRLF.
enum ScreenplaySourceLine {
    private static let separators = CharacterSet(charactersIn: "\r\n")

    private static func nextBreak(in text: NSString, from start: Int, to limit: Int) -> NSRange? {
        let found = text.rangeOfCharacter(from: separators, options: [], range: NSRange(location: start, length: limit - start))
        guard found.location != NSNotFound else { return nil }
        let next = NSMaxRange(found)
        if text.character(at: found.location) == 13, next < text.length, text.character(at: next) == 10 {
            return NSRange(location: found.location, length: 2)
        }
        return found
    }

    static func range(_ line: Int, in content: String) -> NSRange {
        let text = content as NSString
        var start = 0
        for _ in 1..<max(1, line) {
            guard let delimiter = nextBreak(in: text, from: start, to: text.length) else {
                return NSRange(location: text.length, length: 0)
            }
            start = NSMaxRange(delimiter)
        }
        let end = nextBreak(in: text, from: start, to: text.length)?.location ?? text.length
        return NSRange(location: start, length: end - start)
    }

    static func number(for location: Int, in content: String) -> Int {
        let text = content as NSString
        let limit = min(max(0, location), text.length)
        var line = 1
        var start = 0
        while start < limit, let delimiter = nextBreak(in: text, from: start, to: limit),
              NSMaxRange(delimiter) <= limit {
            start = NSMaxRange(delimiter)
            line += 1
        }
        return line
    }
}

#if os(iOS)
import UIKit

/// Reveals the native caret through both the editor and its paper viewport.
/// Plain text updates do not follow; existing navigation keeps its own policy.
@MainActor
enum ScreenplayEditorViewport {
    static func followEditingCaret(in textView: UITextView) {
        guard textView.isFirstResponder else { return }
        (textView as? HollywoodScreenplayUITextView)?.finishReadingPage()
        textView.scrollRangeToVisible(textView.selectedRange)
        revealCaret(in: textView)
    }

    static func focus(_ textView: UITextView) {
        textView.becomeFirstResponder()
        followEditingCaret(in: textView)
    }

    static func jump(to range: NSRange, in textView: UITextView, revealOnPaper: Bool = false) {
        textView.selectedRange = NSRange(location: range.location, length: 0)
        if let editor = textView as? HollywoodScreenplayUITextView {
            editor.revealPassageAfterLayout(at: revealOnPaper ? range.location : nil)
        }
        if revealOnPaper {
            _ = revealPassage(at: range.location, in: textView)
        } else {
            textView.scrollRangeToVisible(range)
        }
    }

    /// Read the first printed glyph in the real text container, then move the
    /// inner editor and the outer paper independently. Selection alone cannot
    /// establish what the writer sees through both clipping rectangles.
    @discardableResult
    static func revealPassage(at location: Int, in textView: UITextView) -> Bool {
        guard textView.bounds.width > 0, textView.bounds.height > 0,
              let start = textView.position(from: textView.beginningOfDocument, offset: location),
              let glyph = textView.textRange(from: start, to: textView.position(from: start, offset: 1) ?? start)
        else { return false }
        let rect = glyph.isEmpty ? textView.caretRect(for: start) : textView.firstRect(for: glyph)
        guard !rect.isEmpty, !rect.isNull, !rect.isInfinite else { return false }
        // Align the manuscript itself first. Bringing an already visible glyph into
        // view would leave the end of the previous page above the requested one.
        if let editor = textView as? HollywoodScreenplayUITextView {
            editor.reserveScrollRoomForPage(at: rect.minY)
        }
        var topAligned = false
        var ancestor: UIView? = textView
        while let view = ancestor {
            if let scroll = view as? UIScrollView, scroll.isScrollEnabled {
                let target = textView.convert(rect, to: scroll)
                let insets = scroll.adjustedContentInset
                // Extra space below a short last page extends the scroll range,
                // but it does not cover any of the paper.
                let readingInsets = (scroll as? HollywoodScreenplayUITextView)?.pageReadingInsets ?? insets
                let visible = scroll.bounds.inset(by: readingInsets)
                guard visible.height >= target.height else { return false }
                if scroll === textView || target.minY < visible.minY || target.maxY > visible.maxY {
                    let maximum = max(-insets.top, scroll.contentSize.height - scroll.bounds.height + insets.bottom)
                    let y = min(max(target.minY - insets.top, -insets.top), maximum)
                    scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: y), animated: false)
                }
                let landing = textView.convert(rect, to: scroll)
                let reader = scroll.bounds.inset(by: readingInsets)
                // UIKit may align offsets to a display pixel.
                guard reader.intersects(landing),
                      landing.minY >= reader.minY - 0.5, landing.maxY <= reader.maxY + 0.5 else { return false }
                if scroll === textView { topAligned = abs(landing.minY - reader.minY) <= 0.5 }
            }
            ancestor = view.superview
        }
        return topAligned
    }

    private static func revealCaret(in textView: UITextView) {
        textView.layoutIfNeeded()
        guard let selection = textView.selectedTextRange else { return }
        let caret = textView.caretRect(for: selection.end)
        guard !caret.isEmpty, !caret.isNull, !caret.isInfinite else { return }
        var ancestor = textView.superview
        while let view = ancestor {
            if let scroll = view as? UIScrollView, scroll.isScrollEnabled {
                let rect = textView.convert(caret, to: scroll)
                // Follow vertically without changing the writer's horizontal position.
                let target = CGRect(x: scroll.bounds.minX, y: rect.minY - 12,
                    width: scroll.bounds.width, height: rect.height + 24)
                scroll.scrollRectToVisible(target, animated: false)
            }
            ancestor = view.superview
        }
    }
}
#endif
