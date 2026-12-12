import SwiftUI
import ScreenplayStudio

struct StudioWritingHeader<Settings: View>: View {
    let title: String
    let status: String
    let loading: Bool
    let projectsOpen: Bool
    let toolsOpen: Bool
    let canTalk: Bool
    let talking: Bool
    @Binding var settingsOpen: Bool
    let projects: () -> Void
    let talk: () -> Void
    let tools: () -> Void
    let close: () -> Void
    @ViewBuilder let settings: () -> Settings
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                stackedHeader
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 2) {
                        projectButton
                        projectLabel.fixedSize(horizontal: true, vertical: false)
                        Spacer(minLength: 4)
                        actions
                    }
                    stackedHeader
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(LinearGradient(colors: [ThemEditorialPalette.litSurface, ThemEditorialPalette.surface],
                                   startPoint: .topLeading, endPoint: .bottomTrailing))
    }

    private var stackedHeader: some View {
        VStack(alignment: .leading, spacing: 2) {
            projectLabel.padding(.horizontal, 6)
            HStack(spacing: 2) {
                projectButton
                Spacer(minLength: 2)
                actions
            }
        }
    }

    private var projectLabel: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(IOThemTypography.UI.editorialHeadline)
                .foregroundStyle(Color.herPaper)
                .lineLimit(2)
            HStack(spacing: 6) {
                Text(status)
                    .font(.caption)
                    .foregroundStyle(ThemEditorialPalette.placeholder)
                    .accessibilityIdentifier("studio.draft.save-status")
                if loading { ProgressView().controlSize(.mini).tint(ThemEditorialPalette.link) }
            }
        }
    }

    private var projectButton: some View {
        control("sidebar.left", projectsOpen ? "Close project drawer" : "Open project drawer",
                id: "studio.sidebar.left.toggle", selected: projectsOpen, action: projects)
    }

    @ViewBuilder private var actions: some View {
        control(talking ? "stop.fill" : "waveform", talking ? "Stop talking" : "Start talking",
                id: "studio.compact.talk", selected: talking, action: talk)
            .disabled(!canTalk && !talking)
            .opacity(canTalk || talking ? 1 : 0.55)
        control("sidebar.right", toolsOpen ? "Close Studio inspector" : "Open Studio inspector",
                id: "studio.sidebar.right.toggle", selected: toolsOpen, action: tools)
        control("gearshape", "Studio settings", id: "studio.compact.settings", selected: settingsOpen) {
            settingsOpen.toggle()
        }.popover(isPresented: $settingsOpen, arrowEdge: .top, content: settings)
        control("xmark", "Close Studio", id: "studio.compact.done", action: close)
    }

    private func control(_ symbol: String, _ name: String, id: String, selected: Bool = false,
                         action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.body.weight(.medium))
                .foregroundStyle(selected ? ThemEditorialPalette.actionInk : Color.herPaper)
                .frame(minWidth: 44, minHeight: 44)
                .background(selected ? ThemEditorialPalette.accent : Color.clear,
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name)
        .accessibilityIdentifier(id)
        .help(name)
    }
}

struct StudioPageFolio: View {
    let pages: [BackendScreenplayPaginationPage]
    let total: Int
    let cursorLine: Int
    let density: Int
    let openPages: () -> Void

    var body: some View {
        let count = max(1, total)
        let line = max(1, cursorLine)
        let fallback = pages.isEmpty ? 1 + (line - 1) / max(1, density) : 1
        let current = min(count, pages.last(where: { $0.startLine <= line })?.page ?? fallback)
        Button(action: openPages) {
            Text("Page \(current) of \(count)")
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(ThemEditorialPalette.litSurface)
                .fixedSize(horizontal: true, vertical: false)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("studio.paper.pages")
        .accessibilityHint("Opens the page list.")
    }
}
