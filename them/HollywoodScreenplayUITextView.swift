#if os(iOS)
import UIKit
import ScreenplayStudio

// UIKit can deliver the same hardware paste key more than once before key-up.
struct ScreenplayPasteKeyCycle {
    private var heldKeys = Set<UIKeyboardHIDUsage>()
    private var handledAction = false

    mutating func begin(keyCode: UIKeyboardHIDUsage) -> Bool {
        guard heldKeys.insert(keyCode).inserted else { return false }
        handledAction = false
        return true
    }

    // Preserve UIKit's native paste permission flow. The responder can receive a
    // second paste action before V-up even when only one key-down was forwarded.
    mutating func acceptPasteAction() -> Bool {
        guard !heldKeys.isEmpty else { return true }
        guard !handledAction else { return false }
        handledAction = true
        return true
    }

    mutating func end(keyCode: UIKeyboardHIDUsage) {
        heldKeys.remove(keyCode)
    }

    mutating func reset() {
        heldKeys.removeAll()
    }
}

final class HollywoodScreenplayUITextView: UITextView {
    static let ink = UIColor(red: 0.13, green: 0.12, blue: 0.11, alpha: 1)

    static func scriptFont(in traits: UITraitCollection) -> UIFont {
        let size = IOThemTypography.Screenplay.baseFontSize
        let courier = UIFont(name: "Courier", size: size) ?? .monospacedSystemFont(ofSize: size, weight: .regular)
        return UIFontMetrics(forTextStyle: .body).scaledFont(for: courier, compatibleWith: traits)
    }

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

    // A cold project open can deliver the navigation request before UIKit has
    // attached this view or measured the paper. Finish it on the next layout.
    private var pendingPassageLocation: Int?
    private var passageRevealScheduled = false

    // A short last page still needs to be able to start at the top of the reader.
    // Add scroll room below the document only while navigating to that page.
    private var pageScrollRoom: CGFloat = 0

    var pageReadingInsets: UIEdgeInsets {
        var insets = adjustedContentInset
        insets.bottom -= pageScrollRoom
        return insets
    }

    func reserveScrollRoomForPage(at glyphY: CGFloat) {
        let insets = pageReadingInsets
        let naturalBottomOffset = contentSize.height - bounds.height + insets.bottom
        let needed = max(0, glyphY - insets.top - naturalBottomOffset)
        adjustPageScrollRoom(to: needed)
    }

    private func adjustPageScrollRoom(to room: CGFloat) {
        let change = room - pageScrollRoom
        guard abs(change) > 0.25 else { return }
        pageScrollRoom = room
        contentInset.bottom += change
    }

    func finishReadingPage() {
        pendingPassageLocation = nil
        adjustPageScrollRoom(to: 0)
    }

    func revealPassageAfterLayout(at location: Int?) {
        guard let location else { finishReadingPage(); return }
        pendingPassageLocation = location
        schedulePassageReveal()
    }

    private func schedulePassageReveal() {
        guard pendingPassageLocation != nil, window != nil, bounds.width > 0,
              bounds.height > 0, !passageRevealScheduled else { return }
        passageRevealScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            defer { self.passageRevealScheduled = false }
            guard let location = self.pendingPassageLocation, let window = self.window else { return }
            window.layoutIfNeeded()
            guard self.selectedRange == NSRange(location: location, length: 0) else {
                self.finishReadingPage()
                return
            }
            if ScreenplayEditorViewport.revealPassage(at: location, in: self) {
                self.pendingPassageLocation = nil
            }
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            pasteKeyCycle.reset()
            finishReadingPage()
        }
        schedulePassageReveal()
    }

    private var lastContentSizeCategory: UIContentSizeCategory?

    override func layoutSubviews() {
        super.layoutSubviews()
        defer { schedulePassageReveal() }
        let width = bounds.width
        let category = traitCollection.preferredContentSizeCategory
        guard width > 0, let onLayoutWidthChange,
              abs(width - lastReportedLayoutWidth) > 0.5 || category != lastContentSizeCategory else { return }
        lastContentSizeCategory = category
        lastReportedLayoutWidth = width
        onLayoutWidthChange(width)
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

    private var pasteKeyCycle = ScreenplayPasteKeyCycle()

    private func forwardNewPresses(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let accepted = presses.filter { press in
            guard let key = press.key, key.charactersIgnoringModifiers.lowercased() == "v",
                  key.modifierFlags.intersection([.command, .shift, .alternate, .control]) == .command
            else { return true }
            return pasteKeyCycle.begin(keyCode: key.keyCode)
        }
        if !accepted.isEmpty { super.pressesBegan(accepted, with: event) }
    }

    private func finishPasteKeys(in presses: Set<UIPress>) {
        for press in presses {
            if let key = press.key { pasteKeyCycle.end(keyCode: key.keyCode) }
        }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        finishPasteKeys(in: presses)
        super.pressesCancelled(presses, with: event)
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { pasteKeyCycle.reset() }
        return resigned
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        forwardNewPresses(presses, with: event)
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        finishPasteKeys(in: presses)
        super.pressesEnded(presses, with: event)
    }

    override func paste(_ sender: Any?) {
        guard pasteKeyCycle.acceptPasteAction() else { return }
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
