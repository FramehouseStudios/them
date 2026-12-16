import Foundation

struct ScreenplayLocalDraftRecoverySnapshot: Equatable {
    let projectId: String
    let draft: String
    let baseVersionId: String
    let savedAt: TimeInterval
    let isPreservedConflict: Bool
    var localEditRevision: Int? = nil
}
struct ScreenplayBridgeVersionAdoptionPolicy {
    static func shouldAdoptCommittedPageWriteBase(
        selectedProjectId: String,
        preferredProjectId: String,
        currentVersionId: String,
        preferredVersionId: String,
        committedDraft: String
    ) -> Bool {
        let selectedProject = selectedProjectId.trimmingCharacters(in: .whitespacesAndNewlines)
        let preferredProject = preferredProjectId.trimmingCharacters(in: .whitespacesAndNewlines)
        let currentVersion = currentVersionId.trimmingCharacters(in: .whitespacesAndNewlines)
        let preferredVersion = preferredVersionId.trimmingCharacters(in: .whitespacesAndNewlines)
        let draft = committedDraft.trimmingCharacters(in: .whitespacesAndNewlines)

        return !selectedProject.isEmpty &&
            selectedProject == preferredProject &&
            !preferredVersion.isEmpty &&
            preferredVersion != currentVersion &&
            !draft.isEmpty
    }
}

struct ScreenplayBridgeDraftAdoptionPolicy {
    static func shouldAdoptLiveBridgeDraft(
        selectedProjectId: String,
        currentDraft: String,
        bridgeDraft: String,
        draftOriginProjectId: String
    ) -> Bool {
        let selectedProject = selectedProjectId.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedCurrentDraft = currentDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedBridgeDraft = bridgeDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalizedCurrentDraft.isEmpty, !normalizedBridgeDraft.isEmpty else { return false }
        guard !selectedProject.isEmpty else { return true }
        return ScreenplayProjectScopedState.matches(draftOriginProjectId, selectedProjectId: selectedProject)
    }
}

struct ScreenplayStudioHistoryMigrationPolicy {
    static let liveDraftKey = "live-draft"

    static func activeHistoryKey(
        selectedProjectID: String,
        preferredProjectID: String,
        bindingProjectID: String
    ) -> String {
        for projectID in [selectedProjectID, preferredProjectID, bindingProjectID] {
            let normalized = projectID.trimmingCharacters(in: .whitespacesAndNewlines)
            if !normalized.isEmpty {
                return "project:\(normalized)"
            }
        }
        return liveDraftKey
    }

    static func shouldMoveLiveDraftHistory(
        from oldKey: String,
        to newKey: String,
        liveDraftEntryCount: Int
    ) -> Bool {
        oldKey.trimmingCharacters(in: .whitespacesAndNewlines) == liveDraftKey &&
            isProjectHistoryKey(newKey) &&
            liveDraftEntryCount > 0
    }

    static func isProjectHistoryKey(_ key: String) -> Bool {
        let normalized = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalized.hasPrefix("project:") else { return false }
        return !normalized.dropFirst("project:".count).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

struct ScreenplayDraftSaveRecoveryPresentationPolicy {
    enum PendingSaveNotice: String {
        case waitingForProject = "Your draft will sync after reconnecting to this project."
        case waitingForEarlierSave = "Your newest draft is waiting safely behind the earlier save."
        case waitingForConnection = "Your draft is safe on this device and will save when the connection returns."
        case restoredFromQueue = "Restored your local screenplay save and reconnecting."
    }

    static let unreadableQueueStatus = "Local saves need attention"
    static let unreadableQueueError = "Local saves cannot be read. Your current page was kept. Export it before retrying."

    static func failureStatus(source: String) -> String {
        switch normalizedSource(source) {
        case "studio_manual", "studio_conflict_resolve":
            return "Save failed"
        case "studio_snapshot":
            return "Snapshot failed"
        default:
            return "Autosave failed"
        }
    }

    static func recoveryInfo(source: String) -> String {
        switch normalizedSource(source) {
        case "studio_manual":
            return "Save did not finish. Your local draft is preserved; retry Save when the connection is back."
        case "studio_conflict_resolve":
            return "Keep Mine did not finish. Your local draft is preserved; retry when the connection is back."
        case "studio_snapshot":
            return "Snapshot did not finish. Your current draft is preserved; retry Snapshot when the connection is back."
        default:
            return "Autosave did not finish. Your local draft is preserved; it will retry on the next edit or you can press Save."
        }
    }

    static func failureError(source: String, underlying: String) -> String {
        let cleaned = underlying.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return failureStatus(source: source) }
        return "\(failureStatus(source: source)): \(cleaned)"
    }

    static func shouldClearInfoAfterSuccessfulSave(_ info: String) -> Bool {
        if PendingSaveNotice(rawValue: info) != nil { return true }
        let normalized = info.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return false }
        return normalized.contains("did not finish") ||
            normalized.contains("local draft is preserved") ||
            normalized == "kept your manual edits on the page. save when you're ready."
    }

