import Foundation
import ScreenplayStudio
#if os(macOS)
import AppKit
import UniformTypeIdentifiers
#endif

#if os(macOS)
enum ScreenplayLocalExportError: LocalizedError {
    case emptyDraft
    case unsupportedFormat(String)
    case failedToCreatePDFContext
    case failedToCreatePDFConsumer

    var errorDescription: String? {
        switch self {
        case .emptyDraft:
            return "Draft is empty."
        case .unsupportedFormat(let format):
            return "Local export does not support \(format)."
        case .failedToCreatePDFContext:
            return "Could not create the PDF export."
        case .failedToCreatePDFConsumer:
            return "Could not prepare the PDF file data."
        }
    }
}

enum ScreenplayLocalExport {
    static func makeArtifact(
        draft: String,
        title: String,
        format rawFormat: String
    ) throws -> BackendScreenplayExportArtifact {
        let cleanDraft = draft.replacingOccurrences(of: "\r\n", with: "\n")
        let trimmedDraft = cleanDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedDraft.isEmpty else {
            throw ScreenplayLocalExportError.emptyDraft
        }

        let format = rawFormat.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let baseName = ScreenplayStudioExportSupport.sanitizedBaseFilename(from: title)

        switch format {
        case "fountain", "txt":
            let filename = "\(baseName).fountain"
            let data = Data((trimmedDraft + "\n").utf8)
            return BackendScreenplayExportArtifact(
                format: format,
                filename: filename,
                contentType: "text/plain; charset=utf-8",
                data: data
            )
        case "md", "markdown":
            let filename = "\(baseName).md"
            let markdown = markdownDocument(for: cleanDraft)
            return BackendScreenplayExportArtifact(
                format: "md",
                filename: filename,
                contentType: "text/markdown; charset=utf-8",
                data: Data(markdown.utf8)
            )
        case "fdx":
            let filename = "\(baseName).fdx"
            let xml = finalDraftXML(for: cleanDraft)
            return BackendScreenplayExportArtifact(
                format: format,
                filename: filename,
                contentType: "application/vnd.final-draft",
                data: Data(xml.utf8)
            )
        case "pdf":
            return try ScreenplayPrintService.readingCopy(draft: cleanDraft, title: title)
        default:
            throw ScreenplayLocalExportError.unsupportedFormat(format)
        }
    }

    static func allowedContentType(for artifact: BackendScreenplayExportArtifact) -> UTType {
        switch artifact.format.lowercased() {
        case "pdf":
            return .pdf
        case "fdx":
            return UTType(filenameExtension: "fdx") ?? .xml
        case "fountain", "txt":
            return UTType(filenameExtension: "fountain") ?? .plainText
        case "md", "markdown":
            return UTType(filenameExtension: "md") ?? .plainText
        default:
            return .data
        }
    }

    private static func finalDraftXML(for draft: String) -> String {
        let lines = draft.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: .newlines)
        let inferred = ScreenplayEditorElement.inferredSequence(for: draft)
        var paragraphs: [String] = []
        var previousType: String?
        var inDualBlock = false
        var startsNewPage = false

        for (index, rawLine) in lines.enumerated() {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                previousType = nil
                inDualBlock = false
                continue
            }
            if rawLine.hasPrefix("==="), rawLine.allSatisfy({ $0 == "=" }) {
                startsNewPage = !paragraphs.isEmpty
                previousType = nil
                inDualBlock = false
                continue
            }
            let element = inferred.indices.contains(index) ? inferred[index] : nil
            let type = finalDraftParagraphType(for: trimmed, element: element, previousType: previousType)
            // Fountain marks the second speaker of a dual-dialogue pair with a
            // trailing caret. Final Draft carries that as an attribute on the
            // cue and on every paragraph of its dialogue block, so strip the
            // caret from the text and flag the block instead.
            var text = rawLine
            if type == "Character" {
                inDualBlock = ScreenplayEditorElement.isDualDialogueCue(trimmed)
                if inDualBlock {
                    text = ScreenplayEditorElement.characterCueName(rawLine)
                }
            } else if type != "Parenthetical" && type != "Dialogue" {
                inDualBlock = false
            }
            var attributes = inDualBlock ? " DualDialogue=\"Yes\"" : ""
            if startsNewPage {
                attributes += " StartsNewPage=\"Yes\""
                startsNewPage = false
            }
            paragraphs.append("    <Paragraph Type=\"\(type)\"\(attributes)><Text>\(escapeXML(text))</Text></Paragraph>")
            previousType = type
        }

        let body = paragraphs.joined(separator: "\n")
        return "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"no\" ?>\n<FinalDraft DocumentType=\"Script\" Template=\"No\" Version=\"1\">\n  <Content>\n\(body)\n  </Content>\n</FinalDraft>\n"
    }

    private static func markdownDocument(for draft: String) -> String {
        let normalizedDraft = draft.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalizedDraft.components(separatedBy: .newlines)
        let inferred = ScreenplayEditorElement.inferredSequence(for: normalizedDraft)
        var output: [String] = []
        var previousType: String?

        for (index, rawLine) in lines.enumerated() {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                if !output.isEmpty, output.last != "" {
                    output.append("")
                }
                previousType = nil
                continue
            }

            let element = inferred.indices.contains(index) ? inferred[index] : nil
            let type = finalDraftParagraphType(for: trimmed, element: element, previousType: previousType)
            switch type {
            case "Scene Heading":
                output.append("## \(trimmed)")
            case "Character":
                output.append("**\(trimmed)**")
            case "Parenthetical":
                output.append("*\(trimmed)*")
            case "Transition":
                output.append("> \(trimmed)")
            default:
                output.append(trimmed)
            }
            previousType = type
        }

        let collapsed = output
            .joined(separator: "\n")
            .replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .newlines)
        return collapsed + "\n"
    }

    private static func finalDraftParagraphType(
        for trimmed: String,
        element: ScreenplayEditorElement?,
        previousType: String?
    ) -> String {
        if let element {
            switch element {
            case .sceneHeading: return "Scene Heading"
            case .action: return "Action"
            case .character: return "Character"
            case .dialogue: return "Dialogue"
            case .parenthetical: return "Parenthetical"
            case .transition: return "Transition"
            }
        }
        if previousType == "Character" || previousType == "Parenthetical" || previousType == "Dialogue" {
            return "Dialogue"
        }
        if ScreenplayEditorElement.looksLikeSceneHeadingStart(trimmed) {
            return "Scene Heading"
        }
        if ScreenplayEditorElement.looksLikeTransition(trimmed) {
            return "Transition"
        }
        if trimmed.hasPrefix("(") && trimmed.hasSuffix(")") {
            return "Parenthetical"
        }
        if ScreenplayEditorElement.looksLikeCharacterCue(trimmed) {
            return "Character"
        }
        return "Action"
    }

    private static func escapeXML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }
}
#endif
