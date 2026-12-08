#if os(iOS)
import UIKit
import ScreenplayStudio

final class HollywoodScreenplayUITextView: UITextView {
    private(set) var isApplyingLiteralEdit = false

    // UIKit assigns to text for a whole-value accessibility edit without sending
    // textViewDidChange. Model renders and Studio's own commands already publish.
    override var text: String! {
        get { super.text }
        set {
            guard let coordinator = delegate as? IOSCursorInsertTextEditor.Coordinator,
                  coordinator.textView === self, !coordinator.isApplyingProgrammaticChange,
                  !isApplyingLiteralEdit else {
                super.text = newValue
                return
            }
            let parent = coordinator.parent
            guard parent.renderedModelAuthority == parent.modelAuthority,
                  parent.renderedOwner == BackendAuthClient.currentStudioAuthContext() else { return }
            super.text = newValue
            guard !parent.text.utf8.elementsEqual((super.text ?? "").utf8) else { return }
            withLiteralEdit { coordinator.textViewDidChange(self) }
        }
    }
    var onElementShortcut: ((ScreenplayEditorElement) -> Void)?
    var onCycleElement: ((Bool) -> Void)?
    var onLayoutWidthChange: ((CGFloat) -> Void)?
    private var lastReportedLayoutWidth: CGFloat = 0

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = bounds.width
        guard width > 0, abs(width - lastReportedLayoutWidth) > 0.5 else { return }
        lastReportedLayoutWidth = width
        onLayoutWidthChange?(width)
    }

    override var keyCommands: [UIKeyCommand]? {
        let elements: [(String, ScreenplayEditorElement)] = [
            ("1", .sceneHeading),
            ("2", .action),
            ("3", .character),
            ("4", .dialogue),
            ("5", .parenthetical),
            ("6", .transition),
        ]
        let shortcutCommands = elements.flatMap { input, element in
            [
                Self.makeKeyCommand(
                    input: input,
                    modifierFlags: [.command],
                    action: #selector(handleScreenplayShortcut(_:)),
                    title: element.title
                ),
                Self.makeKeyCommand(
                    input: input,
                    modifierFlags: [.control],
                    action: #selector(handleScreenplayShortcut(_:)),
                    title: element.title
                )
            ]
        }
        let cycleCommands = [
            Self.makeKeyCommand(
                input: "\t",
                modifierFlags: [],
                action: #selector(handleCycleForward),
                title: "Next screenplay element"
            ),
            Self.makeKeyCommand(
                input: "\t",
                modifierFlags: [.shift],
                action: #selector(handleCycleBackward),
                title: "Previous screenplay element"
            ),
        ]
        return shortcutCommands + cycleCommands
    }

    override func paste(_ sender: Any?) {
        guard let text = UIPasteboard.general.string, !text.isEmpty else {
            super.paste(sender)
            return
        }
        pastePlainText(text)
    }

    func pastePlainText(_ text: String) {
        withLiteralEdit { insertText(text) }
    }

    private func withLiteralEdit(_ edit: () -> Void) {
        let previous = isApplyingLiteralEdit
        isApplyingLiteralEdit = true
        defer { isApplyingLiteralEdit = previous }
        edit()
    }

    @objc
    private func handleScreenplayShortcut(_ sender: UIKeyCommand) {
        guard let input = sender.input,
              let element = Self.screenplayElementShortcut(for: input) else { return }
        onElementShortcut?(element)
    }

    @objc
    private func handleCycleForward() {
        onCycleElement?(false)
    }

    @objc
    private func handleCycleBackward() {
        onCycleElement?(true)
    }

    private static func screenplayElementShortcut(for key: String) -> ScreenplayEditorElement? {
        switch key {
        case "1": return .sceneHeading
        case "2": return .action
        case "3": return .character
        case "4": return .dialogue
        case "5": return .parenthetical
        case "6": return .transition
        default: return nil
        }
    }

    private static func makeKeyCommand(
        input: String,
        modifierFlags: UIKeyModifierFlags,
        action: Selector,
        title: String
    ) -> UIKeyCommand {
        let command = UIKeyCommand(input: input, modifierFlags: modifierFlags, action: action)
        command.discoverabilityTitle = title
        return command
    }
}
#endif
