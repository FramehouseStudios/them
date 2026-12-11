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
    private let fileManager: FileManager
    private var didLoad = false
    private var entries: [ScreenplayDraftSaveOutboxEntry] = []
    private struct ConflictScope: Hashable { let project: String; let owner: String; let authorityID: UUID }
    private var discardedConflictGenerations: [ConflictScope: UInt64] = [:]
    private var networkMonitor: NWPathMonitor?
    private let networkMonitorQueue = DispatchQueue(label: "io.them.screenplay-save-outbox.network")

    init(storageDirectory: URL, fileManager: FileManager = .default) {
        self.storageDirectory = storageDirectory
        self.manifestURL = storageDirectory.appendingPathComponent("queue.json")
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

    func snapshot(ownerUserId: String? = nil) -> ScreenplayDraftSaveOutboxSnapshot {
        do {
            try loadIfNeeded()
            let scopedEntries: [ScreenplayDraftSaveOutboxEntry]
            if let ownerUserId {
                let cleanOwnerUserId = ownerUserId.trimmingCharacters(in: .whitespacesAndNewlines)
                scopedEntries = entries.filter { $0.ownerUserId == cleanOwnerUserId }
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
        guard entry.draft.utf8.count <= Self.maxDraftBytes else {
            throw BackendMemoryAPIError.server(status: 413, message: "screenplay_draft_too_large")
        }
        if let index = entries.firstIndex(where: { $0.id == entry.id }) {
            guard entries[index].projectId == entry.projectId,
                  entries[index].ownerUserId == entry.ownerUserId,
                  ScreenplayDraftSaveCompletionPolicy.hasSameBytes(entries[index].draft, entry.draft) else {
                throw BackendMemoryAPIError.server(status: 409, message: "screenplay_save_id_reused")
            }
            if entry.status == .parked {
                // A held intent must never have a runnable intermediate state.
                let previous = entries
                entries[index].status = .parked
                entries[index].updatedAt = entry.updatedAt
                entries[index].nextAttemptAt = 0
                entries[index].lastError = normalizedError(entry.lastError)
                do { try persist() } catch { entries = previous; throw error }
            }
            let nextSnapshot = snapshotFor(entries)
            publish(nextSnapshot)
            return nextSnapshot
        }
        // A, cut B, then Undo to A are three ordered intents for this writer.
        // Only a consecutive replay of the same bytes and base is redundant.
        let tail = entries.last { $0.projectId == entry.projectId && $0.ownerUserId == entry.ownerUserId }
        if entry.status != .parked, let tail, tail.status != .parked,
           tail.baseVersionId == entry.baseVersionId,
           ScreenplayDraftSaveCompletionPolicy.hasSameBytes(tail.draft, entry.draft) {
            let nextSnapshot = snapshotFor(entries)
            publish(nextSnapshot)
            return nextSnapshot
        }
        let previous = entries
        entries.append(entry)
        entries.sort { lhs, rhs in
            if lhs.createdAt == rhs.createdAt { return lhs.id < rhs.id }
            return lhs.createdAt < rhs.createdAt
        }
        do { try persist() } catch { entries = previous; throw error }
        let nextSnapshot = snapshotFor(entries)
        publish(nextSnapshot)
        return nextSnapshot
    }

    func beginNext(
        projectId: String,
        ownerUserId: String,
        now: Date = Date(),
        force: Bool = false
    ) throws -> ScreenplayDraftSaveOutboxEntry? {
        try loadIfNeeded()
        let cleanProjectId = projectId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanOwnerUserId = ownerUserId.trimmingCharacters(in: .whitespacesAndNewlines)
        let nowSeconds = now.timeIntervalSince1970
        guard let index = entries.firstIndex(where: {
            $0.projectId == cleanProjectId && $0.ownerUserId == cleanOwnerUserId
        }) else {
            return nil
        }
        let entry = entries[index]
        guard entry.status == .pending,
              force || entry.nextAttemptAt <= nowSeconds else {
            return nil
        }
        entries[index].status = .inflight
        entries[index].updatedAt = nowSeconds
        try persist()
        publishSnapshot()
        return entries[index]
    }

    /// Re-read after a lost response: replay the original request ID before
    /// treating its server version as another writer's conflicting edit.
    func isAwaitingReceipt(projectId: String, ownerUserId: String, versionId: String,
                           clientRequestId: String?, draft: String) throws -> Bool {
        try loadIfNeeded()
        guard let clientRequestId,
              let first = entries.first(where: { $0.projectId == projectId && $0.ownerUserId == ownerUserId }),
              first.status != .parked, first.id == clientRequestId, first.baseVersionId != versionId else { return false }
        return ScreenplayDraftSaveCompletionPolicy.hasSameBytes(first.draft, draft)
    }

    func hasActiveEntries(projectId: String, ownerUserId: String) throws -> Bool {
        try loadIfNeeded()
        let cleanProjectId = projectId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanOwnerUserId = ownerUserId.trimmingCharacters(in: .whitespacesAndNewlines)
        return entries.contains { entry in
            entry.projectId == cleanProjectId &&
                entry.ownerUserId == cleanOwnerUserId &&
                (entry.status == .pending || entry.status == .inflight)
        }
    }

    func markInflight(id: String, now: Date = Date()) throws {
        try loadIfNeeded()
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        guard entries[index].status != .parked || entries[index].lastError != Self.conflictReason else { return }
        entries[index].status = .inflight
        entries[index].updatedAt = now.timeIntervalSince1970
        try persist()
        publishSnapshot()
    }

    @discardableResult
    func markSucceeded(
        id: String,
        serverVersionId: String,
        supersedesEarlierSaves: Bool = false,
        preserveConflictCopies: Bool? = nil,
        expectedEntry: ScreenplayDraftSaveOutboxEntry? = nil,
        requireUnparkedRequest: Bool = false,
        now: Date = Date()
    ) throws -> Bool {
        try loadIfNeeded()
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return true }
        if requireUnparkedRequest, entries[index].status == .parked,
           entries[index].lastError == Self.conflictReason { return false }
        if let expectedEntry {
            // Passive metadata may still describe the old page after an Undo.
            // An earlier pending or inflight request can change that page again.
            guard !entries[..<index].contains(where: {
                $0.projectId == expectedEntry.projectId && $0.ownerUserId == expectedEntry.ownerUserId && $0.status != .parked
            }), entries[index] == expectedEntry,
                  ScreenplayDraftSaveCompletionPolicy.hasSameBytes(entries[index].draft, expectedEntry.draft) else { return false }
        }
        let previous = entries
        let completed = entries.remove(at: index)
        // Ordinary receipts retain unresolved choices. Explicit resolution can
        // supersede them; metadata may compact active retries while retaining them.
        let preserveConflicts = preserveConflictCopies ?? !supersedesEarlierSaves
        entries.removeAll { entry in
            entry.projectId == completed.projectId &&
                entry.ownerUserId == completed.ownerUserId &&
                (supersedesEarlierSaves || entry.status == .parked) &&
                !(preserveConflicts && entry.status == .parked && entry.lastError == Self.conflictReason) &&
                entry.createdAt <= completed.createdAt
        }
        let nextBase = serverVersionId.trimmingCharacters(in: .whitespacesAndNewlines)
        if !nextBase.isEmpty {
            for queuedIndex in entries.indices where
                entries[queuedIndex].projectId == completed.projectId &&
                entries[queuedIndex].ownerUserId == completed.ownerUserId &&
                entries[queuedIndex].status != .parked &&
                entries[queuedIndex].createdAt >= completed.createdAt &&
                entries[queuedIndex].baseVersionId == completed.baseVersionId {
                entries[queuedIndex].baseVersionId = nextBase
                entries[queuedIndex].updatedAt = now.timeIntervalSince1970
            }
        }
        do { try persist() } catch { entries = previous; throw error }
        publishSnapshot()
        return true
    }

    /// Preserve an undispatched follower or release an interrupted inflight
    /// request under its captured owner, without reviving an explicit discard.
    func retainInterruptedSave(_ entry: ScreenplayDraftSaveOutboxEntry,
        authorityID: UUID, authorityGeneration: UInt64) throws {
        try loadIfNeeded()
        let scope = ConflictScope(project: entry.projectId, owner: entry.ownerUserId, authorityID: authorityID)
        if let discarded = discardedConflictGenerations[scope], authorityGeneration <= discarded { return }
        if let stored = entries.first(where: { $0.id == entry.id }) {
            guard stored.projectId == entry.projectId, stored.ownerUserId == entry.ownerUserId,
                  ScreenplayDraftSaveCompletionPolicy.hasSameBytes(stored.draft, entry.draft) else {
                throw BackendMemoryAPIError.server(status: 409, message: "screenplay_save_id_reused")
            }
            guard stored.status != .parked else { return }
            try markRetryable(id: entry.id, error: "Account or project changed before save confirmation.")
        } else {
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
        let scope = ConflictScope(project: entry.projectId, owner: entry.ownerUserId, authorityID: authorityID)
        if let discarded = discardedConflictGenerations[scope], authorityGeneration <= discarded { return }
        _ = try retainConflict(projectId: entry.projectId, ownerUserId: entry.ownerUserId)
        var parked = entry
        parked.status = .parked
        parked.lastError = Self.conflictReason
        parked.nextAttemptAt = 0
        _ = try enqueue(parked)
    }

    func remove(id: String) throws {
        try loadIfNeeded()
        entries.removeAll { $0.id == id }
        try persist()
        publishSnapshot()
    }

    /// Retain every immutable draft until the writer resolves this chain.
    func retainConflict(projectId: String, ownerUserId: String, now: Date = Date()) throws -> ScreenplayDraftSaveOutboxEntry? {
        try loadIfNeeded()
        let previous = entries
        let project = projectId.trimmingCharacters(in: .whitespacesAndNewlines)
        let owner = ownerUserId.trimmingCharacters(in: .whitespacesAndNewlines)
        for index in entries.indices where entries[index].projectId == project && entries[index].ownerUserId == owner {
            entries[index].status = .parked
            entries[index].updatedAt = now.timeIntervalSince1970
            entries[index].nextAttemptAt = 0
            entries[index].lastError = Self.conflictReason
        }
        do { try persist() } catch { entries = previous; throw error }
        publishSnapshot()
        return entries.last { $0.projectId == project && $0.ownerUserId == owner }
    }

    /// Only an explicit Load Server choice discards conflicts already present at that choice.
    func discardConflicts(projectId: String, ownerUserId: String, through: TimeInterval,
        authorityID: UUID? = nil, authorityGeneration: UInt64 = 0) throws {
        try loadIfNeeded()
        let previous = entries
        let project = projectId.trimmingCharacters(in: .whitespacesAndNewlines)
        let owner = ownerUserId.trimmingCharacters(in: .whitespacesAndNewlines)
        entries.removeAll {
            $0.projectId == project && $0.ownerUserId == owner && $0.status == .parked
                && $0.lastError == Self.conflictReason && $0.createdAt <= through
        }
        do { try persist() } catch { entries = previous; throw error }
        if let authorityID {
            let scope = ConflictScope(project: project, owner: owner, authorityID: authorityID)
            discardedConflictGenerations[scope] = max(discardedConflictGenerations[scope] ?? 0, authorityGeneration)
        }
        publishSnapshot()
    }

    func removeAll(projectId: String, ownerUserId: String) throws {
        try loadIfNeeded()
        let cleanProjectId = projectId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanOwnerUserId = ownerUserId.trimmingCharacters(in: .whitespacesAndNewlines)
        entries.removeAll { entry in
            entry.projectId == cleanProjectId &&
                entry.ownerUserId == cleanOwnerUserId
        }
        try persist()
        publishSnapshot()
    }

    func markRetryable(id: String, error: String, now: Date = Date()) throws {
        try loadIfNeeded()
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        guard entries[index].status != .parked || entries[index].lastError != Self.conflictReason else { return }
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
        try persist()
        publishSnapshot()
    }

    func markParked(id: String, error: String, now: Date = Date()) throws {
        try loadIfNeeded()
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        guard entries[index].status != .parked || entries[index].lastError != Self.conflictReason else { return }
        entries[index].status = .parked
        entries[index].updatedAt = now.timeIntervalSince1970
        entries[index].nextAttemptAt = 0
        entries[index].lastError = normalizedError(error)
        try persist()
        publishSnapshot()
    }

    func entriesForTesting() throws -> [ScreenplayDraftSaveOutboxEntry] {
        try loadIfNeeded()
        return entries
    }

    func pendingEntry(projectId: String, ownerUserId: String) throws -> ScreenplayDraftSaveOutboxEntry? {
        try loadIfNeeded()
        let cleanProjectId = projectId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanOwnerUserId = ownerUserId.trimmingCharacters(in: .whitespacesAndNewlines)
        return entries.last { entry in
            entry.projectId == cleanProjectId
                && entry.ownerUserId == cleanOwnerUserId
                && (entry.status == .pending || entry.status == .inflight
                    || (entry.status == .parked && entry.lastError == Self.conflictReason))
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
        guard fileManager.fileExists(atPath: manifestURL.path) else {
            entries = []
            didLoad = true
            return
        }
        let data = try Data(contentsOf: manifestURL)
        var restoredEntries = try JSONDecoder().decode([ScreenplayDraftSaveOutboxEntry].self, from: data)
        let now = Date().timeIntervalSince1970
        for index in restoredEntries.indices where restoredEntries[index].status == .inflight {
            restoredEntries[index].status = .pending
            restoredEntries[index].nextAttemptAt = min(restoredEntries[index].nextAttemptAt, now)
            restoredEntries[index].lastError = "Interrupted while saving."
        }
        entries = restoredEntries
        try persist()
        didLoad = true
    }

    private func persist() throws {
        try fileManager.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(entries)
        try data.write(to: manifestURL, options: .atomic)
        #if os(iOS)
        try? fileManager.setAttributes(
            [.protectionKey: FileProtectionType.complete],
            ofItemAtPath: storageDirectory.path
        )
        try? fileManager.setAttributes(
            [.protectionKey: FileProtectionType.complete],
            ofItemAtPath: manifestURL.path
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
            parkedCount: entries.filter { $0.status == .parked }.count,
            lastError: explicitError.isEmpty
                ? entries.last(where: { !$0.lastError.isEmpty })?.lastError ?? ""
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