    private static func normalizedSource(_ source: String) -> String {
        source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

struct ScreenplaySceneSessionRestorePolicy {
    static func shouldClearSelection(_ selection: String, validIDs: Set<String>) -> Bool {
        let normalized = selection.trimmingCharacters(in: .whitespacesAndNewlines)
        return !normalized.isEmpty && !validIDs.contains(normalized)
    }
}

struct ScreenplayLocalDraftRecoveryStore {
    static let defaultKey = "screenplay.studio.localDraftRecovery.v1"

    let defaults: UserDefaults
    let key: String
    let offlineScopeKey: String?

    init(defaults: UserDefaults = .standard, key: String = Self.defaultKey, offlineScopeKey: String? = nil) {
        self.defaults = defaults
        self.key = key
        self.offlineScopeKey = offlineScopeKey
    }

    /// Named projects from different servers can have the same account and project IDs.
    /// A separate namespace also keeps older clients from consuming a newer client's copy.
    func scoped(to originKey: String?) -> Self {
        Self(defaults: defaults, key: key, offlineScopeKey: originKey)
    }

    private func canAccess(owner: String) -> Bool {
        guard let scope = offlineScopeKey else { return true }
        return !owner.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            !scope.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func payloads(ownerUserId: String) -> [String: [String: Any]] {
        guard canAccess(owner: ownerUserId) else { return [:] }
        let scopedKey = ownerScopedKey(ownerUserId)
        migrateLegacyPayloadsIfNeeded()
        let raw = defaults.dictionary(forKey: scopedKey) ?? [:]
        var out: [String: [String: Any]] = [:]
        for (key, value) in raw {
            guard let payload = value as? [String: Any] else { continue }
            out[key] = payload
        }
        return out
    }

    // Keep the order even after the corresponding recovery text is cleared.
    // Only this local integer is shared by projects of the same owner and origin.
    private func revisionKey(_ owner: String) -> String {
        "screenplay.editOrder." + ownerScopedKey(owner)
    }

    func observeQueuedRevision(_ revision: Int?, ownerUserId: String) {
        guard let revision, canAccess(owner: ownerUserId) else { return }
        let key = revisionKey(ownerUserId)
        if revision > defaults.integer(forKey: key) { defaults.set(revision, forKey: key) }
    }

    func save(
        ownerUserId: String,
        projectId: String,
        draft: String,
        baseVersionId: String,
        dirty: Bool,
        savedAt: TimeInterval = Date().timeIntervalSince1970,
        nativeEdit: Bool = false
    ) {
        let normalizedProjectId = projectId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canAccess(owner: ownerUserId), !normalizedProjectId.isEmpty else { return }
        var nextPayloads = payloads(ownerUserId: ownerUserId)
        var projectPayload = nextPayloads[normalizedProjectId] ?? [:]
        // Only a writer edit advances the revision. Hydration and retries
        // of the same text must not promote an older recovery copy.
        if dirty && nativeEdit {
            let key = revisionKey(ownerUserId)
            let last = max(defaults.integer(forKey: key), projectPayload["localEditRevision"] as? Int ?? 0)
            let revision = last < Int.max ? last + 1 : last
            defaults.set(revision, forKey: key)
            projectPayload["localEditRevision"] = revision
        } else if !dirty || (projectPayload["draft"] as? String)?.utf8.elementsEqual(draft.utf8) != true {
            projectPayload.removeValue(forKey: "localEditRevision")
        }
        projectPayload["offlineScopeKey"] = offlineScopeKey
        projectPayload["draft"] = draft
        projectPayload["baseVersionId"] = baseVersionId
        projectPayload["dirty"] = dirty
        projectPayload["savedAt"] = savedAt
        nextPayloads[normalizedProjectId] = projectPayload
        defaults.set(nextPayloads, forKey: ownerScopedKey(ownerUserId))
    }

    /// Keeps a dirty local draft separate from the ordinary recovery slot so
    /// a remote live-sync draft can be followed without overwriting the only
    /// copy of the writer's local text.
    @discardableResult
    func savePreservedConflict(
        ownerUserId: String,
        projectId: String,
        draft: String,
        baseVersionId: String,
        savedAt: TimeInterval = Date().timeIntervalSince1970
    ) -> Bool {
        let normalizedProjectId = projectId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canAccess(owner: ownerUserId), !normalizedProjectId.isEmpty,
              !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        var nextPayloads = payloads(ownerUserId: ownerUserId)
        var projectPayload = nextPayloads[normalizedProjectId] ?? [:]
        if let list = projectPayload["preservedConflicts"],
           !(list is [[String: Any]]) || projectPayload["preservedConflict"] != nil { return false }
        if let legacy = projectPayload["preservedConflict"], !(legacy is [String: Any]) { return false }
        var preserved = preservedConflicts(in: projectPayload)
        let alreadyStored = preserved.contains {
            $0["dirty"] as? Bool == true && Self.matchesRevision($0, draft: draft, base: baseVersionId)
        }
        if !alreadyStored {
            preserved.append([
                "draft": draft,
                "baseVersionId": baseVersionId,
                "dirty": true,
                "savedAt": savedAt,
            ])
        }
        projectPayload["preservedConflicts"] = preserved
        projectPayload.removeValue(forKey: "preservedConflict")
        nextPayloads[normalizedProjectId] = projectPayload
        defaults.set(nextPayloads, forKey: ownerScopedKey(ownerUserId))
        guard let stored = payloads(ownerUserId: ownerUserId)[normalizedProjectId] else { return false }
        return preservedConflicts(in: stored).contains {
            $0["dirty"] as? Bool == true && Self.matchesRevision($0, draft: draft, base: baseVersionId)
        }
    }

    func clearPreservedConflict(
        ownerUserId: String,
        projectId: String,
        draft: String? = nil,
        savedAt: TimeInterval? = nil
    ) {
        let normalizedProjectId = projectId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedProjectId.isEmpty else { return }
        var nextPayloads = payloads(ownerUserId: ownerUserId)
        guard var projectPayload = nextPayloads[normalizedProjectId] else { return }
        var preserved = preservedConflicts(in: projectPayload)
        if let draft {
            if let index = preserved.firstIndex(where: {
                ScreenplayDraftSaveCompletionPolicy.hasSameBytes($0["draft"] as? String ?? "", draft) &&
                    (savedAt == nil || ($0["savedAt"] as? TimeInterval) == savedAt)
            }) {
                preserved.remove(at: index)
            }
        } else {
            preserved.removeAll()
        }
        if preserved.isEmpty {
            projectPayload.removeValue(forKey: "preservedConflicts")
        } else {
            projectPayload["preservedConflicts"] = preserved
        }
        projectPayload.removeValue(forKey: "preservedConflict")
        if projectPayload.isEmpty {
            nextPayloads.removeValue(forKey: normalizedProjectId)
        } else {
            nextPayloads[normalizedProjectId] = projectPayload
        }
        defaults.set(nextPayloads, forKey: ownerScopedKey(ownerUserId))
    }

    /// Clears the ordinary autosave copy after the server confirms that text,
    /// without discarding a distinct local draft preserved during live sync.
    func clearOrdinaryDraft(ownerUserId: String, projectId: String) {
        let normalizedProjectId = projectId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedProjectId.isEmpty else { return }
        var nextPayloads = payloads(ownerUserId: ownerUserId)
        guard var projectPayload = nextPayloads[normalizedProjectId] else { return }
        projectPayload.removeValue(forKey: "draft")
        projectPayload.removeValue(forKey: "baseVersionId")
        projectPayload.removeValue(forKey: "dirty")
        projectPayload.removeValue(forKey: "offlineScopeKey")
        projectPayload.removeValue(forKey: "savedAt")
        projectPayload.removeValue(forKey: "localEditRevision")
        if projectPayload.isEmpty {
            nextPayloads.removeValue(forKey: normalizedProjectId)
        } else {
            nextPayloads[normalizedProjectId] = projectPayload
        }
        defaults.set(nextPayloads, forKey: ownerScopedKey(ownerUserId))
    }

    enum Resolution { case restore, dismiss }

    /// A recovery button acts on the specific stored revision that the writer saw. Make
    /// the entire choice, including protection of displaced edits, in one defaults write.
    func resolve(
        _ displayed: ScreenplayLocalDraftRecoverySnapshot,
        action: Resolution,
        ownerUserId: String,
        dirtyVisible: (draft: String, baseVersionId: String)?
    ) -> Bool {
        let scopedKey = ownerScopedKey(ownerUserId)
        let projectID = displayed.projectId
        guard canAccess(owner: ownerUserId), !projectID.isEmpty, var projects = defaults.dictionary(forKey: scopedKey),
              var project = projects[projectID] as? [String: Any] else { return false }

        // Preserve unknown or damaged conflict records for recovery instead of treating
        // a failed cast as an empty history.
        if let list = project["preservedConflicts"],
           !(list is [[String: Any]]) || project["preservedConflict"] != nil { return false }
        if let legacy = project["preservedConflict"], !(legacy is [String: Any]) { return false }

        var conflicts = preservedConflicts(in: project)
        func isDisplayed(_ row: [String: Any]) -> Bool {
            row["dirty"] as? Bool == true && isRecoverable(row) &&
                Self.matchesRevision(row, draft: displayed.draft, base: displayed.baseVersionId) &&
                (row["savedAt"] == nil ? displayed.savedAt == 0 : row["savedAt"] as? TimeInterval == displayed.savedAt)
        }
        let choice: [String: Any]
        if displayed.isPreservedConflict {
            guard let index = conflicts.firstIndex(where: isDisplayed) else { return false }
            choice = conflicts[index]
            if action == .dismiss { conflicts.remove(at: index) }
        } else {
            guard isDisplayed(project) else { return false }
            choice = project.filter { Self.ordinaryKeys.contains($0.key) }
        }

        let visible: [String: Any]? = dirtyVisible.map { edit in
            if project["dirty"] as? Bool == true,
               Self.matchesRevision(project, draft: edit.draft, base: edit.baseVersionId) {
                return project.filter { Self.ordinaryKeys.contains($0.key) }
            }
            return ["draft": edit.draft, "baseVersionId": edit.baseVersionId,
                    "dirty": true, "savedAt": Date().timeIntervalSince1970]
        }
        if let visible, !isRecoverable(visible) { return false }

        // Discard may remove a backup, but the words still on the page need their own
        // ordinary copy. A different ordinary copy is kept until it is acknowledged.
        let ordinary: [String: Any]?
        switch action {
        case .restore:
            ordinary = choice
        case .dismiss:
            if let visible {
                ordinary = visible
            } else if displayed.isPreservedConflict, project["draft"] != nil {
                ordinary = project.filter { Self.ordinaryKeys.contains($0.key) }
            } else {
                ordinary = nil
            }
        }

        func retainUnlessAlreadyKept(_ row: [String: Any]) -> Bool {
            guard let draft = row["draft"] as? String else { return false }
            let base = row["baseVersionId"] as? String ?? ""
            if let ordinary, ordinary["dirty"] as? Bool == true, isRecoverable(ordinary),
               Self.matchesRevision(ordinary, draft: draft, base: base) { return true }
            guard isRecoverable(row) else { return false }
            let protected = conflicts.contains {
                $0["dirty"] as? Bool == true && isRecoverable($0) && Self.matchesRevision($0, draft: draft, base: base)
            }
            if !protected {
                conflicts.append(row.filter { Self.ordinaryKeys.contains($0.key) })
            }
            return true
        }
        if project["dirty"] as? Bool == true, action == .restore || displayed.isPreservedConflict {
            guard retainUnlessAlreadyKept(project) else { return false }
        }
        if let visible, !retainUnlessAlreadyKept(visible) { return false }

        for field in Self.ordinaryKeys { project[field] = ordinary?[field] }
        if ordinary != nil { project["offlineScopeKey"] = offlineScopeKey }
        project.removeValue(forKey: "preservedConflict")
        project["preservedConflicts"] = conflicts.isEmpty ? nil : conflicts
        projects[projectID] = project.isEmpty ? nil : project
        defaults.set(projects, forKey: scopedKey)
        guard let stored = defaults.dictionary(forKey: scopedKey) else { return false }
        if project.isEmpty { return stored[projectID] == nil }
        guard let actual = stored[projectID] as? [String: Any],
              (actual as NSDictionary).isEqual(to: project) else { return false }
        // Foundation collection equality does not attest to each string’s UTF-8 bytes.
        let actualRows = [actual] + preservedConflicts(in: actual)
        return zip(actualRows, [project] + conflicts).allSatisfy { actual, expected in
            guard let draft = expected["draft"] as? String else { return true }
            return Self.matchesRevision(actual, draft: draft, base: expected["baseVersionId"] as? String ?? "")
        }
    }

    private static let ordinaryKeys = ["draft", "baseVersionId", "dirty", "savedAt", "offlineScopeKey", "localEditRevision"]

    private func isRecoverable(_ row: [String: Any]) -> Bool {
        guard let draft = row["draft"] as? String else { return false }
        return !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func matchesRevision(_ row: [String: Any], draft: String, base: String) -> Bool {
        guard let text = row["draft"] as? String else { return false }
        let storedBase = row["baseVersionId"] as? String
        guard row["baseVersionId"] == nil || storedBase != nil else { return false }
        return ScreenplayDraftSaveCompletionPolicy.hasSameBytes(text, draft) && (storedBase ?? "").utf8.elementsEqual(base.utf8)
    }

    func firstPreservedConflict(ownerUserId: String, projectId: String) -> ScreenplayLocalDraftRecoverySnapshot? {
        let normalizedProjectId = projectId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedProjectId.isEmpty,
              let payload = payloads(ownerUserId: ownerUserId)[normalizedProjectId],
              let conflict = preservedConflicts(in: payload).first(where: { $0["dirty"] as? Bool == true }) else {
            return nil
        }
        let draft = String(describing: conflict["draft"] ?? "")
        guard !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return ScreenplayLocalDraftRecoverySnapshot(
            projectId: normalizedProjectId,
            draft: draft,
            baseVersionId: String(describing: conflict["baseVersionId"] ?? ""),
            savedAt: conflict["savedAt"] as? TimeInterval ?? 0,
            isPreservedConflict: true
        )
    }

    func nextPreservedConflict(
        ownerUserId: String,
        projectId: String,
        after draft: String,
        savedAt: TimeInterval
    ) -> ScreenplayLocalDraftRecoverySnapshot? {
        let normalizedProjectId = projectId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedProjectId.isEmpty,
              let payload = payloads(ownerUserId: ownerUserId)[normalizedProjectId] else { return nil }
        let conflicts = preservedConflicts(in: payload).filter { $0["dirty"] as? Bool == true }
        guard let currentIndex = conflicts.firstIndex(where: {
            ScreenplayDraftSaveCompletionPolicy.hasSameBytes($0["draft"] as? String ?? "", draft) && ($0["savedAt"] as? TimeInterval) == savedAt
        }), conflicts.indices.contains(currentIndex + 1) else { return nil }
        let next = conflicts[currentIndex + 1]
        let nextDraft = String(describing: next["draft"] ?? "")
        guard !nextDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return ScreenplayLocalDraftRecoverySnapshot(
            projectId: normalizedProjectId,
            draft: nextDraft,
            baseVersionId: String(describing: next["baseVersionId"] ?? ""),
            savedAt: next["savedAt"] as? TimeInterval ?? 0,
            isPreservedConflict: true
        )
    }

    func clear(ownerUserId: String, projectId: String) {
        let normalizedProjectId = projectId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canAccess(owner: ownerUserId), !normalizedProjectId.isEmpty else { return }
        var nextPayloads = payloads(ownerUserId: ownerUserId)
        nextPayloads.removeValue(forKey: normalizedProjectId)
        defaults.set(nextPayloads, forKey: ownerScopedKey(ownerUserId))
    }

    func dirtyOrdinarySnapshot(ownerUserId: String, projectId: String) -> ScreenplayLocalDraftRecoverySnapshot? {
        let project = projectId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let stored = payloads(ownerUserId: ownerUserId)[project],
              stored["dirty"] as? Bool == true,
              let draft = stored["draft"] as? String,
              !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return ScreenplayLocalDraftRecoverySnapshot(projectId: project, draft: draft,
            baseVersionId: stored["baseVersionId"] as? String ?? "",
            savedAt: stored["savedAt"] as? TimeInterval ?? 0, isPreservedConflict: false,
            localEditRevision: stored["localEditRevision"] as? Int)
    }

    func recoverySnapshot(
        ownerUserId: String,
        projectId: String,
        serverDraft: String,
        fingerprint: (String) -> String
    ) -> ScreenplayLocalDraftRecoverySnapshot? {
        let normalizedProjectId = projectId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedProjectId.isEmpty,
              let stored = payloads(ownerUserId: ownerUserId)[normalizedProjectId] else { return nil }

        let serverFingerprint = fingerprint(serverDraft)
        for preserved in preservedConflicts(in: stored) where preserved["dirty"] as? Bool == true {
            let draft = String(describing: preserved["draft"] ?? "")
            if !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               (fingerprint(draft) != serverFingerprint || !ScreenplayDraftSaveCompletionPolicy.hasSameBytes(draft, serverDraft)) {
                return ScreenplayLocalDraftRecoverySnapshot(
                    projectId: normalizedProjectId,
                    draft: draft,
                    baseVersionId: String(describing: preserved["baseVersionId"] ?? ""),
                    savedAt: preserved["savedAt"] as? TimeInterval ?? 0,
                    isPreservedConflict: true
                )
            }
            clearPreservedConflict(
                ownerUserId: ownerUserId,
                projectId: normalizedProjectId,
                draft: draft,
                savedAt: preserved["savedAt"] as? TimeInterval
            )
            return recoverySnapshot(
                ownerUserId: ownerUserId,
                projectId: normalizedProjectId,
                serverDraft: serverDraft,
                fingerprint: fingerprint
            )
        }

        guard let latestStored = payloads(ownerUserId: ownerUserId)[normalizedProjectId] else { return nil }
        let storedDraft = String(describing: latestStored["draft"] ?? "")
        let storedDirty = latestStored["dirty"] as? Bool ?? false
        guard storedDirty, !storedDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }

        let localFingerprint = fingerprint(storedDraft)
        guard serverFingerprint != localFingerprint || !ScreenplayDraftSaveCompletionPolicy.hasSameBytes(storedDraft, serverDraft) else {
            clear(ownerUserId: ownerUserId, projectId: normalizedProjectId)
            return nil
        }

        return ScreenplayLocalDraftRecoverySnapshot(
            projectId: normalizedProjectId,
            draft: storedDraft,
            baseVersionId: String(describing: latestStored["baseVersionId"] ?? ""),
            savedAt: latestStored["savedAt"] as? TimeInterval ?? 0,
            isPreservedConflict: false,
            localEditRevision: latestStored["localEditRevision"] as? Int
        )
    }

    private func ownerScopedKey(_ ownerUserId: String) -> String {
        let prefix = offlineScopeKey.map { key + ".origin." + $0 } ?? key
        return ScreenplayOwnerScopedStoragePolicy.storageKey(baseKey: prefix, ownerUserID: ownerUserId)
    }

    private func preservedConflicts(in projectPayload: [String: Any]) -> [[String: Any]] {
        if let preserved = projectPayload["preservedConflicts"] as? [[String: Any]] {
            return preserved
        }
        if let legacy = projectPayload["preservedConflict"] as? [String: Any] {
            return [legacy]
        }
        return []
    }

    private func migrateLegacyPayloadsIfNeeded() {
        guard offlineScopeKey == nil else { return }
        let quarantineKey = ownerScopedKey(ScreenplayLegacyWorkspaceMigrationPolicy.quarantineOwnerUserID)
        guard let legacy = defaults.dictionary(forKey: key),
              !legacy.isEmpty else { return }
        var quarantined = legacy
        for (projectID, payload) in defaults.dictionary(forKey: quarantineKey) ?? [:] {
            // Existing anonymous work is newer and wins project-ID collisions.
            quarantined[projectID] = payload
        }
        defaults.set(quarantined, forKey: quarantineKey)
        defaults.removeObject(forKey: key)
    }
}
