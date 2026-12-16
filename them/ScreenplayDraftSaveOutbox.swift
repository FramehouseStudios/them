import Foundation
import Network

nonisolated extension Notification.Name {
    static let themScreenplayDraftSaveOutboxUpdated = Notification.Name(
        "io.them.them.screenplayDraftSaveOutboxUpdated"
    )
    static let themScreenplayDraftSaveOutboxRetryRequested = Notification.Name(
        "io.them.them.screenplayDraftSaveOutboxRetryRequested"
    )
}

nonisolated enum ScreenplayDraftSaveOutboxStatus: String, Codable, Equatable {
    case pending
    case inflight
    case parked
}

nonisolated struct ScreenplayDraftSaveOutboxEntry: Identifiable, Codable, Equatable {
    let id: String
    let projectId: String
    let ownerUserId: String
    let draft: String
    let title: String
    let phase: String
    let notes: String
    let source: String
    let studioWriteAnchors: [BackendScreenplayWriteAnchor]
    let screenplayBindings: [BackendScreenplayBindingRecord]
    var baseVersionId: String
    let createdAt: TimeInterval
    var updatedAt: TimeInterval
    var status: ScreenplayDraftSaveOutboxStatus
    var retries: Int
    var nextAttemptAt: TimeInterval
    var lastError: String
    var offlineScopeKey: String? = nil
    // Local only. A request captures the edit visible when the writer made it.
    var localEditRevision: Int? = nil
    // Older clients can still decode the parked row. A newer confirmed save
    // makes this failed copy historical, without deleting the writer's words.
    var supersededByVersionID: String? = nil

    var isPassiveAutosave: Bool { source == "studio_autosave" && notes.isEmpty }

    var isUnresolvedConflict: Bool {
        status == .parked && supersededByVersionID == nil && lastError == ScreenplayDraftSaveOutbox.conflictReason
    }

    func predatesRecovery(revision: Int?, savedAt: TimeInterval) -> Bool {
        // A crash can leave preferences one write behind the durable queue.
        // A different edit is not necessarily a newer edit.
        if let revision { return revision > (localEditRevision ?? 0) }
        // Earlier clients wrote only the local timestamp.
        return savedAt > createdAt
    }

    var hasValidStorageScope: Bool {
        guard let scope = offlineScopeKey else { return true }
        return !scope.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            !ownerUserId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

nonisolated struct ScreenplayDraftSaveOutboxSnapshot: Equatable {
    let pendingCount: Int
    let inflightCount: Int
    let parkedCount: Int
    let lastError: String

    static let empty = ScreenplayDraftSaveOutboxSnapshot(
        pendingCount: 0,
        inflightCount: 0,
        parkedCount: 0,
        lastError: ""
    )

    var activeCount: Int { pendingCount + inflightCount }

    var notificationUserInfo: [String: Any] {
        [
            "pendingCount": pendingCount,
            "inflightCount": inflightCount,
            "parkedCount": parkedCount,
            "lastError": lastError,
        ]
    }
}

actor ScreenplayDraftSaveOutbox {
    static let conflictReason = "Server draft changed. Choose Keep Mine or Load Server."
    static let shared = ScreenplayDraftSaveOutbox(storageDirectory: defaultStorageDirectory())

    private static let maxDraftBytes = 2 * 1024 * 1024
    private static let backoffSeconds: [TimeInterval] = [2, 5, 15, 60, 300]

    private let storageDirectory: URL
    private let manifestURL: URL
    private let originBoundManifestURL: URL
    private let fileManager: FileManager
    // A server choice may wait for a network response. Only remove copies
    // already queued when the writer chose it. The conflict can appear in
    // Studio before its existing requests finish transitioning to parked.
    private let openedAt = ContinuousClock.now
    private var admittedAt: [String: ContinuousClock.Instant] = [:]
    private var didLoad = false
    private var entries: [ScreenplayDraftSaveOutboxEntry] = []
    private struct ConflictScope: Hashable {
        let project: String
        let owner: String
        let offlineScopeKey: String?
        let authorityID: UUID
    }
    private var discardedConflictGenerations: [ConflictScope: UInt64] = [:]
    private var networkMonitor: NWPathMonitor?
    private let networkMonitorQueue = DispatchQueue(label: "io.them.screenplay-save-outbox.network")

    init(storageDirectory: URL, fileManager: FileManager = .default) {
        self.storageDirectory = storageDirectory
        self.manifestURL = storageDirectory.appendingPathComponent("queue.json")
        // An older client may round-trip its entire queue and discard unknown fields.
        // Keeping origin-bound words out of queue.json prevents that client from replaying them.
        self.originBoundManifestURL = storageDirectory.appendingPathComponent("origin-bound-queue-v1.json")
        self.fileManager = fileManager
    }

    func startNetworkMonitoring() {
        do {
            try loadIfNeeded()
            publishSnapshot()
        } catch {
            publish(snapshotFor(entries, lastError: error.localizedDescription))
        }
        guard networkMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { path in
            guard path.status == .satisfied else { return }
            DispatchQueue.main.async {
                NotificationCenter.default.post(
                    name: .themScreenplayDraftSaveOutboxRetryRequested,
                    object: nil
                )
            }
        }
        monitor.start(queue: networkMonitorQueue)
        networkMonitor = monitor
    }

    func stopNetworkMonitoring() {
        networkMonitor?.cancel()
        networkMonitor = nil
    }

    func snapshot(ownerUserId: String? = nil, offlineScopeKey: String? = nil) -> ScreenplayDraftSaveOutboxSnapshot {
        do {
            try loadIfNeeded()
            let scopedEntries: [ScreenplayDraftSaveOutboxEntry]
            if let ownerUserId {
                let cleanOwnerUserId = ownerUserId.trimmingCharacters(in: .whitespacesAndNewlines)
                scopedEntries = entries.filter { $0.ownerUserId == cleanOwnerUserId && $0.offlineScopeKey == offlineScopeKey }
            } else {
                scopedEntries = entries
            }
            return snapshotFor(scopedEntries)
        } catch {
            return snapshotFor([], lastError: error.localizedDescription)
        }
    }

    @discardableResult
    func enqueue(_ entry: ScreenplayDraftSaveOutboxEntry) throws -> ScreenplayDraftSaveOutboxSnapshot {
        try loadIfNeeded()
        guard entry.hasValidStorageScope else {
            throw BackendMemoryAPIError.server(status: 409, message: "screenplay_queue_origin_mismatch")
        }
        guard entry.draft.utf8.count <= Self.maxDraftBytes else {
            throw BackendMemoryAPIError.server(status: 413, message: "screenplay_draft_too_large")
        }
        if let index = entries.firstIndex(where: { $0.id == entry.id }) {
            guard entries[index].projectId == entry.projectId,
                  entries[index].ownerUserId == entry.ownerUserId,
                  entries[index].offlineScopeKey == entry.offlineScopeKey,
                  ScreenplayDraftSaveCompletionPolicy.hasSameBytes(entries[index].draft, entry.draft) else {
                throw BackendMemoryAPIError.server(status: 409, message: "screenplay_save_id_reused")
            }
            if entry.status == .parked, entries[index].supersededByVersionID == nil {
                // A held intent must never have a runnable intermediate state.
                let previous = entries
                entries[index].status = .parked
                entries[index].updatedAt = entry.updatedAt
                entries[index].nextAttemptAt = 0
                entries[index].lastError = normalizedError(entry.lastError)
                do { try persist(originBound: entry.offlineScopeKey != nil) } catch { entries = previous; throw error }
            }
            let nextSnapshot = snapshotFor(entries)
            publish(nextSnapshot)
            return nextSnapshot
        }
        // A, cut B, then Undo to A are three ordered intents for this writer.
        // Only a consecutive replay of the same bytes and base is redundant.
        let tail = entries.last {
            $0.projectId == entry.projectId && $0.ownerUserId == entry.ownerUserId && $0.offlineScopeKey == entry.offlineScopeKey
        }
        if entry.status != .parked, let tail, tail.status != .parked,
           tail.baseVersionId == entry.baseVersionId, tail.source == entry.source, tail.notes == entry.notes,
           ScreenplayDraftSaveCompletionPolicy.hasSameBytes(tail.draft, entry.draft) {
            let nextSnapshot = snapshotFor(entries)
            publish(nextSnapshot)
            return nextSnapshot
        }
        let previous = entries
        // The manifest is an ordered log. A clock adjustment or tied timestamps
        // must never move an Undo ahead of the cut it reverses.
        entries.append(entry)
        do { try persist(originBound: entry.offlineScopeKey != nil) } catch { entries = previous; throw error }
        let nextSnapshot = snapshotFor(entries)
        publish(nextSnapshot)
        return nextSnapshot
    }

    func beginNext(
        projectId: String,
        ownerUserId: String,
        now: Date = Date(),
        force: Bool = false,
        offlineScopeKey: String? = nil
    ) throws -> ScreenplayDraftSaveOutboxEntry? {
        try loadIfNeeded()
        guard let index = replayIndex(projectId: projectId, ownerUserId: ownerUserId, offlineScopeKey: offlineScopeKey) else { return nil }
        let entry = entries[index]
        guard entry.status == .pending,
              force || entry.nextAttemptAt <= now.timeIntervalSince1970 || now.timeIntervalSince1970 < entry.updatedAt,
              try markInflight(id: entry.id, now: now, resolvingConflict: entry.source == "studio_conflict_resolve",
                               offlineScopeKey: offlineScopeKey) else { return nil }
        return entries[index]
    }

    private func replayIndex(projectId: String, ownerUserId: String, offlineScopeKey: String?) -> Int? {
        let project = projectId.trimmingCharacters(in: .whitespacesAndNewlines)
        let owner = ownerUserId.trimmingCharacters(in: .whitespacesAndNewlines)
        func belongsToProject(_ entry: ScreenplayDraftSaveOutboxEntry) -> Bool {
            entry.projectId == project && entry.ownerUserId == owner && entry.offlineScopeKey == offlineScopeKey
        }
        // Keep exhausted retries for recovery without stranding newer edits.
        // A true conflict still needs an explicit choice before replay.
        guard let first = entries.firstIndex(where: {
            belongsToProject($0) && ($0.status != .parked || $0.isUnresolvedConflict)
        }) else { return nil }
        guard entries[first].isUnresolvedConflict else { return first }
        // Only a recorded writer choice may pass parked conflict copies, including after a lost response.
        return entries.firstIndex { entry in
            belongsToProject(entry) && entry.source == "studio_conflict_resolve" && entry.status != .parked
        }
    }

    /// Re-read after a lost response: replay the original request ID before
    /// treating its server version as another writer's conflicting edit.
    func isAwaitingReceipt(projectId: String, ownerUserId: String, versionId: String,
                           clientRequestId: String?, draft: String, offlineScopeKey: String? = nil) throws -> Bool {
        try loadIfNeeded()
        guard let clientRequestId, !clientRequestId.isEmpty, !versionId.isEmpty,
              let index = replayIndex(projectId: projectId, ownerUserId: ownerUserId, offlineScopeKey: offlineScopeKey) else { return false }
        let entry = entries[index]
        return entry.status != .parked && entry.id == clientRequestId && entry.baseVersionId != versionId &&
            ScreenplayDraftSaveCompletionPolicy.hasSameBytes(entry.draft, draft)
    }

    func hasActiveEntries(projectId: String, ownerUserId: String, offlineScopeKey: String? = nil) throws -> Bool {
        try loadIfNeeded()
        let cleanProjectId = projectId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanOwnerUserId = ownerUserId.trimmingCharacters(in: .whitespacesAndNewlines)
        return entries.contains { entry in
            entry.projectId == cleanProjectId &&
                entry.ownerUserId == cleanOwnerUserId && entry.offlineScopeKey == offlineScopeKey &&
                (entry.status == .pending || entry.status == .inflight)
        }
    }

    @discardableResult
    func markInflight(id: String, now: Date = Date(), resolvingConflict: Bool = false,
                      offlineScopeKey: String? = nil) throws -> Bool {
        try loadIfNeeded()
        guard let index = entries.firstIndex(where: { $0.id == id && $0.offlineScopeKey == offlineScopeKey }) else { return false }
        let entry = entries[index]
        guard entry.status != .parked else { return false }
        let isChoice = resolvingConflict && entry.source == "studio_conflict_resolve"
        let needsChoice = !isChoice && entries.contains {
            $0.projectId == entry.projectId && $0.ownerUserId == entry.ownerUserId
                && $0.offlineScopeKey == offlineScopeKey && $0.isUnresolvedConflict
        }
        let previous = entries
        entries[index].status = needsChoice ? .parked : .inflight
        entries[index].updatedAt = now.timeIntervalSince1970
        if needsChoice {
            entries[index].lastError = Self.conflictReason
            entries[index].nextAttemptAt = 0
        }
        do { try persist(originBound: offlineScopeKey != nil) } catch { entries = previous; throw error }
        publishSnapshot()
        return !needsChoice
    }

    // Only a passive chain can be satisfied by the active page alone. Manual
    // saves, labels and explicit choices require their own request receipts.
    func passiveReceipt(projectId: String, ownerUserId: String, offlineScopeKey: String?) throws
        -> (latest: ScreenplayDraftSaveOutboxEntry, earlier: [ScreenplayDraftSaveOutboxEntry])? {
        try loadIfNeeded()
        let chain = entries.filter {
            $0.projectId == projectId && $0.ownerUserId == ownerUserId && $0.offlineScopeKey == offlineScopeKey &&
                ($0.status != .parked || $0.isUnresolvedConflict)
        }
        guard let latest = chain.last, latest.isPassiveAutosave,
              chain.dropLast().allSatisfy({ $0.isUnresolvedConflict && $0.isPassiveAutosave }) else { return nil }
        return (latest, Array(chain.dropLast()))
    }

    @discardableResult
    func markSucceeded(
        id: String,
        serverVersionId: String,
        supersedesEarlierSaves: Bool = false,
        preserveConflictCopies: Bool? = nil,
        expectedEntry: ScreenplayDraftSaveOutboxEntry? = nil,
        preservedPredecessors: [ScreenplayDraftSaveOutboxEntry]? = nil,
        requireUnparkedRequest: Bool = false,
        now: Date = Date(),
        offlineScopeKey: String? = nil
    ) throws -> Bool {
        try loadIfNeeded()
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return true }
        guard entries[index].offlineScopeKey == offlineScopeKey, entries[index].supersededByVersionID == nil else { return false }
        if entries[index].status == .parked,
           requireUnparkedRequest || (expectedEntry == nil && !supersedesEarlierSaves) { return false }
        if let expectedEntry {
            // Passive metadata may still describe the old page after an Undo.
            // An earlier pending or inflight request can change that page again.
            guard !hasEarlierActiveEntry(before: index), entries[index] == expectedEntry,
                  ScreenplayDraftSaveCompletionPolicy.hasSameBytes(entries[index].draft, expectedEntry.draft) else { return false }
        }
        if let preservedPredecessors {
            // Recheck the whole chain after the recovery store write. A change
            // of intent or owner while suspended invalidates this receipt.
            guard let expectedEntry, !serverVersionId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let current = try passiveReceipt(projectId: expectedEntry.projectId,
                    ownerUserId: expectedEntry.ownerUserId, offlineScopeKey: offlineScopeKey),
                  current.latest.id == id, current.earlier == preservedPredecessors,
                  zip(current.earlier, preservedPredecessors).allSatisfy({
                      ScreenplayDraftSaveCompletionPolicy.hasSameBytes($0.draft, $1.draft)
                  }) else { return false }
        }
        let previous = entries
        let completed = entries.remove(at: index)
        // Only an explicit superseding receipt can retire earlier copies.
        let preserveConflicts = preserveConflictCopies ?? !supersedesEarlierSaves
        let nextBase = serverVersionId.trimmingCharacters(in: .whitespacesAndNewlines)
        // After removing the receipt, followers start at its old index. Retire
        // only its predecessors and rebase only its followers, in this scope.
        entries = entries.enumerated().compactMap { offset, entry in
            guard entry.projectId == completed.projectId, entry.ownerUserId == completed.ownerUserId,
                  entry.offlineScopeKey == offlineScopeKey else { return entry }
            if offset < index {
                if entry.status == .parked && (!entry.isUnresolvedConflict || preservedPredecessors != nil) {
                    guard entry.supersededByVersionID == nil, !nextBase.isEmpty else { return entry }
                    var copy = entry
                    copy.supersededByVersionID = nextBase
                    return copy
                }
                if preserveConflicts && entry.isUnresolvedConflict { return entry }
                return supersedesEarlierSaves ? nil : entry
            }
            guard !nextBase.isEmpty, entry.status != .parked, entry.baseVersionId == completed.baseVersionId
            else { return entry }
            var follower = entry
            follower.baseVersionId = nextBase
            // Rebasing must not hide a clock rollback from the retry check.
            if now.timeIntervalSince1970 < follower.updatedAt {
                follower.nextAttemptAt = min(follower.nextAttemptAt, now.timeIntervalSince1970)
            }
            follower.updatedAt = now.timeIntervalSince1970
            return follower
        }
        do { try persist(originBound: offlineScopeKey != nil) } catch { entries = previous; throw error }
        publishSnapshot()
        return true
    }

    /// Preserve an undispatched follower or release an interrupted inflight
    /// request under its captured owner, without reviving an explicit discard.
    func retainInterruptedSave(_ entry: ScreenplayDraftSaveOutboxEntry,
        authorityID: UUID, authorityGeneration: UInt64, onlyIfInflight: Bool = false) throws {
        try loadIfNeeded()
        let scope = ConflictScope(project: entry.projectId, owner: entry.ownerUserId, offlineScopeKey: entry.offlineScopeKey, authorityID: authorityID)
        if let discarded = discardedConflictGenerations[scope], authorityGeneration <= discarded { return }
        if let stored = entries.first(where: { $0.id == entry.id }) {
            guard stored.projectId == entry.projectId, stored.ownerUserId == entry.ownerUserId, stored.offlineScopeKey == entry.offlineScopeKey,
                  ScreenplayDraftSaveCompletionPolicy.hasSameBytes(stored.draft, entry.draft) else {
                throw BackendMemoryAPIError.server(status: 409, message: "screenplay_save_id_reused")
            }
            guard stored.status != .parked, !onlyIfInflight || stored.status == .inflight else { return }
            try markRetryable(id: entry.id, error: "Account or project changed before save confirmation.", offlineScopeKey: entry.offlineScopeKey)
        } else {
            guard !onlyIfInflight else { return }
            var retained = entry
            retained.status = .parked
            retained.nextAttemptAt = 0
            retained.lastError = "Save retained after the account or project changed."
            _ = try enqueue(retained)
        }
    }

    /// A late task cannot revive a conflict already discarded by this model's explicit choice.
    func enqueueConflictCopy(_ entry: ScreenplayDraftSaveOutboxEntry,
        authorityID: UUID, authorityGeneration: UInt64) throws {
        let scope = ConflictScope(project: entry.projectId, owner: entry.ownerUserId, offlineScopeKey: entry.offlineScopeKey, authorityID: authorityID)
        if let discarded = discardedConflictGenerations[scope], authorityGeneration <= discarded { return }
        _ = try retainConflict(projectId: entry.projectId, ownerUserId: entry.ownerUserId, offlineScopeKey: entry.offlineScopeKey)
        var parked = entry
        parked.status = .parked
        parked.lastError = Self.conflictReason
        parked.nextAttemptAt = 0
        _ = try enqueue(parked)
    }

    private func hasEarlierActiveEntry(before index: Int) -> Bool {
        let entry = entries[index]
        return entries[..<index].contains {
            $0.projectId == entry.projectId && $0.ownerUserId == entry.ownerUserId &&
                $0.offlineScopeKey == entry.offlineScopeKey && $0.status != .parked
        }
    }

    /// Retire only this acknowledged passive copy and leave other recovery work intact.
    func markSatisfiedAutosave(id: String, projectId: String, ownerUserId: String,
        confirmedDraft: String, confirmedVersion: String, offlineScopeKey: String? = nil) throws -> Bool {
        try loadIfNeeded()
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return true }
        let entry = entries[index]
        guard entry.projectId == projectId, entry.ownerUserId == ownerUserId, entry.offlineScopeKey == offlineScopeKey,
              entry.status != .parked, !hasEarlierActiveEntry(before: index),
              ScreenplayDraftSaveCoalescingPolicy.isSatisfiedAutosave(draft: entry.draft,
                source: entry.source, notes: entry.notes, baseVersion: entry.baseVersionId,
                confirmedDraft: confirmedDraft, confirmedVersion: confirmedVersion) else { return false }
        let previous = entries
        entries.remove(at: index)
        do { try persist(originBound: offlineScopeKey != nil) } catch { entries = previous; throw error }
        publishSnapshot()
        return true
    }

    func remove(id: String, offlineScopeKey: String? = nil) throws {
        try loadIfNeeded()
        let previous = entries
        entries.removeAll { $0.id == id && $0.offlineScopeKey == offlineScopeKey }
        do { try persist(originBound: offlineScopeKey != nil) } catch { entries = previous; throw error }
        publishSnapshot()
    }

    /// Retain every immutable draft until the writer resolves this chain.
    func retainConflict(projectId: String, ownerUserId: String, now: Date = Date(),
                        excludingServerDraft: String? = nil, offlineScopeKey: String? = nil) throws -> ScreenplayDraftSaveOutboxEntry? {
        try loadIfNeeded()
        let previous = entries
        let project = projectId.trimmingCharacters(in: .whitespacesAndNewlines)
        let owner = ownerUserId.trimmingCharacters(in: .whitespacesAndNewlines)
        for index in entries.indices where entries[index].projectId == project && entries[index].ownerUserId == owner
            && entries[index].offlineScopeKey == offlineScopeKey && entries[index].status != .parked {
            entries[index].status = .parked
            entries[index].updatedAt = now.timeIntervalSince1970
            entries[index].nextAttemptAt = 0
            entries[index].lastError = Self.conflictReason
        }
        do { try persist(originBound: offlineScopeKey != nil) } catch { entries = previous; throw error }
        publishSnapshot()
        return entries.last { entry in
            entry.projectId == project && entry.ownerUserId == owner && entry.offlineScopeKey == offlineScopeKey &&
                entry.isUnresolvedConflict &&
                !(excludingServerDraft.map { ScreenplayDraftSaveCompletionPolicy.hasSameBytes(entry.draft, $0) } ?? false)
        }
    }

    /// Only an explicit Load Server choice discards conflicts already present at that choice.
    func discardConflicts(projectId: String, ownerUserId: String, through: ContinuousClock.Instant,
        authorityID: UUID? = nil, authorityGeneration: UInt64 = 0, offlineScopeKey: String? = nil) throws {
        try loadIfNeeded()
        let previous = entries
        let project = projectId.trimmingCharacters(in: .whitespacesAndNewlines)
        let owner = ownerUserId.trimmingCharacters(in: .whitespacesAndNewlines)
        entries.removeAll {
            $0.projectId == project && $0.ownerUserId == owner && $0.offlineScopeKey == offlineScopeKey
                && $0.isUnresolvedConflict && (admittedAt[$0.id] ?? openedAt) <= through
        }
        do { try persist(originBound: offlineScopeKey != nil) } catch { entries = previous; throw error }
        if let authorityID {
            let scope = ConflictScope(project: project, owner: owner, offlineScopeKey: offlineScopeKey, authorityID: authorityID)
            discardedConflictGenerations[scope] = max(discardedConflictGenerations[scope] ?? 0, authorityGeneration)
        }
        publishSnapshot()
    }

    func removeAll(projectId: String, ownerUserId: String, offlineScopeKey: String? = nil) throws {
        try loadIfNeeded()
        let cleanProjectId = projectId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanOwnerUserId = ownerUserId.trimmingCharacters(in: .whitespacesAndNewlines)
        let previous = entries
        entries.removeAll { entry in
            entry.projectId == cleanProjectId &&
                entry.ownerUserId == cleanOwnerUserId && entry.offlineScopeKey == offlineScopeKey
        }
        do { try persist(originBound: offlineScopeKey != nil) } catch { entries = previous; throw error }
        publishSnapshot()
    }

    func markRetryable(id: String, error: String, now: Date = Date(), offlineScopeKey: String? = nil) throws {
        try loadIfNeeded()
        guard let index = entries.firstIndex(where: { $0.id == id && $0.offlineScopeKey == offlineScopeKey }) else { return }
        let previous = entries
        guard entries[index].supersededByVersionID == nil,
              entries[index].status != .parked || entries[index].lastError != Self.conflictReason else { return }
        let retryCount = entries[index].retries + 1
        entries[index].retries = retryCount
        entries[index].updatedAt = now.timeIntervalSince1970
        entries[index].lastError = normalizedError(error)
        if retryCount > Self.backoffSeconds.count {
            entries[index].status = .parked
            entries[index].nextAttemptAt = 0
        } else {
            entries[index].status = .pending
            entries[index].nextAttemptAt = now.timeIntervalSince1970 + Self.backoffSeconds[retryCount - 1]
        }
        do { try persist(originBound: offlineScopeKey != nil) } catch { entries = previous; throw error }
        publishSnapshot()
    }

    func markParked(id: String, error: String, now: Date = Date(), offlineScopeKey: String? = nil) throws {
        try loadIfNeeded()
        guard let index = entries.firstIndex(where: { $0.id == id && $0.offlineScopeKey == offlineScopeKey }) else { return }
        let previous = entries
        guard entries[index].supersededByVersionID == nil,
              entries[index].status != .parked || entries[index].lastError != Self.conflictReason else { return }
        entries[index].status = .parked
        entries[index].updatedAt = now.timeIntervalSince1970
        entries[index].nextAttemptAt = 0
        entries[index].lastError = normalizedError(error)
        do { try persist(originBound: offlineScopeKey != nil) } catch { entries = previous; throw error }
        publishSnapshot()
    }

    func entriesForTesting() throws -> [ScreenplayDraftSaveOutboxEntry] {
        try loadIfNeeded()
        return entries
    }

    func offlineEntries(owner: String, scopeKey: String) throws -> [ScreenplayDraftSaveOutboxEntry] {
        guard !owner.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !scopeKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        try loadIfNeeded()
        return entries.filter { $0.ownerUserId == owner && $0.offlineScopeKey == scopeKey &&
            ($0.status == .pending || $0.status == .inflight || $0.isUnresolvedConflict) }
    }

    /// A project refresh must use the newest words and conflict authority from the same queue state.
    func hydrationEntries(projectId: String, ownerUserId: String, offlineScopeKey: String? = nil) throws
        -> (pending: ScreenplayDraftSaveOutboxEntry?, authority: ScreenplayDraftSaveOutboxEntry?, passive: Bool) {
        let pending = try pendingEntry(projectId: projectId, ownerUserId: ownerUserId, offlineScopeKey: offlineScopeKey)
        let authority = try conflictAuthorityEntry(projectId: projectId, ownerUserId: ownerUserId, offlineScopeKey: offlineScopeKey)
        let passive = try passiveReceipt(projectId: projectId, ownerUserId: ownerUserId, offlineScopeKey: offlineScopeKey)
        return (pending, authority, passive != nil)
    }

    /// Preserve a captured choice; otherwise newer held words cannot replace the original conflict base.
    func conflictAuthorityEntry(projectId: String, ownerUserId: String, offlineScopeKey: String? = nil) throws -> ScreenplayDraftSaveOutboxEntry? {
        try loadIfNeeded()
        let project = projectId.trimmingCharacters(in: .whitespacesAndNewlines)
        let owner = ownerUserId.trimmingCharacters(in: .whitespacesAndNewlines)
        let scoped = entries.filter { $0.projectId == project && $0.ownerUserId == owner && $0.offlineScopeKey == offlineScopeKey }
        return scoped.first {
            ($0.status == .pending || $0.status == .inflight) && $0.source == "studio_conflict_resolve"
        } ?? scoped.last {
            $0.isUnresolvedConflict && $0.source == "studio_conflict_resolve"
        } ?? scoped.first { $0.isUnresolvedConflict }
    }

    func pendingEntry(projectId: String, ownerUserId: String, offlineScopeKey: String? = nil) throws -> ScreenplayDraftSaveOutboxEntry? {
        try loadIfNeeded()
        let cleanProjectId = projectId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanOwnerUserId = ownerUserId.trimmingCharacters(in: .whitespacesAndNewlines)
        return entries.last { entry in
            entry.projectId == cleanProjectId
                && entry.ownerUserId == cleanOwnerUserId && entry.offlineScopeKey == offlineScopeKey
                && (entry.status == .pending || entry.status == .inflight
                    || entry.isUnresolvedConflict)
        }
    }

    #if DEBUG
    nonisolated static func resetStoredQueueForUITesting(
        fileManager: FileManager = .default
    ) {
        resetStoredQueueForUITesting(
            at: defaultStorageDirectory(),
            fileManager: fileManager
        )
    }

    nonisolated static func resetStoredQueueForUITesting(
        at storageDirectory: URL,
        fileManager: FileManager = .default
    ) {
        guard fileManager.fileExists(atPath: storageDirectory.path) else { return }
        try? fileManager.removeItem(at: storageDirectory)
    }
    #endif

    private static func defaultStorageDirectory() -> URL {
        let base = IOThemRuntime.currentAutomationOutboxRootURL
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        if IOThemRuntime.currentAutomationOutboxRootURL != nil {
            return base.appendingPathComponent("ScreenplayDraftSaveOutbox", isDirectory: true)
        }
        return base
            .appendingPathComponent("io.them", isDirectory: true)
            .appendingPathComponent("ScreenplayDraftSaveOutbox", isDirectory: true)
    }

    private func loadIfNeeded() throws {
        guard !didLoad else { return }
        var restored: [ScreenplayDraftSaveOutboxEntry] = []
        var interruptedScopes: [Bool] = []
        for originBound in [false, true] {
            let url = originBound ? originBoundManifestURL : manifestURL
            guard fileManager.fileExists(atPath: url.path) else { continue }
            let data = try Data(contentsOf: url)
            var rows = try JSONDecoder().decode([ScreenplayDraftSaveOutboxEntry].self, from: data)
            guard rows.allSatisfy({ $0.hasValidStorageScope && ($0.offlineScopeKey != nil) == originBound }) else {
                throw BackendMemoryAPIError.server(status: 409, message: "screenplay_queue_origin_mismatch")
            }
            if rows.contains(where: { $0.status == .inflight }) {
                let now = Date().timeIntervalSince1970
                for index in rows.indices where rows[index].status == .inflight {
                    rows[index].status = .pending
                    rows[index].nextAttemptAt = min(rows[index].nextAttemptAt, now)
                    rows[index].lastError = "Interrupted while saving."
                }
                interruptedScopes.append(originBound)
            }
            restored.append(contentsOf: rows)
        }
        guard Set(restored.map(\.id)).count == restored.count else {
            throw BackendMemoryAPIError.server(status: 409, message: "screenplay_save_id_reused")
        }
        // Each account, server and project belongs to only one manifest.
        entries = restored
        trackCommittedEntries(at: openedAt)
        for scope in interruptedScopes { try persist(originBound: scope) }
        didLoad = true
    }

    private func trackCommittedEntries(at instant: ContinuousClock.Instant) {
        var next: [String: ContinuousClock.Instant] = [:]
        for entry in entries { next[entry.id] = admittedAt[entry.id] ?? instant }
        admittedAt = next
    }

    // Each mutation belongs to exactly one manifest, so failures never half-commit a change across files.
    private func persist(originBound: Bool) throws {
        try fileManager.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
        let url = originBound ? originBoundManifestURL : manifestURL
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let rows = entries.filter { ($0.offlineScopeKey != nil) == originBound }
        let data = try encoder.encode(rows)
        try data.write(to: url, options: .atomic)
        trackCommittedEntries(at: .now)
        #if os(iOS)
        try? fileManager.setAttributes(
            [.protectionKey: FileProtectionType.complete],
            ofItemAtPath: storageDirectory.path
        )
        try? fileManager.setAttributes(
            [.protectionKey: FileProtectionType.complete],
            ofItemAtPath: url.path
        )
        #endif
    }

    private func snapshotFor(
        _ entries: [ScreenplayDraftSaveOutboxEntry],
        lastError: String = ""
    ) -> ScreenplayDraftSaveOutboxSnapshot {
        let explicitError = lastError.trimmingCharacters(in: .whitespacesAndNewlines)
        return ScreenplayDraftSaveOutboxSnapshot(
            pendingCount: entries.filter { $0.status == .pending }.count,
            inflightCount: entries.filter { $0.status == .inflight }.count,
            parkedCount: entries.filter { $0.status == .parked && $0.supersededByVersionID == nil }.count,
            lastError: explicitError.isEmpty
                ? entries.last(where: { $0.supersededByVersionID == nil && !$0.lastError.isEmpty })?.lastError ?? ""
                : explicitError
        )
    }

    private func publishSnapshot() {
        publish(snapshotFor(entries))
    }

    private func publish(_ snapshot: ScreenplayDraftSaveOutboxSnapshot) {
        DispatchQueue.main.async {
            NotificationCenter.default.post(
                name: .themScreenplayDraftSaveOutboxUpdated,
                object: nil,
                userInfo: snapshot.notificationUserInfo
            )
        }
    }

    private func normalizedError(_ error: String) -> String {
        let clean = error
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String((clean.isEmpty ? "Queued for retry." : clean).prefix(280))
    }
}
