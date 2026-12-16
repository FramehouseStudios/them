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

/// Identity of the displayed page while the selected project is still opening.
struct ScreenplayDraftStatusScope: Equatable {
    let writer: ScreenplayStudioAuthContext
    let origin: URL
    let offlineScopeKey: String?
    let projectID: String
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

extension BackendScreenplayProjectSummary {
    var hasNoSavedVersions: Bool {
        (versions ?? []).isEmpty && (activeVersionId ?? "").isEmpty &&
            (lastVersionId ?? "").isEmpty && (versionCount ?? 0) == 0
    }

    // List rendering may use fallback versions. A save decision needs the
    // actual active page, including its text, for this project.
    func identifiesActivePage(_ version: BackendScreenplayVersion) -> Bool {
        guard let activeVersionId, !activeVersionId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              activeVersionId.utf8.elementsEqual(version.id.utf8), version.draft != nil else { return false }
        return version.projectId.map { $0.utf8.elementsEqual(id.utf8) } ?? true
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
              ScreenplayDraftSaveCompletionPolicy.hasSameBytes(draft, committedWrite.committedDraft) else {
            return .autosave
        }
        return .clementinePageWrite
    }
}

/// Two identical buffers may have different origins. Restoring a queued
/// request cancels pending observations, but must never create a second edit.
nonisolated struct ScreenplayDraftTextObservation: Equatable, Sendable {
    let text: String
    let restoringQueue: Bool

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.restoringQueue == rhs.restoringQueue && ScreenplayDraftSaveCompletionPolicy.hasSameBytes(lhs.text, rhs.text)
    }
}

struct ScreenplayDraftSaveCompletionPolicy {
    nonisolated static func hasSameBytes(_ lhs: String, _ rhs: String) -> Bool {
        lhs.utf8.elementsEqual(rhs.utf8)
    }

    // A receipt with missing or changed manuscript bytes cannot confirm the
    // request. Keep it for recovery without automatically resending that text.
    static func requireConfirmedVersionID(in response: BackendScreenplayVersionMutationResponse,
                                          projectID: String, requestID: String, draft: String) throws -> String {
        if let versionID = confirmedVersionID(in: response, projectID: projectID, requestID: requestID, draft: draft) {
            return versionID
        }
        guard let returned = response.version?.draft, hasSameBytes(draft, returned) else {
            throw BackendMemoryAPIError.server(status: 409, message: "Server did not confirm your exact text. Your local copy is retained.")
        }
        throw BackendMemoryAPIError.server(status: 502, message: "Server did not confirm this draft save. Your local copy is retained.")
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
    /// Only an already acknowledged passive save may be skipped.
    nonisolated static func isSatisfiedAutosave(draft: String, source: String, notes: String,
        baseVersion: String, confirmedDraft: String, confirmedVersion: String) -> Bool {
        let confirmed = confirmedVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        return source == "studio_autosave" && notes.isEmpty && !confirmed.isEmpty &&
            baseVersion.trimmingCharacters(in: .whitespacesAndNewlines) == confirmed &&
            ScreenplayDraftSaveCompletionPolicy.hasSameBytes(draft, confirmedDraft)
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
        guard !selectedProject.isEmpty,
              selectedProject == committedProject,
              !committedDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        return ScreenplayDraftSaveCompletionPolicy.hasSameBytes(currentDraft, previousDraft) ||
            ScreenplayDraftSaveCompletionPolicy.hasSameBytes(currentDraft, committedDraft)
    }
}
