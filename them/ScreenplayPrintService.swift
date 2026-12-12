import Foundation
import ScreenplayStudio
import CoreText
import PDFKit
#if canImport(UIKit)
import UIKit
#endif
#if os(macOS)
import AppKit
#endif

#if canImport(AVFoundation)
import AVFoundation

/// Retained speech synthesizer for spoken print confirmations. A throwaway
/// `AVSpeechSynthesizer()` created inline can be deallocated before it speaks,
/// so the "say cancel" warning would silently never play.
@MainActor
enum ScreenplayPrintSpeech {
    static let synthesizer = AVSpeechSynthesizer()

    static func say(_ text: String, rate: Float? = nil) {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: "en-US")
        if let rate { utterance.rate = rate }
        synthesizer.speak(utterance)
    }
}
#endif

// MARK: - Print feature flag
enum ScreenplayPrintFeature {
    static let disabledKey = "io.them.printDisabled"   // hard off, every build
    static let enabledKey  = "io.them.printEnabled"    // Release opt-in
    static var isEnabled: Bool {
        if UserDefaults.standard.bool(forKey: disabledKey) { return false }
        #if DEBUG
        return true
        #else
        return UserDefaults.standard.bool(forKey: enabledKey)
        #endif
    }
}

// MARK: - Paper
enum ScreenplayPrintPaper: String, CaseIterable {
    case system = "system" // auto by region
    case letter = "letter"
    case a4 = "a4"

    var displayName: String {
        switch self {
        case .system: return "Automatic (Letter / A4 by region)"
        case .letter: return "US Letter (8.5 × 11\")"
        case .a4: return "A4 (210 × 297 mm)"
        }
    }

    static var regionDefault: ScreenplayPrintPaper {
        // US, CA, MX, PH, CL, CO, VE use Letter per industry; rest A4
        let region = Locale.current.region?.identifier ?? Locale.current.identifier
        let letterRegions: Set<String> = ["US","CA","MX","PH","CL","CO","VE","US_OUTLYING","PR","GU"]
        if letterRegions.contains(region.uppercased()) || Locale.current.identifier.contains("en_US") {
            return .letter
        }
        return .a4
    }
}

// MARK: - Printer persistence
enum ScreenplayPrintMemory {
    private static let printerURLKey = "io.them.print.rememberedPrinterURL"
    private static let printerNameKey = "io.them.print.rememberedPrinterName"
    private static let paperKey = "io.them.print.paperOverride"

    static var rememberedPrinterURL: URL? {
        get {
            guard let s = UserDefaults.standard.string(forKey: printerURLKey), let u = URL(string: s) else { return nil }
            return u
        }
        set {
            UserDefaults.standard.set(newValue?.absoluteString, forKey: printerURLKey)
        }
    }
    static var rememberedPrinterName: String? {
        get { UserDefaults.standard.string(forKey: printerNameKey) }
        set { UserDefaults.standard.set(newValue, forKey: printerNameKey) }
    }
    static var paperOverride: ScreenplayPrintPaper {
        get {
            guard let raw = UserDefaults.standard.string(forKey: paperKey),
                  let v = ScreenplayPrintPaper(rawValue: raw) else { return .system }
            return v
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: paperKey) }
    }
    static var effectivePaper: ScreenplayPrintPaper {
        paperOverride == .system ? ScreenplayPrintPaper.regionDefault : paperOverride
    }
    static func forgetPrinter() {
        rememberedPrinterURL = nil
        rememberedPrinterName = nil
    }
}

// MARK: - PDF generation (shared)
enum ScreenplayPrintService {
    static func makePDF(draft: String, title: String) throws -> Data {
        let size = ScreenplayPrintMemory.effectivePaper == .a4
            ? CGSize(width: 595, height: 842) : CGSize(width: 612, height: 792)
        return try ScreenplayReadingPDF.render(draft: draft, title: title, size: size)
    }

    nonisolated static func readingCopy(draft: String, title: String) throws -> BackendScreenplayExportArtifact {
        let data = try ScreenplayReadingPDF.render(draft: draft, title: title, size: CGSize(width: 612, height: 792))
        return BackendScreenplayExportArtifact(
            format: "pdf", filename: ScreenplayStudioExportSupport.sanitizedBaseFilename(from: title) + ".pdf",
            contentType: "application/pdf", data: data
        )
    }

    /// Real page count of a rendered PDF; nil if the data isn't a readable PDF.
    static func pageCount(of pdf: Data) -> Int? {
        guard let document = PDFDocument(data: pdf), document.pageCount > 0 else { return nil }
        return document.pageCount
    }

    static func pageCountEstimate(for draft: String) -> Int {
        // Industry: 1 page ≈ 55 lines at Courier 12 with 1" margins — matches CTFramesetter contentRect; orphan guard keeps real pages honest.
        let lines = draft.components(separatedBy: .newlines).count
        return max(1, Int(ceil(Double(lines) / 55.0)))
    }
    /// Keep header pagination stable: "1." top-right per Final Draft, not centered.
    static func titlePageLines(for title: String) -> [String] {
        return [title.uppercased(), "written by", "io.them — Clementine"]
    }

