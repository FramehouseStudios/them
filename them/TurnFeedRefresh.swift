import Foundation

/// History and memories listen to the same events but own independent fetches.
@MainActor
final class TurnFeedRefresh {
    private var observer: NSObjectProtocol?
    private var isLoading = false
    private var lastLoadedAt: Date?

    func observe(_ receive: @escaping @MainActor (BackendTurnCommittedEvent) -> Void) {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = NotificationCenter.default.addObserver(
            forName: .themTurnCommitted, object: nil, queue: .main
        ) { note in
            guard let event = BackendTurnCommittedEvent(notification: note) else { return }
            Task { @MainActor in receive(event) }
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    func begin(force: Bool, isDeltaFetch: Bool, now: Date = Date()) -> Bool {
        guard !isLoading else { return false }
        if !force, !isDeltaFetch, let lastLoadedAt, now.timeIntervalSince(lastLoadedAt) < 1 {
            return false
        }
        isLoading = true
        return true
    }

    func finish(now: Date = Date()) {
        isLoading = false
        lastLoadedAt = now
    }
}
