import CoreText
import Foundation
import ScreenplayStudio

/// Shared native reading copy. Positions are PDF points, measured from the lower left.
nonisolated enum ScreenplayReadingPDF {
    private struct Row {
        let text: CTLine?
        let x: CGFloat
        let element: ScreenplayEditorElement?
        let cue: String?
        var keepsNextLine: Bool {
            element == .sceneHeading || element == .character || element == .parenthetical
        }
        static let blank = Row(text: nil, x: 0, element: nil, cue: nil)
    }

    static func render(draft: String, title: String, size: CGSize) throws -> Data {
        guard !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Error.empty }
        let font = CTFontCreateWithName("Courier" as CFString, 12, nil)
        let attributes = [NSAttributedString.Key(kCTFontAttributeName as String): font]
        let data = NSMutableData()
        var box = CGRect(origin: .zero, size: size)
        let metadata = [kCGPDFContextTitle as String: title] as CFDictionary
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let pdf = CGContext(consumer: consumer, mediaBox: &box, metadata) else { throw Error.context }
        let left: CGFloat = 108, right = size.width - 72
        let firstBaseline = size.height - 72 - CTFontGetAscent(font)
        let capacity = Int((size.height - 144) / 12)
        var pageNumber = 0

        func draw(_ line: CTLine, x: CGFloat, y: CGFloat) {
            pdf.textPosition = CGPoint(x: x, y: y)
            CTLineDraw(line, pdf)
        }

        func annotation(_ text: String) -> CTLine {
            CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        }

        func drawSection(_ rows: [Row]) {
            var start = 0
            var continuation: String?
            while start < rows.count {
                while start < rows.count && rows[start].text == nil { start += 1 }
                guard start < rows.count else { break }
                let available = capacity - (continuation == nil ? 0 : 1)
                let proposed = min(start + available, rows.count)
                var end = proposed
                func continuingCue(at firstNext: Int) -> String? {
                    guard firstNext > start, firstNext < rows.count,
                          rows[firstNext - 1].element == .dialogue,
                          rows[firstNext].element == .dialogue || rows[firstNext].element == .parenthetical,
                          let cue = rows[firstNext].cue, cue == rows[firstNext - 1].cue else { return nil }
                    return cue
                }
                if proposed < rows.count {
                    // Long speeches reserve a line for MORE and repeat their cue on the following page.
                    if continuingCue(at: proposed) != nil { end -= 1 }
                    // Carry a trailing slug, character cue or parenthetical with what follows.
                    var attached = end
                    while attached > start && (rows[attached - 1].text == nil || rows[attached - 1].keepsNextLine) {
                        attached -= 1
                    }
                    if attached > start { end = attached }
                }
                let nextCue = continuingCue(at: end)
                pageNumber += 1
                pdf.beginPDFPage(nil)
                pdf.textMatrix = .identity
                if pageNumber > 1 {
                    let folio = annotation("\(pageNumber).")
                    draw(folio, x: right - CGFloat(CTLineGetTypographicBounds(folio, nil, nil, nil)), y: size.height - 42)
                }
                var rowIndex = 0
                if let continuation {
                    let repeated = annotation(continuation + " (CONT'D)")
                    let fits = CTLineGetTypographicBounds(repeated, nil, nil, nil) <= right - 252
                    draw(fits ? repeated : annotation("(CONT'D)"), x: 252, y: firstBaseline)
                    rowIndex += 1
                }
                for row in rows[start..<end] {
                    if let line = row.text { draw(line, x: row.x, y: firstBaseline - CGFloat(rowIndex) * 12) }
                    rowIndex += 1
                }
                if nextCue != nil {
                    draw(annotation("(MORE)"), x: 252, y: firstBaseline - CGFloat(rowIndex) * 12)
                }
                pdf.endPDFPage()
                continuation = nextCue
                start = end
            }
        }

        let normal = draft.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var rows: [Row] = []
        var previous: ScreenplayEditorElement?
        var currentCue: String?
        for source in normal.components(separatedBy: "\n") {
            let text = source.trimmingCharacters(in: .whitespaces)
            if source.hasPrefix("===") && source.allSatisfy({ $0 == "=" }) {
                drawSection(rows)
                rows.removeAll(keepingCapacity: true)
                previous = nil
                currentCue = nil
                continue
            }
            guard !text.isEmpty else {
                if !rows.isEmpty { rows.append(.blank) }
                previous = nil
                currentCue = nil
                continue
            }
            let element = ScreenplayEditorElement.inferredElement(for: text, previousElement: previous)
            previous = element
            let x: CGFloat
            let maxX: CGFloat
            switch element {
            case .character:
                currentCue = text
                x = 252
                maxX = right
            case .parenthetical:
                x = 216
                maxX = min(426, right)
            case .dialogue:
                x = 180
                maxX = min(432, right)
            case .action, .sceneHeading, .transition:
                currentCue = nil
                x = left
                maxX = right
            }
            let string = NSAttributedString(string: text, attributes: attributes)
            let typesetter = CTTypesetterCreateWithAttributedString(string)
            var offset = 0
            while offset < string.length {
                let length = CTTypesetterSuggestLineBreak(typesetter, offset, Double(maxX - x))
                guard length > 0 else { throw Error.layout }
                let line = CTTypesetterCreateLine(typesetter, CFRange(location: offset, length: length))
                let origin = element == .transition ? right - CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)) : x
                rows.append(Row(text: line, x: origin, element: element, cue: currentCue))
                offset += length
            }
        }
        drawSection(rows)
        guard pageNumber > 0 else { throw Error.empty }
        pdf.closePDF()
        return data as Data
    }

    enum Error: LocalizedError {
        case empty, context, layout
        var errorDescription: String? {
            switch self {
            case .empty: "Draft is empty."
            case .context: "Could not create the screenplay PDF."
            case .layout: "The full screenplay could not be laid out for export."
            }
        }
    }
}
