import Combine
import Foundation

/// Owns the single voice invocation, including task cleanup after early returns.
@MainActor
final class StudioVoiceTaskScope: ObservableObject {
    @Published private(set) var task: Task<Void, Never>?
    private var activeID: UUID?
    // Audio can finish after its network task returns, until Stop or another invocation.
    private var playbackOwnerID: UUID?

    enum DeliveryPhase { case request, playback }

    func permitsDelivery(_ id: UUID, phase: DeliveryPhase, ownerIsCurrent: Bool,
                         projectIsCurrent: Bool, retireStaleProject: () -> Void = {}) -> Bool {
        let hasInvocation = (phase == .playback ? playbackOwnerID : activeID) == id
        guard hasInvocation, ownerIsCurrent else { return false }
        guard projectIsCurrent else {
            retireStaleProject()
            return false
        }
        return true
    }

    @discardableResult
    func start(operation: @escaping @MainActor (UUID) async -> Void) -> UUID {
        cancel()
        let id = UUID()
        activeID = id
        playbackOwnerID = id
        task = Task { @MainActor [weak self] in
            defer { self?.finish(id) }
            guard self?.isCurrent(id) == true else { return }
            await operation(id)
        }
        return id
    }

    /// The DEBUG direct caller has no enclosing task but still needs ownership.
    func beginDirectIfIdle() -> UUID? {
        guard task == nil, activeID == nil else { return nil }
        let id = UUID()
        activeID = id
        playbackOwnerID = id
        return id
    }

    func isCurrent(_ id: UUID) -> Bool {
        activeID == id
    }

    @discardableResult
    func finish(_ id: UUID) -> Bool {
        guard isCurrent(id) else { return false }
        activeID = nil
        task = nil
        return true
    }

    @discardableResult
    func cancel() -> Bool {
        playbackOwnerID = nil
        let previousTask = task
        let hadInvocation = activeID != nil || previousTask != nil
        guard hadInvocation else { return false }
        activeID = nil
        task = nil
        previousTask?.cancel()
        return true
    }
}

/// Hands off streamed voice playback only after the remainder is known.
struct StudioVoiceStreamHandoff {
    enum Action: Equatable {
        case wait
        case play(URL)
        case finish
        case alreadyHandled
    }

    private var state = Action.wait

    mutating func responseReady(remainder: URL?) {
        guard state == .wait else { return }
        state = remainder.map(Action.play) ?? .finish
    }

    mutating func nextAction() -> Action {
        let action = state
        if action != .wait { state = .alreadyHandled }
        return action
    }
}

struct StudioVoiceProjectContext: Equatable {
    let owner: ScreenplayStudioAuthContext
    let projectID: String
    let selectionID: UUID
}

struct StudioVoiceProjectSelection {
    private(set) var id = UUID()
    private(set) var requestedProjectID: String?

    mutating func select(_ projectID: String) {
        let clean = projectID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard requestedProjectID != clean else { return }
        requestedProjectID = clean
        invalidate()
    }

    mutating func invalidate() {
        id = UUID()
    }

    func canUse(_ loadedProjectID: String) -> Bool {
        requestedProjectID == nil || requestedProjectID == loadedProjectID
    }
}

extension ScreenplayLiveDraftBridge {
    func selectVoiceProject(_ projectID: String) {
        let previous = voiceProjectSelection.requestedProjectID
        voiceProjectSelection.select(projectID)
        guard let selected = voiceProjectSelection.requestedProjectID, !selected.isEmpty, selected != previous else { return }
        voiceProjectChanges.send(selected)
    }

    func playbackExit(for projectID: String) -> AnyPublisher<Void, Never> {
        voiceProjectChanges.filter { $0 != projectID }.prefix(1).map { _ in () }.eraseToAnyPublisher()
    }

    func committedWriteProjectIDSnapshot() -> String {
        let preferred = preferredProjectID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !preferred.isEmpty { return preferred }
        return projectBinding.projectID.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func committedWriteVersionIDSnapshot() -> String {
        let preferred = preferredVersionID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !preferred.isEmpty { return preferred }
        return projectBinding.versionID.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
