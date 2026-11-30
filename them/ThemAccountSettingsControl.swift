import SwiftUI

struct ThemAccountSettingsControl: View {
    @Binding var isPresented: Bool
    let viewport: CGSize
    let studioNeedsSignIn: Bool
    let onOpen: () -> Void
    let onSessionChanged: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .trailing, spacing: 2) {
            Button(action: presentAccount) {
                Label("Settings", systemImage: "gearshape")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 14)
                    .frame(minHeight: 44)
                    .background(.regularMaterial, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("home.open-account")
            .accessibilityHint("Opens account settings and sign-in.")
            .onHover { inside in
                if inside { presentAccount() }
            }
            .popover(isPresented: $isPresented, attachmentAnchor: .rect(.bounds), arrowEdge: .top) {
                ProfileAccountScreen(onSessionChanged: onSessionChanged, popoverViewport: viewport)
                    .presentationCompactAdaptation(.popover)
                    .accessibilityAction(.escape) { isPresented = false }
                    .onDisappear(perform: onDismiss)
            }

            if studioNeedsSignIn && !isPresented {
                Text("Sign in here to open Studio")
                    .font(.footnote.weight(.medium))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(.regularMaterial, in: Capsule())
            }
        }
    }

    private func presentAccount() {
        guard !isPresented else { return }
        onOpen()
        isPresented = true
    }
}