    enum PrintError: LocalizedError {
        case emptyDraft
        case noDraft
        var errorDescription: String? {
            switch self {
            case .emptyDraft: return "Draft is empty."
            case .noDraft: return "No current draft to print."
            }
        }
    }
}

// MARK: - UIKit printing (iOS)
#if canImport(UIKit)
enum ScreenplayPrintUI {
    @MainActor
    static func printSilently(pdfData: Data, jobName: String, printerURL: URL) async -> Bool {
        let printer = UIPrinter(url: printerURL)
        let info = UIPrintInfo(dictionary: nil)
        info.jobName = jobName
        info.outputType = .general
        let paper = ScreenplayPrintMemory.effectivePaper
        switch paper {
        case .a4: info.orientation = .portrait
        default: info.orientation = .portrait
        }
        let controller = UIPrintInteractionController.shared
        controller.printInfo = info
        controller.showsNumberOfCopies = false
        controller.printingItem = pdfData
        // Contact printer to verify contact before claiming success
        return await withCheckedContinuation { cont in
            printer.contactPrinter { ok in
                guard ok else { cont.resume(returning: false); return }
                controller.print(to: printer) { _, completed, _ in
                    cont.resume(returning: completed)
                }
            }
        }
    }

    @MainActor
    static func pickPrinter(from viewController: UIViewController? = nil) async -> (URL, String)? {
        let picker = UIPrinterPickerController(initiallySelectedPrinter: nil)
        let ok: Bool
        if let vc = viewController {
            ok = await withCheckedContinuation { cont in
                picker.present(from: CGRect(x: vc.view.bounds.midX, y: vc.view.bounds.midY, width: 1, height: 1), in: vc.view, animated: true) { c, completed, _ in
                    cont.resume(returning: completed && c.selectedPrinter != nil)
                }
            }
        } else if let window = presentationWindow() {
            ok = await withCheckedContinuation { cont in
                picker.present(from: CGRect(x: window.bounds.midX, y: window.bounds.midY, width: 1, height: 1), in: window, animated: true) { c, completed, _ in
                    cont.resume(returning: completed && c.selectedPrinter != nil)
                }
            }
        } else {
            return nil
        }
        guard ok, let printer = picker.selectedPrinter else { return nil }
        ScreenplayPrintMemory.rememberedPrinterURL = printer.url
        ScreenplayPrintMemory.rememberedPrinterName = printer.displayName
        return (printer.url, printer.displayName)
    }

    /// Key window of the foreground-active scene, falling back to any window.
    @MainActor
    private static func presentationWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let ordered = scenes.filter { $0.activationState == .foregroundActive }
            + scenes.filter { $0.activationState != .foregroundActive }
        let windows = ordered.flatMap(\.windows)
        return windows.first(where: \.isKeyWindow) ?? windows.first
    }
}
#endif

// MARK: - Draft gate + draft source (shared by Studio voice and the Siri intent)
enum ScreenplayDraftGate {
    static func hasFormatErrors(draft: String) -> Bool {
        let t = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return true }
        // Final Draft parity — block prints that would be rejected in prod: orphan parenthetical/dialogue, slug without INT/EXT, empty character cue.
        let lines = t.components(separatedBy: .newlines)
        let els = ScreenplayEditorElement.inferredSequence(for: t)
        for (i, el) in els.enumerated() {
            let line = lines.indices.contains(i) ? lines[i].trimmingCharacters(in: .whitespacesAndNewlines) : ""
            if el == .character && line.isEmpty { return true }
            if el == .sceneHeading && !(line.hasPrefix("INT") || line.hasPrefix("EXT") || line.hasPrefix("INT./EXT") || line.hasPrefix("I/E")) { return true }
            if el == .parenthetical || el == .dialogue {
                // Orphan: a dialogue/parenthetical block whose contiguous run does not start
                // right after a character cue. Walk back over the whole block (a speech may
                // be any number of lines) rather than a fixed window.
                var back = i - 1
                while back >= 0, els.indices.contains(back), els[back] == .dialogue || els[back] == .parenthetical {
                    back -= 1
                }
                let hasCue = back >= 0 && els.indices.contains(back) && els[back] == .character
                if !hasCue && !line.contains("(CONT'D)") && line != "(MORE)" { return true }
            }
        }
        return false
    }
    static func firstErrorReason(draft: String) -> String? {
        if hasFormatErrors(draft: draft) {
            if draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Draft is empty." }
            return "Format check failed — fix orphan dialogue/parenthetical and scene headings (INT./EXT.) before final print."
        }
        return nil
    }
}

// MARK: - Shared draft store (single source; avoids ScreenplayStudioScreen coupling)
enum ScreenplayDraftStore {
    /// The live draft bridge is the single source of truth. It restores the persisted,
    /// owner-scoped draft itself, so there is no separate UserDefaults fallback here.
    static func sharedCurrentDraftText() -> String? {
        let live = ScreenplayLiveDraftBridge.shared.draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        return live.isEmpty ? nil : live
    }
    /// Title of the Studio project the draft is bound to, when there is one.
    static func sharedCurrentTitle() -> String? {
        let title = ScreenplayLiveDraftBridge.shared.projectBinding.projectTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? nil : title
    }
}
