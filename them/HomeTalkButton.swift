import SwiftUI

struct HomeTalkButton: View {
    let orb: OrbView
    let status: String?
    let canStart: Bool
    let start: () -> Void
    let end: () -> Void

    private var title: String { status == nil ? "Talk to Clementine" : "End conversation" }

    var body: some View {
        Button(action: status == nil ? start : end) {
            VStack(spacing: 12) {
                orb.accessibilityHidden(true)
                Label(title, systemImage: status == nil ? "mic.fill" : "stop.fill")
                    .font(.headline)
                    .foregroundStyle(Color.herText)
                if let status {
                    Text(status)
                        .font(.subheadline)
                        .foregroundStyle(Color.herText.opacity(0.9))
                }
            }
            .multilineTextAlignment(.center)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(status == nil && !canStart)
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text(status ?? ""))
        .accessibilityIdentifier("home.talk.button")
    }
}
