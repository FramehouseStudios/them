import SwiftUI
import ScreenplayStudio

struct ScreenplayStudioPageEmptyPlaceholder: View {
    let hasSelectedProject: Bool

    var body: some View {
        GeometryReader { proxy in
            let pagePadding = ScreenplayStackMetrics.pageSurfaceHorizontalPadding(for: proxy.size.width)
            let editorWidth = max(
                0,
                proxy.size.width - (pagePadding * 2)
            )
            let editorTextInset = ScreenplayStackMetrics.editorTextInsetHorizontal(
                forEditorWidth: editorWidth
            )
            let metricsContainerWidth = max(
                120,
                editorWidth - (editorTextInset * 2)
            )
            let metrics = ScreenplayStackMetrics.editor(containerWidth: metricsContainerWidth)
            let editableWidth = max(metricsContainerWidth, 120)
            let dialogueWidth = max(
                editableWidth - metrics.dialogueLeading - metrics.dialogueTrailing,
                48
            )

            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    Rectangle()
                        .fill(Color.accentColor.opacity(0.44))
                        .frame(width: 2, height: 18)
                    Text(
                        hasSelectedProject
                        ? "Start with a scene heading or the first visual beat."
                        : "Start typing, then anchor the draft once it has a title."
                    )
                    .font(IOThemTypography.Screenplay.referenceText)
                    .foregroundStyle(Color.black.opacity(0.24))
                    .lineLimit(2)
                }
                .padding(.bottom, 22)

                Text("INT. LOCATION - DAY")
                    .font(IOThemTypography.Screenplay.referenceText)
                    .foregroundStyle(Color.black.opacity(0.15))
                    .padding(.bottom, metrics.sceneHeadingSpacingAfter + 8)

                actionLine(width: max(84, editableWidth * 0.72))
                actionLine(width: max(110, editableWidth * 0.90))
                actionLine(width: max(72, editableWidth * 0.58))
                    .padding(.bottom, metrics.actionCueSpacingAfter + 16)

                Text("CHARACTER")
                    .font(IOThemTypography.Screenplay.referenceText)
                    .foregroundStyle(Color.black.opacity(0.12))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, metrics.characterLeading)
                    .padding(.trailing, metrics.characterTrailing)
                    .multilineTextAlignment(.center)
                    .padding(.bottom, 7)

                indentedLine(
                    width: max(92, dialogueWidth * 0.82),
                    leading: metrics.dialogueLeading,
                    trailing: metrics.dialogueTrailing
                )
                .padding(.bottom, 6)

                indentedLine(
                    width: max(78, dialogueWidth * 0.66),
                    leading: metrics.dialogueLeading,
                    trailing: metrics.dialogueTrailing
                )

                Spacer(minLength: 0)
            }
            .padding(
                .top,
                (proxy.size.width < 420 ? 4 : IOThemSpacing.ScreenplayPageChrome.contentTopPadding)
                + ScreenplayStackMetrics.editorTextInsetVertical
            )
            .padding(
                .leading,
                pagePadding + editorTextInset
            )
            .padding(
                .trailing,
                pagePadding + editorTextInset
            )
            .padding(.bottom, IOThemSpacing.ScreenplayPageChrome.contentBottomPadding)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .allowsHitTesting(false)
        }
    }

    private func actionLine(width: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: 3, style: .continuous)
            .fill(Color.black.opacity(0.08))
            .frame(width: width, height: 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, 9)
    }

    private func indentedLine(width: CGFloat, leading: CGFloat, trailing: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: 3, style: .continuous)
            .fill(Color.black.opacity(0.08))
            .frame(width: width, height: 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, leading)
            .padding(.trailing, trailing)
    }
}

struct ScreenplayStudioElementModeBar: View {
    let activeElement: ScreenplayEditorElement
    let onSelect: (ScreenplayEditorElement) -> Void

    var body: some View {
        ScrollViewReader { reader in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) {
                    ForEach(ScreenplayEditorElement.allCases) { element in
                        let selected = activeElement == element
                        Button { onSelect(element) } label: {
                            Text(buttonLabel(element))
                                .font(.subheadline.weight(selected ? .semibold : .regular))
                                .foregroundStyle(ThemEditorialPalette.surface)
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.horizontal, 7)
                                .frame(minWidth: 44, minHeight: 44)
                                .overlay(alignment: .bottom) {
                                    if selected {
                                        Capsule().fill(ThemEditorialPalette.litSurface).frame(height: 2)
                                    }
                                }
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .id(element)
                        .accessibilityLabel(element.title)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .accessibilityIdentifier("studio.format." + element.rawValue)
                        .help(element.hint)
                    }
                }.padding(.horizontal, 6)
            }
            .onChange(of: activeElement) { _, value in reader.scrollTo(value, anchor: .center) }
        }
        .background(Color.herPaper, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func buttonLabel(_ element: ScreenplayEditorElement) -> String {
        switch element {
        case .sceneHeading:
            return "Scene"
        case .action:
            return "Action"
        case .character:
            return "Character"
        case .dialogue:
            return "Dialogue"
        case .parenthetical:
            return "( )"
        case .transition:
            return "→"
        }
    }
}
