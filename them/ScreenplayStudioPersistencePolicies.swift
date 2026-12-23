import Foundation

struct ScreenplayNavigatorRootPolicy {
    static func preferredRootURL(
        isMacOS: Bool,
        applicationSupportURL: URL?,
        documentsURL: URL?,
        temporaryURL: URL
    ) -> URL {
        if isMacOS {
            return (applicationSupportURL ?? temporaryURL)
                .appendingPathComponent("io.them", isDirectory: true)
                .appendingPathComponent("Screenplays", isDirectory: true)
        }
        return documentsURL ?? temporaryURL
    }

    static func preferredRootURL(fileManager: FileManager = .default) -> URL {
        #if os(macOS)
        let isMacOS = true
        #else
        let isMacOS = false
        #endif
        return preferredRootURL(
            isMacOS: isMacOS,
            applicationSupportURL: fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
            documentsURL: fileManager.urls(for: .documentDirectory, in: .userDomainMask).first,
            temporaryURL: fileManager.temporaryDirectory
        )
    }
}

struct ScreenplayProjectScopedState {
    static func matches(_ scopedProjectId: String?, selectedProjectId: String) -> Bool {
        let scoped = (scopedProjectId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let selected = selectedProjectId.trimmingCharacters(in: .whitespacesAndNewlines)
        return !scoped.isEmpty && scoped == selected
    }
}

struct ScreenplayCharacterTraitsRefreshPolicy {
    static func shouldFallbackToUserLibrary(
        response: BackendCharacterTraitsResponse,
        projectID: String?,
        projectTitle: String?
    ) -> Bool {
        let scopedProjectID = (projectID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let scopedProjectTitle = (projectTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let responseError = (response.error ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return response.characters.isEmpty &&
            responseError.isEmpty &&
            (!scopedProjectID.isEmpty || !scopedProjectTitle.isEmpty)
    }
}

struct ScreenplayProjectSelectionRestorePolicy {
    static func selectedProjectId(
        activeProjectId: String?,
        preferredProjectId: String? = nil,
        projects: [BackendScreenplayProjectSummary]
    ) -> String {
        let active = (activeProjectId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !active.isEmpty { return active }
        let preferred = (preferredProjectId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !preferred.isEmpty,
           projects.contains(where: { $0.id.trimmingCharacters(in: .whitespacesAndNewlines) == preferred }) {
            return preferred
        }
        return projects.first?.id ?? ""
    }
}

struct ScreenplayProjectLoadApplicationPolicy {
    static func shouldApply(
        selectedProjectIDAtStart: String,
        currentSelectedProjectID: String
    ) -> Bool {
        selectedProjectIDAtStart.trimmingCharacters(in: .whitespacesAndNewlines)
            == currentSelectedProjectID.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct ScreenplayProjectBindingStoragePolicy {
    static func restoredValue(
        productValue: String?,
        legacyDebugValue: String?,
        isAutomationSession: Bool
    ) -> String? {
        if isAutomationSession {
            return legacyDebugValue
        }
        return productValue ?? legacyDebugValue
    }
}

struct ScreenplayStudioPostHydrationRestorePolicy {
    static func canRestoreWorkspace(
        selectedProjectID: String,
        loadedProjectID: String?,
        loadedDraftProjectID: String,
        isLoading: Bool
    ) -> Bool {
        guard !isLoading else { return false }
        let selected = selectedProjectID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !selected.isEmpty else { return true }
        let loaded = (loadedProjectID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let loadedDraft = loadedDraftProjectID.trimmingCharacters(in: .whitespacesAndNewlines)
        return loaded == selected && loadedDraft == selected
    }
}

struct ScreenplayProjectDraftRestorePolicy {
    static func preferredVersion(in project: BackendScreenplayProjectSummary) -> BackendScreenplayVersion? {
        let versions = sortedVersions(in: project)
        guard !versions.isEmpty else { return nil }
        let preferredIDs = [
            project.activeVersionId,
            project.lastVersionId,
        ]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        for id in preferredIDs {
            if let version = versions.first(where: { $0.id == id }) {
                return version
            }
        }
        return versions.first
    }

    private static func sortedVersions(in project: BackendScreenplayProjectSummary) -> [BackendScreenplayVersion] {
        (project.versions ?? []).sorted { lhs, rhs in
            (lhs.updatedAt ?? lhs.createdAt ?? 0) > (rhs.updatedAt ?? rhs.createdAt ?? 0)
        }
    }
}

struct ScreenplayUnconfirmedSaveRecoveryPolicy {
    static func shouldPersist(projectId: String, draft: String) -> Bool {
        !projectId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

struct ScreenplayQueuedDraftAdoptionPolicy {
    static func shouldAdopt(
        selectedProjectID: String,
        loadedProjectID: String,
        latestVersionID: String,
        queuedProjectID: String,
        queuedBaseVersionID: String,
        hasUnsavedChanges: Bool,
        isManualEditing: Bool,
        currentDraftFingerprint: String,
        lastSavedDraftFingerprint: String
    ) -> Bool {
        let projectID = selectedProjectID.trimmingCharacters(in: .whitespacesAndNewlines)
        let loadedID = loadedProjectID.trimmingCharacters(in: .whitespacesAndNewlines)
        let queuedID = queuedProjectID.trimmingCharacters(in: .whitespacesAndNewlines)
        let currentVersion = latestVersionID.trimmingCharacters(in: .whitespacesAndNewlines)
        let queuedBase = queuedBaseVersionID.trimmingCharacters(in: .whitespacesAndNewlines)
        let currentFingerprint = currentDraftFingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
        let savedFingerprint = lastSavedDraftFingerprint.trimmingCharacters(in: .whitespacesAndNewlines)

        return !projectID.isEmpty
            && projectID == loadedID
            && projectID == queuedID
            && currentVersion == queuedBase
            && !hasUnsavedChanges
            && !isManualEditing
            && !currentFingerprint.isEmpty
            && currentFingerprint == savedFingerprint
    }
}

struct ScreenplayQueuedDraftHydrationPolicy {
    static func shouldRestoreBeforeServerHydration(
        expectedAuthContext: ScreenplayStudioAuthContext,
        currentAuthContext: ScreenplayStudioAuthContext,
        selectedProjectID: String,
        queuedProjectID: String,
        queuedDraft: String,
        hasUnsavedChanges: Bool,
        isManualEditing: Bool
    ) -> Bool {
        let selectedID = selectedProjectID.trimmingCharacters(in: .whitespacesAndNewlines)
        let queuedID = queuedProjectID.trimmingCharacters(in: .whitespacesAndNewlines)
        return ScreenplayStudioAuthContextPolicy.matches(
            expected: expectedAuthContext,
            current: currentAuthContext
        ) && !selectedID.isEmpty
            && selectedID == queuedID
            && !queuedDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !hasUnsavedChanges
            && !isManualEditing
    }
}

struct ScreenplayProgrammaticDraftAutosavePolicy {
    static func shouldAutosave(
        hasSelectedProject: Bool,
        autosaveEnabled: Bool,
        hasUnsavedDraftChanges: Bool,
        isStreamingDraftPreviewActive: Bool,
        draft: String
    ) -> Bool {
        hasSelectedProject &&
            autosaveEnabled &&
            hasUnsavedDraftChanges &&
            !isStreamingDraftPreviewActive &&
            !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

struct ScreenplayDraftSaveIntent: Equatable {
    let source: String
    let notes: String

    static let autosave = ScreenplayDraftSaveIntent(source: "studio_autosave", notes: "")
    static let clementinePageWrite = ScreenplayDraftSaveIntent(
        source: "studio_clementine_page_write",
        notes: "Saved from Clementine page write"
    )
}

struct ScreenplayDraftSaveIntentPolicy {
    static func intent(
        draft: String,
        selectedProjectID: String,
        isManualDraftEditing: Bool,
        committedWrite: ScreenplayCommittedWrite?
    ) -> ScreenplayDraftSaveIntent {
        guard !isManualDraftEditing,
              let committedWrite,
              committedWrite.isAuthoritativeWrite else {
            return .autosave
        }

        let selectedProject = selectedProjectID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !selectedProject.isEmpty,
              selectedProject == committedWrite.normalizedProjectID,
              normalizedDraft(draft) == normalizedDraft(committedWrite.committedDraft) else {
            return .autosave
        }
        return .clementinePageWrite
    }

    private static func normalizedDraft(_ draft: String) -> String {
        draft
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct ScreenplayDraftSaveCompletionPolicy {
    nonisolated static func hasSameBytes(_ lhs: String, _ rhs: String) -> Bool {
        lhs.utf8.elementsEqual(rhs.utf8)
    }

    static func confirmedVersionID(in response: BackendScreenplayVersionMutationResponse,
                                   projectID: String, requestID: String, draft: String) -> String? {
        // Historical serializers use nil and empty strings for absent identifiers.
        func agrees(_ supplied: String?, with expected: String) -> Bool {
            guard let supplied, !supplied.isEmpty else { return true }
            return supplied == expected
        }
        guard let version = response.version, !version.id.isEmpty, let returned = version.draft,
              hasSameBytes(draft, returned), response.project.map({ $0.id == projectID }) ?? true,
              agrees(response.projectId, with: projectID), agrees(version.projectId, with: projectID),
              agrees(response.versionId, with: version.id), agrees(response.serverVersionId, with: version.id),
              agrees(response.project?.activeVersionId, with: version.id),
              agrees(version.clientRequestId, with: requestID) else { return nil }
        return version.id
    }

    static func hasUnsavedChanges(currentDraft: String, savedDraft: String) -> Bool {
        !hasSameBytes(currentDraft, savedDraft)
    }
}

struct ScreenplayDraftIntegrityFingerprint {
    static func value(for draft: String) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in draft.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1_099_511_628_211
        }
        return String(hash, radix: 16)
    }
}

struct ScreenplayDraftSaveCoalescingPolicy {
    nonisolated static func hasSameMetadata(
        _ a: ScreenplayDraftSaveOutboxEntry, _ b: ScreenplayDraftSaveOutboxEntry
    ) -> Bool {
        a.title == b.title && a.phase == b.phase && sameAnchors(a.studioWriteAnchors, b.studioWriteAnchors)
            && sameBindings(a.screenplayBindings, b.screenplayBindings)
    }

    nonisolated static func hasSameLinks(_ entry: ScreenplayDraftSaveOutboxEntry, as version: BackendScreenplayVersion) -> Bool {
        sameAnchors(entry.studioWriteAnchors, version.studioWriteAnchors ?? []) &&
            sameBindings(entry.screenplayBindings, version.screenplayBindings ?? [])
    }

    // A retried POST may have committed before the connection dropped. Its
    // receipt survives server-side trimming of excerpts or anchor text.
    nonisolated static func confirmsFirstSave(_ entry: ScreenplayDraftSaveOutboxEntry, version: BackendScreenplayVersion) -> Bool {
        guard entry.baseVersionId.isEmpty, !version.id.isEmpty, let draft = version.draft,
              version.projectId.map({ $0.isEmpty || $0 == entry.projectId }) ?? true,
              ScreenplayDraftSaveCompletionPolicy.hasSameBytes(entry.draft, draft) else { return false }
        if !entry.id.isEmpty, version.clientRequestId == entry.id, version.projectId == entry.projectId { return true }
        return hasSameLinks(entry, as: version)
    }

    // Foundation's ISO 8601 thread storage can drop the fractional part of
    // a write's timestamp. Two distinct full-precision dates still differ.
    nonisolated private static func sameWriteTime(_ a: Double, _ b: Double) -> Bool {
        a == b || (a / 1000).rounded(.down) * 1000 == b || (b / 1000).rounded(.down) * 1000 == a
    }

    nonisolated private static func sameAnchors(
        _ a: [BackendScreenplayWriteAnchor], _ b: [BackendScreenplayWriteAnchor]
    ) -> Bool {
        guard a.count == b.count else { return false }
        if a.isEmpty { return true }
        // Tied timestamps can reorder writes after the thread is decoded.
        return a.sorted { $0.writeId < $1.writeId }.elementsEqual(b.sorted { $0.writeId < $1.writeId }) { x, y in
            x.writeId == y.writeId && x.anchorLine == y.anchorLine && x.anchorEndLine == y.anchorEndLine &&
                (x.anchorSceneLabel ?? "") == (y.anchorSceneLabel ?? "") &&
                (x.anchorExcerpt ?? "") == (y.anchorExcerpt ?? "") &&
                (x.insertedText ?? "").utf8.elementsEqual((y.insertedText ?? "").utf8) &&
                sameWriteTime(x.updatedAt ?? 0, y.updatedAt ?? 0)
        }
    }

    // The version endpoint emits empty fields for absent links. The bridge
    // regenerates the projection clock even if every scene link is unchanged.
    nonisolated private static func sameBindings(
        _ a: [BackendScreenplayBindingRecord], _ b: [BackendScreenplayBindingRecord]
    ) -> Bool {
        a.elementsEqual(b) { x, y in
            x.draftSceneId == y.draftSceneId && x.draftLine == y.draftLine && x.draftEndLine == y.draftEndLine &&
                (x.draftSlugline ?? "") == (y.draftSlugline ?? "") &&
                (x.draftShortLabel ?? "") == (y.draftShortLabel ?? "") &&
                (x.outlineSceneId ?? "") == (y.outlineSceneId ?? "") &&
                (x.outlineSceneTitle ?? "") == (y.outlineSceneTitle ?? "") &&
                (x.outlineSceneSlugline ?? "") == (y.outlineSceneSlugline ?? "") &&
                (x.outlineBeatIds ?? []) == (y.outlineBeatIds ?? []) &&
                (x.outlineBeatLabels ?? []) == (y.outlineBeatLabels ?? []) &&
                (x.actTitle ?? "") == (y.actTitle ?? "") && (x.matchedBy ?? "") == (y.matchedBy ?? "")
        }
    }

    nonisolated static func isRestoredAutosave(
        confirmed: ScreenplayDraftSaveOutboxEntry,
        pending: ScreenplayDraftSaveOutboxEntry
    ) -> Bool {
        confirmed.source == "studio_manual" &&
            pending.source == "studio_autosave" && pending.notes.isEmpty &&
            confirmed.projectId == pending.projectId && confirmed.ownerUserId == pending.ownerUserId &&
            confirmed.offlineScopeKey == pending.offlineScopeKey &&
            confirmed.baseVersionId == pending.baseVersionId && hasSameMetadata(confirmed, pending) &&
            ScreenplayDraftSaveCompletionPolicy.hasSameBytes(confirmed.draft, pending.draft)
    }

    static func shouldCoalesce(
        activeDraft: String,
        activeSource: String,
        activeNotes: String,
        activeBaseVersionOverride: String?,
        pendingDraft: String,
        pendingSource: String,
        pendingNotes: String,
        pendingBaseVersionOverride: String?
    ) -> Bool {
        ScreenplayDraftSaveCompletionPolicy.hasSameBytes(activeDraft, pendingDraft) &&
            activeSource == pendingSource &&
            activeNotes == pendingNotes &&
            normalizedKey(activeBaseVersionOverride) == normalizedKey(pendingBaseVersionOverride)
    }

    private static func normalizedKey(_ value: String?) -> String {
        (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct ScreenplayDraftSaveRetryPolicy {
    static func shouldRetry(_ error: Error) -> Bool {
        if error is URLError { return true }
        guard let apiError = error as? BackendMemoryAPIError else { return false }
        switch apiError {
        case .invalidResponse:
            return true
        case .invalidBaseURL:
            return false
        case .server(let status, _):
            return status == 408 ||
                status == 425 ||
                status == 429 ||
                (500...599).contains(status)
        }
    }
}

struct ScreenplayCommittedDraftAdoptionPolicy {
    static func shouldAdopt(
        selectedProjectID: String,
        committedProjectID: String,
        currentDraft: String,
        previousDraft: String,
        committedDraft: String
    ) -> Bool {
        let selectedProject = selectedProjectID.trimmingCharacters(in: .whitespacesAndNewlines)
        let committedProject = committedProjectID.trimmingCharacters(in: .whitespacesAndNewlines)
        let current = normalizedDraft(currentDraft)
        let previous = normalizedDraft(previousDraft)
        let committed = normalizedDraft(committedDraft)
        guard !selectedProject.isEmpty,
              selectedProject == committedProject,
              !committed.isEmpty else {
            return false
        }
        return current == previous || current == committed
    }

    private static func normalizedDraft(_ draft: String) -> String {
        draft
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
