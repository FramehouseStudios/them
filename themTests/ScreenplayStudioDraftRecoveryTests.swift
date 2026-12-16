import XCTest
import Combine
@testable import them

final class ScreenplayStudioDraftRecoveryTests: XCTestCase {
    func testRecoveryDoesNotDiscardDistinctTextWhenFingerprintsCollide() {
        store.save(ownerUserId: ownerUserID, projectId: "collision", draft: "Writer words",
                   baseVersionId: "base", dirty: true)
        let recovered = store.recoverySnapshot(ownerUserId: ownerUserID, projectId: "collision",
            serverDraft: "Server words", fingerprint: { _ in "constant" })
        XCTAssertEqual(recovered?.draft, "Writer words")
        store.savePreservedConflict(ownerUserId: ownerUserID, projectId: "collision",
            draft: "Preserved words", baseVersionId: "base")
        XCTAssertEqual(store.recoverySnapshot(ownerUserId: ownerUserID, projectId: "collision",
            serverDraft: "Server words", fingerprint: { _ in "constant" })?.draft, "Preserved words")
    }

    func testUnicodeDistinctRecoveryCopiesSurviveRelaunchAndSpecificRemoval() throws {
        let composed = "café", decomposed = "cafe\u{0301}"
        for draft in [composed, decomposed] {
            store.savePreservedConflict(ownerUserId: ownerUserID, projectId: "unicode",
                draft: draft, baseVersionId: "base", savedAt: 1)
        }
        let reopened = ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: recoveryKey)
        XCTAssertEqual(Array(try XCTUnwrap(reopened.firstPreservedConflict(ownerUserId: ownerUserID,
            projectId: "unicode")).draft.utf8), Array(composed.utf8))
        XCTAssertEqual(Array(try XCTUnwrap(reopened.nextPreservedConflict(ownerUserId: ownerUserID,
            projectId: "unicode", after: composed, savedAt: 1)).draft.utf8), Array(decomposed.utf8))
        reopened.clearPreservedConflict(ownerUserId: ownerUserID, projectId: "unicode", draft: decomposed)
        XCTAssertEqual(Array(try XCTUnwrap(reopened.firstPreservedConflict(ownerUserId: ownerUserID,
            projectId: "unicode")).draft.utf8), Array(composed.utf8))
        XCTAssertNil(reopened.nextPreservedConflict(ownerUserId: ownerUserID,
            projectId: "unicode", after: composed, savedAt: 1))
    }

    @MainActor
    func testHydrationPreservesDirtyUnicodeDistinctLocalDraft() async {
        let model = ScreenplayStudioViewModel(localDraftRecoveryStore: store)
        model.selectedProjectID = "unicode"
        model.autosaveEnabled = false
        model.applyStructuralUITestDraft("café", versionID: "base")
        model.fountainDraft = "cafe\u{0301}"
        model.noteManualDraftEdit()
        model.hydrateDraft(from: projectSummary(id: "unicode", activeVersionId: "remote",
            versions: [version(id: "remote", draft: "café")]))
        XCTAssertEqual(Array(model.fountainDraft.utf8), Array("cafe\u{0301}".utf8))
        XCTAssertTrue(model.hasUnsavedDraftChanges)
        XCTAssertNotNil(model.conflictState)
        try? await Task.sleep(nanoseconds: 1_100_000_000)
    }

    @MainActor
    func testSnapshotRestoresRawBoundaryAndUnicodeBytes() async {
        let model = ScreenplayStudioViewModel(localDraftRecoveryStore: store)
        model.selectedProjectID = "snapshot"
        model.autosaveEnabled = false
        model.applyStructuralUITestDraft("Saved draft", versionID: "base")
        let raw = "  \tINT. ROOM - NIGHT\r\n\ncafe\u{0301}\t \r\n"
        model.loadSnapshot(version(id: "historic", draft: raw))
        XCTAssertEqual(Array(model.fountainDraft.utf8), Array(raw.utf8))
        XCTAssertTrue(model.hasUnsavedDraftChanges)
        try? await Task.sleep(nanoseconds: 1_100_000_000)
    }

    func testCommittedPageCannotOverwriteByteDistinctManualEdit() {
        for edited in ["cafe\u{0301}", "café\n"] {
            XCTAssertFalse(ScreenplayCommittedDraftAdoptionPolicy.shouldAdopt(
                selectedProjectID: "project", committedProjectID: "project",
                currentDraft: edited, previousDraft: "café", committedDraft: "New page"))
        }
    }

    func testSaveConfirmationParksMissingOrChangedBytesAndKeepsMetadataChecks() throws {
        let draft = "  café\r\n"
        func requireReceipt(_ text: String?, requestID: String = "request-1") throws -> String {
            var version = ["id": "v2", "projectId": "p1", "clientRequestId": requestID]
            version["draft"] = text
            let response = try JSONDecoder().decode(BackendScreenplayVersionMutationResponse.self,
                from: JSONSerialization.data(withJSONObject: ["version": version]))
            return try ScreenplayDraftSaveCompletionPolicy.requireConfirmedVersionID(
                in: response, projectID: "p1", requestID: "request-1", draft: draft)
        }
        XCTAssertEqual(try requireReceipt(draft), "v2")
        for returned in [nil, "café", "  café\n", "  cafe\u{0301}\r\n"] as [String?] {
            XCTAssertThrowsError(try requireReceipt(returned)) { error in
                guard case BackendMemoryAPIError.server(409, _) = error else {
                    return XCTFail("A missing or altered draft must stay local for review.")
                }
                XCTAssertFalse(ScreenplayDraftSaveRetryPolicy.shouldRetry(error))
            }
        }
        XCTAssertThrowsError(try requireReceipt(draft, requestID: "other")) { error in
            XCTAssertTrue(ScreenplayDraftSaveRetryPolicy.shouldRetry(error))
        }
    }

    #if DEBUG
    @MainActor
    func testTwoVerifiedProjectChoicesCannotDetachUnassignedOpeningEdit() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: directory)
        let model = ScreenplayStudioViewModel(localDraftRecoveryStore: store, draftSaveOutbox: queue)
        model.autosaveEnabled = false
        let writer = BackendVerifiedCredentialOwner(userID: ownerUserID,
            backendOrigin: BackendAuthClient.resolvedBackendBaseURL(), sessionEpoch: 1, sessionIntentGeneration: 1)
        func project(_ id: String) throws -> BackendScreenplayProjectSummary {
            try JSONDecoder().decode(BackendScreenplayProjectSummary.self, from:
                JSONSerialization.data(withJSONObject: ["id": id, "title": "Sketch", "versions": []]))
        }
        model.hydrateDraft(from: try project(""))
        let words = "The unassigned page.  \r\n"
        model.publishNativeEditorDraft(words)
        model.noteManualDraftEdit()

        for id in ["first", "second"] {
            let detail = try project(id)
            model.selectedProjectID = id
            var opened = false
            if model.debugBindProject(id, owner: writer) {
                model.selectedProject = detail
                opened = await model.hydrateDraftRestoringQueuedSaves(from: detail)
            }
            XCTAssertFalse(opened, id)
            XCTAssertNil(model.debugBoundProjectID, id)
            XCTAssertNil(model.selectedProject, id)
            XCTAssertTrue(model.selectedProjectID.isEmpty, id)
            XCTAssertTrue(model.debugLoadedDraftProjectID.isEmpty, id)
            XCTAssertEqual(Data(model.fountainDraft.utf8), Data(words.utf8), id)
            XCTAssertTrue(model.hasUnsavedDraftChanges, id)
            XCTAssertEqual(model.autosaveStatusText, "Create project to save", id)
        }

        // An untouched opening page can bind. Its first edit may land before
        // the outbox read returns, while the named page has not loaded yet.
        let opening = ScreenplayStudioViewModel(localDraftRecoveryStore: store, draftSaveOutbox: queue)
        opening.autosaveEnabled = false
        opening.hydrateDraft(from: try project(""))
        opening.publishNativeEditorDraft("An untouched opening page.\n")
        opening.selectedProjectID = "first"
        XCTAssertTrue(opening.debugBindProject("first", owner: writer))
        opening.selectedProject = try project("first")
        XCTAssertEqual(opening.debugBoundProjectID, "first")
        opening.publishNativeEditorDraft(words)
        opening.noteManualDraftEdit()
        let restored = await opening.restorePendingDraftSaveBeforeProjectHydration()
        XCTAssertFalse(restored)
        XCTAssertNil(opening.debugBoundProjectID)
        XCTAssertNil(opening.selectedProject)
        XCTAssertTrue(opening.selectedProjectID.isEmpty)
        opening.selectedProjectID = "second"
        XCTAssertFalse(opening.debugBindProject("second", owner: writer))
        XCTAssertNil(opening.debugBoundProjectID)
        XCTAssertTrue(opening.selectedProjectID.isEmpty)
        XCTAssertEqual(Data(opening.fountainDraft.utf8), Data(words.utf8))
        XCTAssertTrue(opening.hasUnsavedDraftChanges)

        let entries = try await queue.entriesForTesting()
        XCTAssertTrue(entries.isEmpty)
        XCTAssertTrue(store.scoped(to: writer.offlineStorageKey).payloads(ownerUserId: ownerUserID).isEmpty)
    }
    #endif

    @MainActor
    func testExplicitLoadServerChoiceAllowsNormalLiveFollowingAgain() async {
        let model = ScreenplayStudioViewModel(localDraftRecoveryStore: store)
        model.selectedProjectID = "resolved-choice"
        let owner = BackendAuthClient.currentAuthSessionState().user?.userId ?? ""
        store.savePreservedConflict(ownerUserId: owner, projectId: model.selectedProjectID,
            draft: "Earlier unrelated edit", baseVersionId: "earlier")
        model.fountainDraft = "Writer draft"
        model.hasUnsavedDraftChanges = true
        model.conflictState = ScreenplayStudioViewModel.SaveConflictState(
            projectId: model.selectedProjectID, baseVersionId: "base", serverVersionId: "remote",
            serverDraft: "Chosen server draft", serverDraftExcerpt: "Chosen server draft",
            serverUpdatedAt: 1
        )

        model.applyServerVersionFromConflict()
        XCTAssertNil(model.conflictState)
        XCTAssertEqual(model.fountainDraft, "Chosen server draft")
        XCTAssertEqual(model.recoveryCandidate?.draft, "Earlier unrelated edit")
        XCTAssertEqual(model.latestVersionID, "remote")
        XCTAssertFalse(model.hasUnsavedDraftChanges)
        XCTAssertTrue(model.applyRemoteLiveDraft("Next live revision",
            projectID: model.selectedProjectID, sourceDeviceID: "other-device"))
        model.adoptRemoteLiveVersion("next", projectID: model.selectedProjectID,
                                    draftChecksum: LiveDraftText.checksum("Next live revision"))
        XCTAssertEqual(model.latestVersionID, "next")
        XCTAssertFalse(model.hasUnsavedDraftChanges)
        try? await Task.sleep(nanoseconds: 1_100_000_000)
    }

    @MainActor
    func testRemoteLiveDraftCannotDismissAnUnresolvedWriterChoice() async {
        let model = ScreenplayStudioViewModel(localDraftRecoveryStore: store)
        let local = "INT. ROOM - NIGHT\n\nThe writer's offline words.\n"
        let conflict = ScreenplayStudioViewModel.SaveConflictState(
            projectId: "pending-choice", baseVersionId: "base", serverVersionId: "remote",
            serverDraft: "Collaborator revision", serverDraftExcerpt: "Collaborator revision",
            serverUpdatedAt: 1
        )
        model.selectedProjectID = conflict.projectId
        model.fountainDraft = local
        model.hasUnsavedDraftChanges = true
        model.conflictState = conflict
        model.autosaveStatusText = "Conflict detected"

        XCTAssertFalse(model.applyRemoteLiveDraft(conflict.serverDraft,
            projectID: conflict.projectId, sourceDeviceID: "other-device"))
        XCTAssertEqual(model.fountainDraft, local)
        XCTAssertEqual(model.conflictState, conflict)
        XCTAssertTrue(model.hasUnsavedDraftChanges)
        XCTAssertEqual(model.autosaveStatusText, "Conflict detected")
        try? await Task.sleep(nanoseconds: 1_100_000_000)
    }

    @MainActor
    func testRemoteVersionReceiptCannotResolveConflictEvenWhenTextMatches() async {
        let model = ScreenplayStudioViewModel(localDraftRecoveryStore: store)
        let local = "INT. ROOM - NIGHT\n\nThe writer's offline words."
        let conflict = ScreenplayStudioViewModel.SaveConflictState(
            projectId: "pending-receipt-choice", baseVersionId: "base", serverVersionId: "remote",
            serverDraft: local, serverDraftExcerpt: local, serverUpdatedAt: 1
        )
        model.selectedProjectID = conflict.projectId
        model.fountainDraft = local
        model.latestVersionID = "base"
        model.hasUnsavedDraftChanges = true
        model.conflictState = conflict
        model.autosaveStatusText = "Conflict detected"
        let owner = BackendAuthClient.currentAuthSessionState().user?.userId ?? ""
        store.save(ownerUserId: owner, projectId: conflict.projectId, draft: local,
                   baseVersionId: "base", dirty: true)

        model.adoptRemoteLiveVersion("remote", projectID: conflict.projectId,
                                    draftChecksum: LiveDraftText.checksum(local))
        XCTAssertEqual(model.latestVersionID, "base")
        XCTAssertEqual(model.conflictState, conflict)
        XCTAssertTrue(model.hasUnsavedDraftChanges)
        XCTAssertEqual(model.autosaveStatusText, "Conflict detected")
        XCTAssertEqual(store.payloads(ownerUserId: owner)[conflict.projectId]?["draft"] as? String, local)
        try? await Task.sleep(nanoseconds: 1_100_000_000)
    }

    @MainActor
    func testBridgeVersionHintCannotRetireRestoredWriterTextBeforeCompetingHydration() async throws {
        // Reuse 0c1afb1's actual-model authority regression at this earlier
        // boundary, without importing the later retention/product stack.
        let projectID = "project-restored-authority"
        let owner = BackendAuthClient.currentAuthSessionState().user?.userId ?? ""
        let writerDraft = "INT. ROOM - NIGHT\n\nThe writer's exact recovered words."
        let model = ScreenplayStudioViewModel(localDraftRecoveryStore: store)
        model.autosaveEnabled = false
        model.selectedProjectID = projectID
        model.applyStructuralUITestDraft("Earlier saved page", versionID: "server-v1")
        store.save(ownerUserId: owner, projectId: projectID, draft: writerDraft,
                   baseVersionId: "server-v1", dirty: true, savedAt: 100)
        model.recoveryCandidate = .init(projectId: projectID, draft: writerDraft,
            baseVersionId: "server-v1", savedAt: 100, isPreservedConflict: false)
        model.restoreDraftFromRecovery()
        XCTAssertEqual(model.fountainDraft, writerDraft)
        XCTAssertTrue(model.hasUnsavedDraftChanges)
        XCTAssertTrue(model.isManualDraftEditing, "The writer's recovery choice must retain manual-edit authority.")

        XCTAssertFalse(model.adoptSavedPageWriteVersionIfNeeded(projectID: projectID,
            versionID: "collaborator-version", committedDraft: writerDraft),
            "A preferred-version hint is not a receipt for restored writer words.")
        XCTAssertEqual(model.latestVersionID, "server-v1")
        XCTAssertTrue(model.hasUnsavedDraftChanges)
        XCTAssertEqual(store.payloads(ownerUserId: owner)[projectID]?["baseVersionId"] as? String, "server-v1")

        let data = try JSONSerialization.data(withJSONObject: ["id": projectID, "title": "Script",
            "activeVersionId": "collaborator-version", "versions": [["id": "collaborator-version",
                "draft": "Other device words", "updatedAt": 300]]])
        model.hydrateDraft(from: try JSONDecoder().decode(BackendScreenplayProjectSummary.self, from: data))
        XCTAssertEqual(model.fountainDraft, writerDraft)
        XCTAssertEqual(model.conflictState?.serverVersionId, "collaborator-version")
        XCTAssertTrue(model.hasUnsavedDraftChanges)
    }

    @MainActor
    func testBridgeVersionHintRequiresUncontestedGeneratedPage() async {
        let model = ScreenplayStudioViewModel(localDraftRecoveryStore: store)
        model.autosaveEnabled = false
        model.selectedProjectID = "project-page-ack"
        model.applyStructuralUITestDraft("Earlier saved page", versionID: "base")
        model.fountainDraft = "Generated page"
        model.hasUnsavedDraftChanges = true
        XCTAssertTrue(model.adoptSavedPageWriteVersionIfNeeded(projectID: "project-page-ack",
            versionID: "confirmed-page", committedDraft: "Generated page"))
        XCTAssertEqual(model.latestVersionID, "confirmed-page")
        XCTAssertFalse(model.hasUnsavedDraftChanges)

        let conflict = ScreenplayStudioViewModel.SaveConflictState(projectId: "project-page-ack",
            baseVersionId: "confirmed-page", serverVersionId: "other-device",
            serverDraft: "Other device words", serverDraftExcerpt: "Other device words", serverUpdatedAt: 300)
        model.conflictState = conflict
        model.hasUnsavedDraftChanges = true
        XCTAssertFalse(model.adoptSavedPageWriteVersionIfNeeded(projectID: "project-page-ack",
            versionID: "late-hint", committedDraft: "Generated page"))
        XCTAssertEqual(model.latestVersionID, "confirmed-page")
        XCTAssertEqual(model.conflictState, conflict)
        XCTAssertTrue(model.hasUnsavedDraftChanges)
    }

    func test_queuedDraftHydratesBeforeServerAndOnlyForItsOwnCleanProject() {
        let auth = ScreenplayStudioAuthContext(userID: "user-recovery", sessionIntentGeneration: 7)
        XCTAssertTrue(ScreenplayQueuedDraftHydrationPolicy.shouldRestoreBeforeServerHydration(
            expectedAuthContext: auth,
            currentAuthContext: auth,
            selectedProjectID: " project-1 ",
            queuedProjectID: "project-1",
            queuedDraft: "INT. ROOM - NIGHT\n\nRecovered writer text.",
            hasUnsavedChanges: false,
            isManualEditing: false
        ))

        XCTAssertFalse(ScreenplayQueuedDraftHydrationPolicy.shouldRestoreBeforeServerHydration(
            expectedAuthContext: auth,
            currentAuthContext: auth,
            selectedProjectID: "project-2",
            queuedProjectID: "project-1",
            queuedDraft: "Recovered writer text.",
            hasUnsavedChanges: false,
            isManualEditing: false
        ))
        XCTAssertFalse(ScreenplayQueuedDraftHydrationPolicy.shouldRestoreBeforeServerHydration(
            expectedAuthContext: auth,
            currentAuthContext: auth,
            selectedProjectID: "project-1",
            queuedProjectID: "project-1",
            queuedDraft: "Recovered writer text.",
            hasUnsavedChanges: true,
            isManualEditing: true
        ))
    }

    func test_queuedDraftHydrationRejectsOwnerOrSessionChangesDuringLookup() {
        let expected = ScreenplayStudioAuthContext(userID: "user-recovery", sessionIntentGeneration: 7)
        for current in [
            ScreenplayStudioAuthContext(userID: "another-user", sessionIntentGeneration: 7),
            ScreenplayStudioAuthContext(userID: "user-recovery", sessionIntentGeneration: 8),
            ScreenplayStudioAuthContext(userID: "", sessionIntentGeneration: 8),
        ] {
            XCTAssertFalse(ScreenplayQueuedDraftHydrationPolicy.shouldRestoreBeforeServerHydration(
                expectedAuthContext: expected,
                currentAuthContext: current,
                selectedProjectID: "project-1",
                queuedProjectID: "project-1",
                queuedDraft: "Private queued writer text.",
                hasUnsavedChanges: false,
                isManualEditing: false
            ), "An awaited queue result cannot be applied under another account or sign-in intent.")
        }
    }

    func test_queuedDraftAdoptionRestoresOnlyWhenEditorStillMatchesItsBase() {
        XCTAssertTrue(ScreenplayQueuedDraftAdoptionPolicy.shouldAdopt(
            selectedProjectID: " project-1 ",
            loadedProjectID: "project-1",
            latestVersionID: "version-4",
            queuedProjectID: "project-1",
            queuedBaseVersionID: "version-4",
            hasUnsavedChanges: false,
            isManualEditing: false,
            currentDraftFingerprint: "same-draft",
            lastSavedDraftFingerprint: "same-draft"
        ))

        XCTAssertFalse(ScreenplayQueuedDraftAdoptionPolicy.shouldAdopt(
            selectedProjectID: "project-1",
            loadedProjectID: "project-1",
            latestVersionID: "version-5",
            queuedProjectID: "project-1",
            queuedBaseVersionID: "version-4",
            hasUnsavedChanges: false,
            isManualEditing: false,
            currentDraftFingerprint: "same-draft",
            lastSavedDraftFingerprint: "same-draft"
        ), "A queued save based on an older server version must not replace the current editor silently.")

        XCTAssertFalse(ScreenplayQueuedDraftAdoptionPolicy.shouldAdopt(
            selectedProjectID: "project-1",
            loadedProjectID: "project-1",
            latestVersionID: "version-4",
            queuedProjectID: "project-1",
            queuedBaseVersionID: "version-4",
            hasUnsavedChanges: true,
            isManualEditing: true,
            currentDraftFingerprint: "writer-edit",
            lastSavedDraftFingerprint: "same-draft"
        ), "A newer in-editor writer edit must outrank an older queued draft.")

        XCTAssertFalse(ScreenplayQueuedDraftAdoptionPolicy.shouldAdopt(
            selectedProjectID: "project-2",
            loadedProjectID: "project-2",
            latestVersionID: "version-4",
            queuedProjectID: "project-1",
            queuedBaseVersionID: "version-4",
            hasUnsavedChanges: false,
            isManualEditing: false,
            currentDraftFingerprint: "same-draft",
            lastSavedDraftFingerprint: "same-draft"
        ), "A queue entry from another project must never be applied to the selected editor.")
    }

    private let defaultsSuiteName = "io.them.ScreenplayStudioDraftRecoveryTests"
    private let recoveryKey = "screenplay.studio.localDraftRecovery.tests"
    private let ownerUserID = "user-recovery"
    private var defaults: UserDefaults!
    private var store: ScreenplayLocalDraftRecoveryStore!

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: defaultsSuiteName)!
        defaults.removePersistentDomain(forName: defaultsSuiteName)
        store = ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: recoveryKey)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: defaultsSuiteName)
        store = nil
        defaults = nil
        super.tearDown()
    }

    func testNavigatorRootUsesDedicatedApplicationSupportFolderOnMacOS() {
        let applicationSupport = URL(fileURLWithPath: "/tmp/io-them-application-support", isDirectory: true)
        let documents = URL(fileURLWithPath: "/tmp/io-them-documents", isDirectory: true)
        let temporary = URL(fileURLWithPath: "/tmp", isDirectory: true)

        XCTAssertEqual(
            ScreenplayNavigatorRootPolicy.preferredRootURL(
                isMacOS: true,
                applicationSupportURL: applicationSupport,
                documentsURL: documents,
                temporaryURL: temporary
            ),
            applicationSupport
                .appendingPathComponent("io.them", isDirectory: true)
                .appendingPathComponent("Screenplays", isDirectory: true)
        )
    }

    func testNavigatorRootKeepsTheAppDocumentsFolderOnIOS() {
        let applicationSupport = URL(fileURLWithPath: "/tmp/io-them-application-support", isDirectory: true)
        let documents = URL(fileURLWithPath: "/tmp/io-them-documents", isDirectory: true)

        XCTAssertEqual(
            ScreenplayNavigatorRootPolicy.preferredRootURL(
                isMacOS: false,
                applicationSupportURL: applicationSupport,
                documentsURL: documents,
                temporaryURL: URL(fileURLWithPath: "/tmp", isDirectory: true)
            ),
            documents
        )
    }

    func testSaveWritesLocalRecoverySnapshot() {
        let draft = """
        INT. MOTEL ROOM - NIGHT

        CLEMENTINE watches the rain make tiny rivers down the glass.
        """

        store.save(
            ownerUserId: ownerUserID,
            projectId: " project-recovery ",
            draft: draft,
            baseVersionId: "version-before-edit",
            dirty: true,
            savedAt: 1_700_000_000
        )

        let payload = store.payloads(ownerUserId: ownerUserID)["project-recovery"]
        XCTAssertEqual(payload?["draft"] as? String, draft)
        XCTAssertEqual(payload?["baseVersionId"] as? String, "version-before-edit")
        XCTAssertEqual(payload?["dirty"] as? Bool, true)
        XCTAssertEqual(payload?["savedAt"] as? TimeInterval, 1_700_000_000)
    }

    func testClearRemovesOnlyRequestedProjectRecoverySnapshot() {
        store.save(ownerUserId: ownerUserID, projectId: "project-a", draft: "A", baseVersionId: "v-a", dirty: true)
        store.save(ownerUserId: ownerUserID, projectId: "project-b", draft: "B", baseVersionId: "v-b", dirty: true)

        store.clear(ownerUserId: ownerUserID, projectId: " project-a ")

        let payloads = store.payloads(ownerUserId: ownerUserID)
        XCTAssertNil(payloads["project-a"])
        XCTAssertEqual(payloads["project-b"]?["draft"] as? String, "B")
    }

    func testRecoverySnapshotPreservesUnsavedDraftBasedOnCurrentServerVersion() {
        store.save(
            ownerUserId: ownerUserID,
            projectId: "project-recovery",
            draft: "INT. MOTEL ROOM - NIGHT\n\nShe adds the line she cannot forget.",
            baseVersionId: "server-current",
            dirty: true,
            savedAt: 1_700_000_123
        )

        let snapshot = store.recoverySnapshot(
            ownerUserId: ownerUserID,
            projectId: "project-recovery",
            serverDraft: "INT. MOTEL ROOM - NIGHT",
            fingerprint: stableFingerprint
        )

        XCTAssertEqual(snapshot?.projectId, "project-recovery")
        XCTAssertEqual(snapshot?.baseVersionId, "server-current")
        XCTAssertEqual(snapshot?.savedAt, 1_700_000_123)
        XCTAssertEqual(snapshot?.draft, "INT. MOTEL ROOM - NIGHT\n\nShe adds the line she cannot forget.")
    }

    func testRecoverySnapshotClearsWhenStoredDraftMatchesServerDraft() {
        store.save(
            ownerUserId: ownerUserID,
            projectId: "project-recovery",
            draft: "INT. MOTEL ROOM - NIGHT",
            baseVersionId: "server-current",
            dirty: true,
            savedAt: 1_700_000_123
        )

        let snapshot = store.recoverySnapshot(
            ownerUserId: ownerUserID,
            projectId: "project-recovery",
            serverDraft: "INT. MOTEL ROOM - NIGHT",
            fingerprint: stableFingerprint
        )

        XCTAssertNil(snapshot)
        XCTAssertNil(store.payloads(ownerUserId: ownerUserID)["project-recovery"])
    }

    func testPreservedLiveSyncConflictSurvivesRemoteRecoveryWritesAndStoreReinitialization() {
        let local = "INT. DINER - NIGHT\n\nShe waits.\n\nA phone BUZZES."
        let remote = "INT. DINER - NIGHT\n\nShe waits."
        store.save(
            ownerUserId: ownerUserID,
            projectId: "project-recovery",
            draft: local,
            baseVersionId: "version-before-edit",
            dirty: true,
            savedAt: 1_700_000_123
        )

        store.savePreservedConflict(
            ownerUserId: ownerUserID,
            projectId: "project-recovery",
            draft: local,
            baseVersionId: "version-before-edit",
            savedAt: 1_700_000_123
        )
        // The normal live-sync debounce is allowed to persist and later mark
        // the remote text clean, but it must not replace the separate copy.
        store.save(
            ownerUserId: ownerUserID,
            projectId: "project-recovery",
            draft: remote,
            baseVersionId: "version-remote",
            dirty: false,
            savedAt: 1_700_000_456
        )

        let relaunchedStore = ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: recoveryKey)
        let snapshot = relaunchedStore.recoverySnapshot(
            ownerUserId: ownerUserID,
            projectId: "project-recovery",
            serverDraft: remote,
            fingerprint: stableFingerprint
        )

        XCTAssertEqual(snapshot?.draft, local)
        XCTAssertEqual(snapshot?.baseVersionId, "version-before-edit")
        XCTAssertEqual(snapshot?.savedAt, 1_700_000_123)
        XCTAssertEqual(snapshot?.isPreservedConflict, true)
    }

    func testRemoteVersionConfirmationClearsOrdinaryDraftButKeepsPreservedConflict() {
        let local = "INT. DINER - NIGHT\n\nShe waits.\n\nA phone BUZZES."
        let remote = "INT. DINER - NIGHT\n\nShe waits."
        store.save(
            ownerUserId: ownerUserID,
            projectId: "project-recovery",
            draft: local,
            baseVersionId: "version-before-edit",
            dirty: true,
            savedAt: 1_700_000_123
        )
        store.savePreservedConflict(
            ownerUserId: ownerUserID,
            projectId: "project-recovery",
            draft: local,
            baseVersionId: "version-before-edit",
            savedAt: 1_700_000_123
        )

        // The remote live draft is written to the ordinary cache, then its
        // server version is acknowledged. That acknowledgement must not erase
        // the different local recovery copy.
        store.save(
            ownerUserId: ownerUserID,
            projectId: "project-recovery",
            draft: remote,
            baseVersionId: "version-remote",
            dirty: true,
            savedAt: 1_700_000_456
        )
        store.clearOrdinaryDraft(ownerUserId: ownerUserID, projectId: "project-recovery")

        let relaunchedStore = ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: recoveryKey)
        let snapshot = relaunchedStore.recoverySnapshot(
            ownerUserId: ownerUserID,
            projectId: "project-recovery",
            serverDraft: remote,
            fingerprint: stableFingerprint
        )

        XCTAssertEqual(snapshot?.draft, local)
        XCTAssertEqual(snapshot?.baseVersionId, "version-before-edit")
        XCTAssertEqual(snapshot?.isPreservedConflict, true)
        let payload = relaunchedStore.payloads(ownerUserId: ownerUserID)["project-recovery"]
        XCTAssertNil(payload?["draft"])
        XCTAssertNotNil(payload?["preservedConflicts"])
    }

    func testSuccessivePreservedConflictsSurviveAcknowledgementAndAreRecoverableInOrder() {
        let remote = "INT. DINER - NIGHT\n\nShe waits."
        let first = remote + "\n\nA phone BUZZES."
        let second = first + "\n\nShe lets it ring."

        store.savePreservedConflict(
            ownerUserId: ownerUserID,
            projectId: "project-recovery",
            draft: first,
            baseVersionId: "version-before-first-conflict",
            savedAt: 1_700_000_123
        )
        store.savePreservedConflict(
            ownerUserId: ownerUserID,
            projectId: "project-recovery",
            draft: second,
            baseVersionId: "version-before-second-conflict",
            savedAt: 1_700_000_456
        )

        // A remote save acknowledgement may clear the ordinary recovery slot,
        // but must not erase either local conflict snapshot.
        store.save(
            ownerUserId: ownerUserID,
            projectId: "project-recovery",
            draft: remote,
            baseVersionId: "version-remote",
            dirty: true,
            savedAt: 1_700_000_789
        )
        store.clearOrdinaryDraft(ownerUserId: ownerUserID, projectId: "project-recovery")

        let relaunchedStore = ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: recoveryKey)
        let firstSnapshot = relaunchedStore.recoverySnapshot(
            ownerUserId: ownerUserID,
            projectId: "project-recovery",
            serverDraft: remote,
            fingerprint: stableFingerprint
        )
        XCTAssertEqual(firstSnapshot?.draft, first)
        XCTAssertEqual(firstSnapshot?.baseVersionId, "version-before-first-conflict")

        let secondSnapshot = relaunchedStore.nextPreservedConflict(
            ownerUserId: ownerUserID,
            projectId: "project-recovery",
            after: first,
            savedAt: 1_700_000_123
        )
        XCTAssertEqual(secondSnapshot?.draft, second)
        XCTAssertEqual(secondSnapshot?.baseVersionId, "version-before-second-conflict")

        // Choosing the second snapshot replaces the ordinary editing slot,
        // not the protected history. Both remain recoverable until the writer
        // explicitly saves a chosen draft or discards the recovery copies.
        relaunchedStore.save(
            ownerUserId: ownerUserID,
            projectId: "project-recovery",
            draft: second,
            baseVersionId: "version-before-second-conflict",
            dirty: true,
            savedAt: 1_700_000_999
        )
        relaunchedStore.clearOrdinaryDraft(ownerUserId: ownerUserID, projectId: "project-recovery")
        let afterSecondAcknowledgement = relaunchedStore.recoverySnapshot(
            ownerUserId: ownerUserID,
            projectId: "project-recovery",
            serverDraft: remote,
            fingerprint: stableFingerprint
        )
        XCTAssertEqual(afterSecondAcknowledgement?.draft, first)
        XCTAssertEqual(
            relaunchedStore.nextPreservedConflict(
                ownerUserId: ownerUserID,
                projectId: "project-recovery",
                after: first,
                savedAt: 1_700_000_123
            )?.draft,
            second
        )
    }

    func testLegacySingleConflictMigratesWithoutDroppingWhenAnotherConflictArrives() {
        let ownerKey = ScreenplayOwnerScopedStoragePolicy.storageKey(
            baseKey: recoveryKey,
            ownerUserID: ownerUserID
        )
        let legacyDraft = "INT. DINER - NIGHT\n\nShe waits."
        let nextDraft = legacyDraft + "\n\nA phone BUZZES."
        defaults.set([
            "project-recovery": [
                "preservedConflict": [
                    "draft": legacyDraft,
                    "baseVersionId": "legacy-base",
                    "dirty": true,
                    "savedAt": 1_700_000_123,
                ],
            ],
        ], forKey: ownerKey)

        store.savePreservedConflict(
            ownerUserId: ownerUserID,
            projectId: "project-recovery",
            draft: nextDraft,
            baseVersionId: "new-base",
            savedAt: 1_700_000_456
        )

        let payload = store.payloads(ownerUserId: ownerUserID)["project-recovery"]
        let conflicts = payload?["preservedConflicts"] as? [[String: Any]]
        XCTAssertEqual(conflicts?.count, 2)
        XCTAssertNil(payload?["preservedConflict"])
        XCTAssertEqual(
            store.firstPreservedConflict(ownerUserId: ownerUserID, projectId: "project-recovery")?.draft,
            legacyDraft
        )
        XCTAssertEqual(
            store.nextPreservedConflict(
                ownerUserId: ownerUserID,
                projectId: "project-recovery",
                after: legacyDraft,
                savedAt: 1_700_000_123
            )?.draft,
            nextDraft
        )
    }

    @MainActor
    func testRecoveryButtonsDismissOnlyTheDisplayedCopyAndKeepNewerEdit() throws {
        let owner = BackendAuthClient.currentAuthSessionState().user?.userId ?? ""
        for discard in [true, false] {
            let id = UUID().uuidString
            let model = ScreenplayStudioViewModel(localDraftRecoveryStore: store)
            model.autosaveEnabled = false
            model.selectedProjectID = id
            model.applyStructuralUITestDraft("Seed", versionID: "v1")
            let displayed = "Caf\u{e9}\n", other = "Cafe\u{301}\n"
            for draft in [displayed, other] {
                store.savePreservedConflict(ownerUserId: owner, projectId: id, draft: draft, baseVersionId: "v1", savedAt: 1)
            }
            model.recoveryCandidate = .init(projectId: id, draft: displayed, baseVersionId: "v1", savedAt: 1, isPreservedConflict: true)
            model.fountainDraft = "A newer local edit.\r\n"
            model.noteManualDraftEdit()
            let revision = try XCTUnwrap(store.dirtyOrdinarySnapshot(ownerUserId: owner, projectId: id)?.localEditRevision)
            let oldAction = try XCTUnwrap(model.recoveryCandidate)
            if discard { model.discardLocalRecoveryCopy() } else { model.keepServerDraft() }
            model.discardLocalRecoveryCopy(oldAction)
            model.restoreDraftFromRecovery(oldAction)
            XCTAssertEqual(model.fountainDraft, "A newer local edit.\r\n")
            let reopened = ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: recoveryKey)
            XCTAssertEqual(reopened.dirtyOrdinarySnapshot(ownerUserId: owner, projectId: id)?.localEditRevision, revision)
            XCTAssertEqual(reopened.dirtyOrdinarySnapshot(ownerUserId: owner, projectId: id)?.draft, "A newer local edit.\r\n")
            XCTAssertEqual(reopened.firstPreservedConflict(ownerUserId: owner, projectId: id)?.draft.data(using: .utf8), Data(other.utf8))
            XCTAssertEqual(model.recoveryCandidate?.draft.data(using: .utf8), Data(other.utf8))
        }
    }

    @MainActor
    func testRecoveringOneCopyProtectsDisplacedWriterEditAndRejectsStaleChoice() {
        let owner = BackendAuthClient.currentAuthSessionState().user?.userId ?? ""
        let id = UUID().uuidString
        let model = ScreenplayStudioViewModel(localDraftRecoveryStore: store)
        model.autosaveEnabled = false
        model.selectedProjectID = id
        model.applyStructuralUITestDraft("Seed", versionID: "v1")
        model.preserveLocalDraftForLiveSyncRecovery("Earlier", projectID: id)
        model.fountainDraft = "Writer's newer words\n"
        model.noteManualDraftEdit()
        model.restoreDraftFromRecovery()
        XCTAssertEqual(model.fountainDraft, "Earlier")
        XCTAssertEqual(store.nextPreservedConflict(ownerUserId: owner, projectId: id, after: "Earlier",
            savedAt: store.firstPreservedConflict(ownerUserId: owner, projectId: id)?.savedAt ?? 0)?.draft, "Writer's newer words\n")
        model.recoveryCandidate = .init(projectId: id, draft: "Earlier", baseVersionId: "v1", savedAt: 1, isPreservedConflict: false)
        model.fountainDraft = "Newer still"
        model.noteManualDraftEdit()
        model.restoreDraftFromRecovery()
        XCTAssertEqual(model.fountainDraft, "Newer still")
        XCTAssertEqual(store.dirtyOrdinarySnapshot(ownerUserId: owner, projectId: id)?.draft, "Newer still")
    }

    @MainActor
    func testViewModelAdvancesRecoveryWithoutDeletingEarlierUnresolvedDrafts() async {
        let projectID = "project-successive-live-conflicts-\(UUID().uuidString)"
        let authOwnerID = BackendAuthClient.currentAuthSessionState().user?.userId ?? ""
        let first = "INT. DINER - NIGHT\n\nShe waits."
        let second = first + "\n\nA phone BUZZES."
        let model = ScreenplayStudioViewModel(localDraftRecoveryStore: store)
        model.selectedProjectID = projectID
        model.fountainDraft = first

        model.preserveLocalDraftForLiveSyncRecovery(first, projectID: projectID)
        model.preserveLocalDraftForLiveSyncRecovery(second, projectID: projectID)
        XCTAssertEqual(model.recoveryCandidate?.draft, first)

        model.restoreDraftFromRecovery()
        XCTAssertEqual(model.fountainDraft, first)
        XCTAssertEqual(model.recoveryCandidate?.draft, second)

        model.restoreDraftFromRecovery()
        XCTAssertEqual(model.fountainDraft, second)
        XCTAssertNil(model.recoveryCandidate)

        let archived = store.firstPreservedConflict(ownerUserId: authOwnerID, projectId: projectID)
        XCTAssertEqual(archived?.draft, first)
        XCTAssertEqual(
            store.nextPreservedConflict(
                ownerUserId: authOwnerID,
                projectId: projectID,
                after: first,
                savedAt: archived?.savedAt ?? 0
            )?.draft,
            second
        )
        // Let the editor's debounced draft observer drain before this test's
        // temporary ViewModel is released.
        try? await Task.sleep(nanoseconds: 1_100_000_000)
    }

    @MainActor
    func testLiveSyncVersionAdoptionKeepsExactLocalDraftAvailableToRecover() async {
        let local = "INT. DINER - NIGHT\n\nShe waits.\n\nA phone BUZZES."
        let remote = "INT. DINER - NIGHT\n\nShe waits."
        let projectID = "project-live-sync-recovery-\(UUID().uuidString)"
        let authOwnerID = BackendAuthClient.currentAuthSessionState().user?.userId ?? ""
        let model = ScreenplayStudioViewModel(localDraftRecoveryStore: store)
        model.selectedProjectID = projectID
        model.fountainDraft = local
        model.preserveLocalDraftForLiveSyncRecovery(local, projectID: projectID)

        XCTAssertTrue(model.applyRemoteLiveDraft(remote, projectID: projectID, sourceDeviceID: "other-device"))
        try? await Task.sleep(nanoseconds: 1_100_000_000)
        model.adoptRemoteLiveVersion(
            "version-remote",
            projectID: projectID,
            draftChecksum: LiveDraftText.checksum(remote)
        )

        XCTAssertEqual(model.fountainDraft, remote)
        XCTAssertEqual(model.recoveryCandidate?.draft, local)
        XCTAssertEqual(model.recoveryCandidate?.baseVersionId, "")
        XCTAssertEqual(model.recoveryCandidate?.isPreservedConflict, true)

        let relaunchedStore = ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: recoveryKey)
        let relaunchedSnapshot = relaunchedStore.recoverySnapshot(
            ownerUserId: authOwnerID,
            projectId: projectID,
            serverDraft: remote,
            fingerprint: stableFingerprint
        )
        XCTAssertEqual(relaunchedSnapshot?.draft, local)
        XCTAssertEqual(relaunchedSnapshot?.isPreservedConflict, true)

        model.restoreDraftFromRecovery()
        XCTAssertEqual(model.fountainDraft, local)
        XCTAssertNil(model.recoveryCandidate)
    }

    func testPreservedLiveSyncConflictCanBeResolvedWithoutLeavingFalseRecovery() {
        let local = "Local unsaved scene"
        store.savePreservedConflict(
            ownerUserId: ownerUserID,
            projectId: "project-recovery",
            draft: local,
            baseVersionId: "version-before-edit"
        )
        store.save(
            ownerUserId: ownerUserID,
            projectId: "project-recovery",
            draft: local,
            baseVersionId: "version-before-edit",
            dirty: true
        )
        store.clearPreservedConflict(ownerUserId: ownerUserID, projectId: "project-recovery")

        let snapshot = store.recoverySnapshot(
            ownerUserId: ownerUserID,
            projectId: "project-recovery",
            serverDraft: local,
            fingerprint: stableFingerprint
        )

        XCTAssertNil(snapshot)
    }

    func testRecoverySnapshotsAreIsolatedByAuthenticatedOwner() {
        store.save(
            ownerUserId: "user-a",
            projectId: "shared-project-id",
            draft: "A private draft",
            baseVersionId: "version-a",
            dirty: true
        )
        store.save(
            ownerUserId: "user-b",
            projectId: "shared-project-id",
            draft: "B private draft",
            baseVersionId: "version-b",
            dirty: true
        )

        XCTAssertEqual(
            store.payloads(ownerUserId: "user-a")["shared-project-id"]?["draft"] as? String,
            "A private draft"
        )
        XCTAssertEqual(
            store.payloads(ownerUserId: "user-b")["shared-project-id"]?["draft"] as? String,
            "B private draft"
        )
    }

    func testLegacyRecoveryPayloadIsQuarantinedFromAuthenticatedAccounts() {
        defaults.set([
            "legacy-project": [
                "draft": "Legacy draft without owner metadata",
                "baseVersionId": "legacy-version",
                "dirty": true,
                "savedAt": 1_700_000_999,
            ],
        ], forKey: recoveryKey)

        XCTAssertTrue(store.payloads(ownerUserId: "user-a").isEmpty)
        XCTAssertTrue(store.payloads(ownerUserId: "user-b").isEmpty)
        XCTAssertEqual(
            store.payloads(ownerUserId: "")["legacy-project"]?["draft"] as? String,
            "Legacy draft without owner metadata"
        )
        XCTAssertNil(defaults.object(forKey: recoveryKey))
    }

    func testLegacyRecoveryQuarantinePreservesExistingAnonymousWork() {
        let anonymousKey = ScreenplayOwnerScopedStoragePolicy.storageKey(
            baseKey: recoveryKey,
            ownerUserID: ""
        )
        defaults.set([
            "shared-project": ["draft": "Existing anonymous draft", "dirty": true],
        ], forKey: anonymousKey)
        defaults.set([
            "shared-project": ["draft": "Older legacy draft", "dirty": true],
            "legacy-only": ["draft": "Legacy-only draft", "dirty": true],
        ], forKey: recoveryKey)

        XCTAssertTrue(store.payloads(ownerUserId: "user-a").isEmpty)
        let quarantined = store.payloads(ownerUserId: "")
        XCTAssertEqual(quarantined["shared-project"]?["draft"] as? String, "Existing anonymous draft")
        XCTAssertEqual(quarantined["legacy-only"]?["draft"] as? String, "Legacy-only draft")
        XCTAssertNil(defaults.object(forKey: recoveryKey))
    }

    func testAuthContextRejectsAccountAndInteractiveSessionChanges() {
        let expected = ScreenplayStudioAuthContext(userID: "user-a", sessionIntentGeneration: 7)
        XCTAssertTrue(ScreenplayStudioAuthContextPolicy.matches(
            expected: expected,
            current: ScreenplayStudioAuthContext(userID: " user-a ", sessionIntentGeneration: 7)
        ))
        XCTAssertFalse(ScreenplayStudioAuthContextPolicy.matches(
            expected: expected,
            current: ScreenplayStudioAuthContext(userID: "user-b", sessionIntentGeneration: 7)
        ))
        XCTAssertFalse(ScreenplayStudioAuthContextPolicy.matches(
            expected: expected,
            current: ScreenplayStudioAuthContext(userID: "user-a", sessionIntentGeneration: 8)
        ))
    }

    func testOwnerScopedStorageKeysSeparateAccountsAndAnonymousState() {
        let userA = ScreenplayOwnerScopedStoragePolicy.storageKey(
            baseKey: "draft",
            ownerUserID: "user-a"
        )
        let userB = ScreenplayOwnerScopedStoragePolicy.storageKey(
            baseKey: "draft",
            ownerUserID: "user-b"
        )
        let anonymous = ScreenplayOwnerScopedStoragePolicy.storageKey(
            baseKey: "draft",
            ownerUserID: ""
        )

        XCTAssertNotEqual(userA, userB)
        XCTAssertNotEqual(userA, anonymous)
        XCTAssertNotEqual(userB, anonymous)
        XCTAssertEqual(
            anonymous,
            ScreenplayOwnerScopedStoragePolicy.storageKey(
                baseKey: "draft",
                ownerUserID: " anonymous "
            )
        )
    }

    func testStudioAccountTransitionResetsAcrossSignOutAndDifferentAccount() {
        XCTAssertFalse(ScreenplayStudioAccountTransitionPolicy.requiresStudioStateReset(
            previousOwnerUserID: nil,
            previousWasAuthenticated: nil,
            nextOwnerUserID: "user-a",
            nextIsAuthenticated: true,
            nextAccessExpired: false
        ))
        XCTAssertTrue(ScreenplayStudioAccountTransitionPolicy.requiresStudioStateReset(
            previousOwnerUserID: "user-a",
            previousWasAuthenticated: true,
            nextOwnerUserID: "",
            nextIsAuthenticated: false,
            nextAccessExpired: false
        ))
        XCTAssertTrue(ScreenplayStudioAccountTransitionPolicy.requiresStudioStateReset(
            previousOwnerUserID: "",
            previousWasAuthenticated: false,
            nextOwnerUserID: "user-b",
            nextIsAuthenticated: true,
            nextAccessExpired: false
        ))
        XCTAssertFalse(ScreenplayStudioAccountTransitionPolicy.requiresStudioStateReset(
            previousOwnerUserID: "user-b",
            previousWasAuthenticated: true,
            nextOwnerUserID: " user-b ",
            nextIsAuthenticated: true,
            nextAccessExpired: false
        ))
        XCTAssertTrue(ScreenplayStudioAccountTransitionPolicy.requiresStudioStateReset(
            previousOwnerUserID: "user-b",
            previousWasAuthenticated: true,
            nextOwnerUserID: "user-b",
            nextIsAuthenticated: false,
            nextAccessExpired: true
        ))
    }

    func testProjectScopedStateRequiresMatchingNonEmptyProjectIds() {
        XCTAssertTrue(ScreenplayProjectScopedState.matches(" project-a ", selectedProjectId: "project-a"))
        XCTAssertFalse(ScreenplayProjectScopedState.matches("project-a", selectedProjectId: "project-b"))
        XCTAssertFalse(ScreenplayProjectScopedState.matches("", selectedProjectId: "project-a"))
        XCTAssertFalse(ScreenplayProjectScopedState.matches("project-a", selectedProjectId: ""))
        XCTAssertFalse(ScreenplayProjectScopedState.matches(nil, selectedProjectId: "project-a"))
    }

    func testCrossDeviceStateVersionRefreshesOnlyForNewNonEmptyVersion() {
        XCTAssertTrue(CrossDeviceStateVersionPolicy.shouldRefresh(
            knownStateVersion: "",
            incomingStateVersion: "screenplay-v1"
        ))
        XCTAssertTrue(CrossDeviceStateVersionPolicy.shouldRefresh(
            knownStateVersion: "screenplay-v1",
            incomingStateVersion: "screenplay-v2"
        ))
        XCTAssertFalse(CrossDeviceStateVersionPolicy.shouldRefresh(
            knownStateVersion: " screenplay-v2 ",
            incomingStateVersion: "screenplay-v2"
        ))
        XCTAssertFalse(CrossDeviceStateVersionPolicy.shouldRefresh(
            knownStateVersion: "screenplay-v2",
            incomingStateVersion: " "
        ))
    }

    func testDraftSaveRetryPolicyRetriesOnlyTransientFailures() {
        XCTAssertTrue(ScreenplayDraftSaveRetryPolicy.shouldRetry(URLError(.notConnectedToInternet)))
        XCTAssertTrue(ScreenplayDraftSaveRetryPolicy.shouldRetry(BackendMemoryAPIError.invalidResponse))
        XCTAssertTrue(ScreenplayDraftSaveRetryPolicy.shouldRetry(
            BackendMemoryAPIError.server(status: 503, message: "unavailable")
        ))
        XCTAssertTrue(ScreenplayDraftSaveRetryPolicy.shouldRetry(
            BackendMemoryAPIError.server(status: 429, message: "slow_down")
        ))
        XCTAssertFalse(ScreenplayDraftSaveRetryPolicy.shouldRetry(
            BackendMemoryAPIError.server(status: 401, message: "auth_required")
        ))
        XCTAssertFalse(ScreenplayDraftSaveRetryPolicy.shouldRetry(
            BackendMemoryAPIError.server(status: 422, message: "invalid_draft")
        ))
    }

    func testRemoteDraftProtectsDirtyLocalPageAndSurfacesNewerVersionConflict() {
        let protected = ScreenplayRemoteDraftConflictPolicy.shouldProtectLocalDraft(
            selectedProjectId: "project-a",
            loadedProjectId: "project-a",
            localDraft: "INT. FERRY - NIGHT\n\nMara waits.",
            serverDraft: "INT. FERRY - NIGHT\n\nMara returns.",
            hasUnsavedChanges: true,
            isManualEditing: false,
            secondsSinceManualEdit: 999,
            allowOverwrite: false
        )

        XCTAssertTrue(protected)
        XCTAssertTrue(ScreenplayRemoteDraftConflictPolicy.shouldSurfaceConflict(
            localEditsProtected: protected,
            localVersionId: "version-local",
            serverVersionId: "version-remote",
            localDraft: "INT. FERRY - NIGHT\n\nMara waits.",
            serverDraft: "INT. FERRY - NIGHT\n\nMara returns."
        ))
    }

    func testRemoteDraftDoesNotSurfaceConflictForCleanPageOrSameVersion() {
        let protected = ScreenplayRemoteDraftConflictPolicy.shouldProtectLocalDraft(
            selectedProjectId: "project-a",
            loadedProjectId: "project-a",
            localDraft: "INT. FERRY - NIGHT\n\nMara waits.",
            serverDraft: "INT. FERRY - NIGHT\n\nMara returns.",
            hasUnsavedChanges: false,
            isManualEditing: false,
            secondsSinceManualEdit: 999,
            allowOverwrite: false
        )

        XCTAssertFalse(protected)
        XCTAssertFalse(ScreenplayRemoteDraftConflictPolicy.shouldSurfaceConflict(
            localEditsProtected: true,
            localVersionId: "version-same",
            serverVersionId: "version-same",
            localDraft: "INT. FERRY - NIGHT\n\nMara waits.",
            serverDraft: "INT. FERRY - NIGHT\n\nMara returns."
        ))
    }

    func testFeatureProgressionGuideMapsPageToNextScenePlan() {
        let guide = ScreenplayFeatureProgressionGuide.guide(
            actPosition: "",
            currentPage: 47,
            targetPages: 110
        )

        XCTAssertEqual(guide.currentAct, "Act II")
        XCTAssertEqual(guide.sequenceLabel, "Midpoint Pressure")
        XCTAssertEqual(guide.pageRangeText, "p41-p55")
        XCTAssertEqual(guide.progressText, "p47 / 110")
        XCTAssertTrue(guide.dueNow.contains("midpoint reversal"))
        XCTAssertTrue(guide.nextScenePlan.contains("Midpoint Pressure"))
        XCTAssertTrue(guide.nextMoves.contains("Let the emotional truth arrive before the exposition."))
        XCTAssertTrue(guide.comingNext.contains("Reversal Fallout"))
    }

    func testFeatureProgressionGuideTrustsExplicitLateActOverTinyDraft() {
        let guide = ScreenplayFeatureProgressionGuide.guide(
            actPosition: "Act III",
            currentPage: 1,
            targetPages: 110
        )

        XCTAssertEqual(guide.currentAct, "Act III")
        XCTAssertEqual(guide.sequenceLabel, "Break Into Three / Final Plan")
        XCTAssertEqual(guide.progressText, "Act estimate")
        XCTAssertTrue(guide.nextScenePlan.contains("Final Plan"))
    }

    func testStructuredDraftRestoresRecentActionBeatsForPromptMemory() {
        let draft = ScreenplayStructuredDraft(
            updatedAt: Date(timeIntervalSince1970: 100),
            lineCount: 11,
            sceneCount: 1,
            paragraphs: [
                ScreenplayDraftParagraphSnapshot(
                    id: "p1",
                    line: 1,
                    element: .sceneHeading,
                    text: "INT. ROOFTOP - NIGHT"
                ),
                ScreenplayDraftParagraphSnapshot(
                    id: "p2",
                    line: 3,
                    element: .action,
                    text: "Mara hides the cassette under the rain-swollen vent."
                ),
                ScreenplayDraftParagraphSnapshot(
                    id: "p3",
                    line: 5,
                    element: .character,
                    text: "ELI"
                ),
                ScreenplayDraftParagraphSnapshot(
                    id: "p4",
                    line: 6,
                    element: .dialogue,
                    text: "You said nobody else knew."
                ),
                ScreenplayDraftParagraphSnapshot(
                    id: "p5",
                    line: 10,
                    element: .action,
                    text: "She watches the courthouse lights blink out below them."
                )
            ],
            scenes: [
                ScreenplayDraftSceneSnapshot(
                    id: "scene-rooftop",
                    line: 1,
                    endLine: 11,
                    slugline: "INT. ROOFTOP - NIGHT",
                    shortLabel: "ROOFTOP",
                    characterCues: ["ELI", "MARA"],
                    dialogueLineCount: 1
                )
            ],
            characters: ["ELI", "MARA"]
        )

        XCTAssertEqual(draft.activeScene(containingOrBefore: 99)?.slugline, "INT. ROOFTOP - NIGHT")
        XCTAssertEqual(
            draft.recentActionBeatSequence(endingAtLine: 11, limit: 2),
            [
                "Mara hides the cassette under the rain-swollen vent.",
                "She watches the courthouse lights blink out below them."
            ]
        )
        XCTAssertEqual(
            draft.currentActionBeat(endingAtLine: 11),
            "She watches the courthouse lights blink out below them."
        )
    }

    func testFeatureActionPromptBuilderCreatesPageSafeNextScenePrompt() {
        let guide = ScreenplayFeatureProgressionGuide.guide(
            actPosition: "",
            currentPage: 47,
            targetPages: 110
        )
        let context = ScreenplayFeatureActionContext(
            logline: "A courier crosses a flooded Los Angeles to deliver one impossible confession.",
            themeArgument: "Truth is only love when it costs the liar something.",
            centralQuestion: "Can Sol tell the truth before the city goes underwater?",
            protagonistWant: "Sol wants to deliver the confession unseen.",
            protagonistNeed: "Sol needs to stop treating honesty as punishment.",
            antagonisticForce: "A surveillance startup controlling evacuation routes.",
            endingImage: "Sol walks into sunrise with the confession finally public.",
            unresolvedSetups: ["The blue key has not paid off."]
        )

        let prompt = ScreenplayFeatureActionPromptBuilder.prompt(
            for: .writeNextScene,
            guide: guide,
            context: context
        )

        XCTAssertTrue(prompt.contains("Write the next scene directly into the screenplay draft"))
        XCTAssertTrue(prompt.contains("Current feature position: Act II - Midpoint Pressure"))
        XCTAssertTrue(prompt.contains("Feature spine:"))
        XCTAssertTrue(prompt.contains("Logline: A courier crosses"))
        XCTAssertTrue(prompt.contains("Next page moves:"))
        XCTAssertTrue(prompt.contains("Unresolved setups to protect:"))
        XCTAssertTrue(prompt.contains("Return screenplay text only."))
        XCTAssertFalse(prompt.contains("TODO"))
    }

    func testFeatureActionPromptBuilderCreatesThreeTurnDraftPrompt() {
        let guide = ScreenplayFeatureProgressionGuide.guide(
            actPosition: "Act IIb",
            currentPage: 1,
            targetPages: 110
        )
        let prompt = ScreenplayFeatureActionPromptBuilder.prompt(
            for: .outlineNextThreeTurns,
            guide: guide,
            context: ScreenplayFeatureActionContext(
                protagonistWant: "Mara wants the missing reel.",
                protagonistNeed: "Mara needs to trust someone with the truth."
            )
        )

        XCTAssertTrue(prompt.contains("Draft the next three structural turns directly into the screenplay draft"))
        XCTAssertTrue(prompt.contains("Current feature position: Act II - Collapse / All Is Lost"))
        XCTAssertTrue(prompt.contains("Protagonist want: Mara wants the missing reel."))
        XCTAssertTrue(prompt.contains("Protagonist need: Mara needs to trust someone with the truth."))
        XCTAssertTrue(prompt.contains("Return screenplay-facing text only."))
    }

    func testFeatureActionPromptBuilderCreatesActToActRoadmapPrompt() {
        let guide = ScreenplayFeatureProgressionGuide.guide(
            actPosition: "Act II",
            currentPage: 47,
            targetPages: 110
        )
        let prompt = ScreenplayFeatureActionPromptBuilder.prompt(
            for: .mapFeatureRoadmap,
            guide: guide,
            context: ScreenplayFeatureActionContext(
                logline: "A lonely projectionist has one night to finish a movie that keeps changing around him.",
                themeArgument: "Art only saves him when he stops using it to hide.",
                centralQuestion: "Can Eli enter the unfinished film before it erases his life?",
                protagonistWant: "Eli wants to complete the lost final reel.",
                protagonistNeed: "Eli needs to be seen outside the fantasy.",
                antagonisticForce: "The film itself keeps rewriting his memories.",
                endingImage: "Eli exits the theater into daylight with the last frame still on his hands."
            )
        )

        XCTAssertEqual(ScreenplayFeatureActionCommand.mapFeatureRoadmap.routingModeRawValue, "voicePin")
        XCTAssertTrue(prompt.contains("Build a feature-completion roadmap"))
        XCTAssertTrue(prompt.contains("Act I spine"))
        XCTAssertTrue(prompt.contains("Act II engine"))
        XCTAssertTrue(prompt.contains("Act III payoff path"))
        XCTAssertTrue(prompt.contains("Next three turns"))
        XCTAssertTrue(prompt.contains("Do not output screenplay pages"))
        XCTAssertFalse(prompt.contains("Return screenplay text only."))
    }

    func testFeaturePlannerActionRecoveryStoreSavesProjectScopedSnapshot() {
        let snapshot = featurePlannerActionSnapshot(
            projectId: "project-a",
            command: .mapFeatureRoadmap,
            displayText: "Map Act I to Act III",
            routingModeRawValue: "voicePin"
        )

        let raw = ScreenplayFeaturePlannerActionRecoveryStore.save(snapshot, in: "")
        let restored = ScreenplayFeaturePlannerActionRecoveryStore.pendingSnapshot(
            projectId: " project-a ",
            in: raw
        )

        XCTAssertEqual(restored, snapshot)
        XCTAssertEqual(restored?.resolvedRoutingModeRawValue, "voicePin")
        XCTAssertNil(ScreenplayFeaturePlannerActionRecoveryStore.pendingSnapshot(projectId: "project-b", in: raw))
    }

    func testFeaturePlannerActionRecoveryStoreReplacesOnlyMatchingProject() {
        let first = featurePlannerActionSnapshot(
            id: "planner-first",
            projectId: "project-a",
            command: .writeNextScene,
            displayText: "Write next feature scene",
            submittedAt: 10
        )
        let replacement = featurePlannerActionSnapshot(
            id: "planner-replacement",
            projectId: "project-a",
            command: .outlineNextThreeTurns,
            displayText: "Outline next three turns",
            submittedAt: 20
        )
        let otherProject = featurePlannerActionSnapshot(
            id: "planner-other",
            projectId: "project-b",
            command: .writeNextScene,
            displayText: "Write next feature scene",
            submittedAt: 30
        )

        var raw = ScreenplayFeaturePlannerActionRecoveryStore.save(first, in: "")
        raw = ScreenplayFeaturePlannerActionRecoveryStore.save(otherProject, in: raw)
        raw = ScreenplayFeaturePlannerActionRecoveryStore.save(replacement, in: raw)

        XCTAssertEqual(
            ScreenplayFeaturePlannerActionRecoveryStore.pendingSnapshot(projectId: "project-a", in: raw),
            replacement
        )
        XCTAssertEqual(
            ScreenplayFeaturePlannerActionRecoveryStore.pendingSnapshot(projectId: "project-b", in: raw),
            otherProject
        )
    }

    func testFeaturePlannerActionRecoveryStoreClearsById() {
        let first = featurePlannerActionSnapshot(id: "planner-first", projectId: "project-a")
        let second = featurePlannerActionSnapshot(id: "planner-second", projectId: "project-b")
        var raw = ScreenplayFeaturePlannerActionRecoveryStore.save(first, in: "")
        raw = ScreenplayFeaturePlannerActionRecoveryStore.save(second, in: raw)

        raw = ScreenplayFeaturePlannerActionRecoveryStore.clear(id: " planner-first ", in: raw)

        XCTAssertNil(ScreenplayFeaturePlannerActionRecoveryStore.pendingSnapshot(projectId: "project-a", in: raw))
        XCTAssertEqual(ScreenplayFeaturePlannerActionRecoveryStore.pendingSnapshot(projectId: "project-b", in: raw), second)
    }

    func testFeaturePlannerActionSnapshotKeepsRetryIdentityButRefreshesRequest() {
        let snapshot = featurePlannerActionSnapshot(
            id: "planner-first",
            projectId: "project-a",
            requestID: "request-first",
            submittedAt: 10
        )

        let retry = snapshot.retrySnapshot(requestID: "request-retry", submittedAt: 20)

        XCTAssertEqual(retry.id, "planner-first")
        XCTAssertEqual(retry.requestID, "request-retry")
        XCTAssertEqual(retry.submittedAt, 20)
        XCTAssertEqual(retry.prompt, snapshot.prompt)
    }

    func testRestorePolicyKeepsBackendActiveProjectEvenWhenListPageOmitsIt() {
        let selectedProjectId = ScreenplayProjectSelectionRestorePolicy.selectedProjectId(
            activeProjectId: " legacy-active-project ",
            preferredProjectId: "recent-project",
            projects: [
                projectSummary(id: "recent-project"),
                projectSummary(id: "another-recent-project"),
            ]
        )

        XCTAssertEqual(selectedProjectId, "legacy-active-project")
    }

    func testRestorePolicyFallsBackToPreferredProjectWhenBackendActiveIsMissing() {
        let selectedProjectId = ScreenplayProjectSelectionRestorePolicy.selectedProjectId(
            activeProjectId: " ",
            preferredProjectId: " preferred-project ",
            projects: [
                projectSummary(id: "first-project"),
                projectSummary(id: "preferred-project"),
            ]
        )

        XCTAssertEqual(selectedProjectId, "preferred-project")
    }

    func testRestorePolicyIgnoresStalePreferredProjectWhenListOmitsIt() {
        let selectedProjectId = ScreenplayProjectSelectionRestorePolicy.selectedProjectId(
            activeProjectId: nil,
            preferredProjectId: "missing-project",
            projects: [
                projectSummary(id: "first-project"),
                projectSummary(id: "second-project"),
            ]
        )

        XCTAssertEqual(selectedProjectId, "first-project")
    }

    func testRestorePolicyFallsBackToFirstProjectWhenNoActiveProjectExists() {
        let selectedProjectId = ScreenplayProjectSelectionRestorePolicy.selectedProjectId(
            activeProjectId: " ",
            preferredProjectId: " ",
            projects: [
                projectSummary(id: "first-project"),
                projectSummary(id: "second-project"),
            ]
        )

        XCTAssertEqual(selectedProjectId, "first-project")
    }

    func testProjectLoadApplicationPolicyAcceptsUnchangedSelection() {
        XCTAssertTrue(ScreenplayProjectLoadApplicationPolicy.shouldApply(
            selectedProjectIDAtStart: " project-a ",
            currentSelectedProjectID: "project-a"
        ))
    }

    func testProjectLoadApplicationPolicyRejectsStaleSelection() {
        XCTAssertFalse(ScreenplayProjectLoadApplicationPolicy.shouldApply(
            selectedProjectIDAtStart: "project-a",
            currentSelectedProjectID: "project-b"
        ))
    }

    func testProjectBindingStoragePolicyMigratesProductStateAndIsolatesAutomation() {
        XCTAssertEqual(
            ScreenplayProjectBindingStoragePolicy.restoredValue(
                productValue: "product-binding",
                legacyDebugValue: "legacy-binding",
                isAutomationSession: false
            ),
            "product-binding"
        )
        XCTAssertEqual(
            ScreenplayProjectBindingStoragePolicy.restoredValue(
                productValue: nil,
                legacyDebugValue: "legacy-binding",
                isAutomationSession: false
            ),
            "legacy-binding"
        )
        XCTAssertEqual(
            ScreenplayProjectBindingStoragePolicy.restoredValue(
                productValue: "product-binding",
                legacyDebugValue: "automation-binding",
                isAutomationSession: true
            ),
            "automation-binding"
        )
        XCTAssertNil(ScreenplayProjectBindingStoragePolicy.restoredValue(
            productValue: "product-binding",
            legacyDebugValue: nil,
            isAutomationSession: true
        ))
    }

    func testPostHydrationRestorePolicyRequiresLoadedProjectAndDraftMatch() {
        XCTAssertTrue(ScreenplayStudioPostHydrationRestorePolicy.canRestoreWorkspace(
            selectedProjectID: " project-a ",
            loadedProjectID: "project-a",
            loadedDraftProjectID: " project-a ",
            isLoading: false
        ))
        XCTAssertFalse(ScreenplayStudioPostHydrationRestorePolicy.canRestoreWorkspace(
            selectedProjectID: "project-a",
            loadedProjectID: "project-b",
            loadedDraftProjectID: "project-a",
            isLoading: false
        ))
        XCTAssertFalse(ScreenplayStudioPostHydrationRestorePolicy.canRestoreWorkspace(
            selectedProjectID: "project-a",
            loadedProjectID: "project-a",
            loadedDraftProjectID: "project-b",
            isLoading: false
        ))
    }

    func testPostHydrationRestorePolicyWaitsWhileLoadingButAllowsLiveDraftFallback() {
        XCTAssertFalse(ScreenplayStudioPostHydrationRestorePolicy.canRestoreWorkspace(
            selectedProjectID: "project-a",
            loadedProjectID: "project-a",
            loadedDraftProjectID: "project-a",
            isLoading: true
        ))
        XCTAssertTrue(ScreenplayStudioPostHydrationRestorePolicy.canRestoreWorkspace(
            selectedProjectID: " ",
            loadedProjectID: nil,
            loadedDraftProjectID: "",
            isLoading: false
        ))
    }

    func testBridgeDraftAdoptionPolicyAllowsProjectlessLiveDraftFallback() {
        XCTAssertTrue(ScreenplayBridgeDraftAdoptionPolicy.shouldAdoptLiveBridgeDraft(
            selectedProjectId: " ",
            currentDraft: "",
            bridgeDraft: "INT. DINER - NIGHT\n\nCLEMENTINE listens.",
            draftOriginProjectId: ""
        ))
    }

    func testBridgeDraftAdoptionPolicyRequiresMatchingOriginForSelectedProject() {
        XCTAssertTrue(ScreenplayBridgeDraftAdoptionPolicy.shouldAdoptLiveBridgeDraft(
            selectedProjectId: " project-a ",
            currentDraft: "",
            bridgeDraft: "INT. DINER - NIGHT\n\nCLEMENTINE listens.",
            draftOriginProjectId: "project-a"
        ))
        XCTAssertFalse(ScreenplayBridgeDraftAdoptionPolicy.shouldAdoptLiveBridgeDraft(
            selectedProjectId: "project-a",
            currentDraft: "",
            bridgeDraft: "INT. MOTEL - NIGHT\n\nA different movie waits.",
            draftOriginProjectId: "project-b"
        ))
        XCTAssertFalse(ScreenplayBridgeDraftAdoptionPolicy.shouldAdoptLiveBridgeDraft(
            selectedProjectId: "project-a",
            currentDraft: "",
            bridgeDraft: "INT. MOTEL - NIGHT\n\nA different movie waits.",
            draftOriginProjectId: " "
        ))
    }

    func testBridgeDraftAdoptionPolicyDoesNotReplaceExistingDraftOrAdoptEmptyBridgeDraft() {
        XCTAssertFalse(ScreenplayBridgeDraftAdoptionPolicy.shouldAdoptLiveBridgeDraft(
            selectedProjectId: "project-a",
            currentDraft: "INT. DINER - NIGHT",
            bridgeDraft: "INT. MOTEL - NIGHT",
            draftOriginProjectId: "project-a"
        ))
        XCTAssertFalse(ScreenplayBridgeDraftAdoptionPolicy.shouldAdoptLiveBridgeDraft(
            selectedProjectId: "project-a",
            currentDraft: "",
            bridgeDraft: "   ",
            draftOriginProjectId: "project-a"
        ))
    }

    func testDraftRestorePolicyPrefersActiveClementinePageWriteBeyondNewerVersion() {
        let generatedDraft = "FADE IN:\n\nINT. DINER - NIGHT\n\nClementine gives the silence a shape."
        let project = projectSummary(
            id: "project-page-write",
            activeVersionId: "v_clementine",
            lastVersionId: "v_clementine",
            versions: [
                version(
                    id: "v_manual_newer",
                    source: "studio_manual",
                    updatedAt: 300,
                    draft: "INT. ROOM - DAY\n\nThe manual draft is newer but inactive."
                ),
                version(
                    id: "v_clementine",
                    source: "studio_clementine_page_write",
                    updatedAt: 200,
                    draft: generatedDraft
                ),
            ]
        )

        let restored = ScreenplayProjectDraftRestorePolicy.preferredVersion(in: project)

        XCTAssertEqual(restored?.id, "v_clementine")
        XCTAssertEqual(restored?.source, "studio_clementine_page_write")
        XCTAssertEqual(restored?.draft, generatedDraft)
    }

    func testDraftRestorePolicyFallsBackToLastVersionWhenActiveVersionIsMissing() {
        let project = projectSummary(
            id: "project-active-missing",
            activeVersionId: "v_active_missing",
            lastVersionId: "v_last_saved",
            versions: [
                version(id: "v_newer_inactive", updatedAt: 300, draft: "INT. NEWER - DAY"),
                version(id: "v_last_saved", updatedAt: 200, draft: "INT. LAST SAVED - NIGHT"),
            ]
        )

        let restored = ScreenplayProjectDraftRestorePolicy.preferredVersion(in: project)

        XCTAssertEqual(restored?.id, "v_last_saved")
        XCTAssertEqual(restored?.draft, "INT. LAST SAVED - NIGHT")
    }

    func testUnconfirmedSaveRecoveryPolicyRequiresProjectAndDraft() {
        XCTAssertTrue(ScreenplayUnconfirmedSaveRecoveryPolicy.shouldPersist(
            projectId: " project-a ",
            draft: "INT. ROOM - NIGHT"
        ))
        XCTAssertFalse(ScreenplayUnconfirmedSaveRecoveryPolicy.shouldPersist(
            projectId: "",
            draft: "INT. ROOM - NIGHT"
        ))
        XCTAssertFalse(ScreenplayUnconfirmedSaveRecoveryPolicy.shouldPersist(
            projectId: "project-a",
            draft: "   "
        ))
    }

    func testProgrammaticAutosaveRequiresProjectDirtyDraftAndIdleStreaming() {
        XCTAssertTrue(ScreenplayProgrammaticDraftAutosavePolicy.shouldAutosave(
            hasSelectedProject: true,
            autosaveEnabled: true,
            hasUnsavedDraftChanges: true,
            isStreamingDraftPreviewActive: false,
            draft: "INT. ROOM - NIGHT"
        ))
        XCTAssertFalse(ScreenplayProgrammaticDraftAutosavePolicy.shouldAutosave(
            hasSelectedProject: false,
            autosaveEnabled: true,
            hasUnsavedDraftChanges: true,
            isStreamingDraftPreviewActive: false,
            draft: "INT. ROOM - NIGHT"
        ))
        XCTAssertFalse(ScreenplayProgrammaticDraftAutosavePolicy.shouldAutosave(
            hasSelectedProject: true,
            autosaveEnabled: false,
            hasUnsavedDraftChanges: true,
            isStreamingDraftPreviewActive: false,
            draft: "INT. ROOM - NIGHT"
        ))
        XCTAssertFalse(ScreenplayProgrammaticDraftAutosavePolicy.shouldAutosave(
            hasSelectedProject: true,
            autosaveEnabled: true,
            hasUnsavedDraftChanges: false,
            isStreamingDraftPreviewActive: false,
            draft: "INT. ROOM - NIGHT"
        ))
        XCTAssertFalse(ScreenplayProgrammaticDraftAutosavePolicy.shouldAutosave(
            hasSelectedProject: true,
            autosaveEnabled: true,
            hasUnsavedDraftChanges: true,
            isStreamingDraftPreviewActive: true,
            draft: "INT. ROOM - NIGHT"
        ))
        XCTAssertFalse(ScreenplayProgrammaticDraftAutosavePolicy.shouldAutosave(
            hasSelectedProject: true,
            autosaveEnabled: true,
            hasUnsavedDraftChanges: true,
            isStreamingDraftPreviewActive: false,
            draft: "   "
        ))
    }

    @MainActor
    func testAuthoritativeClementineDraftUsesPageWriteSaveIntent() {
        let draft = "FADE IN:\r\n\r\nINT. FERRY - NIGHT\r\n\r\nMara turns back for both of them."
        func intent(current: String, committed: String) -> ScreenplayDraftSaveIntent {
            let committedWrite = ScreenplayCommittedWrite(
                id: UUID(),
                writeID: "page-write-1",
                projectID: "project-a",
                previousDraft: "FADE IN:",
                committedDraft: committed,
                insertedText: "INT. FERRY - NIGHT\n\nMara turns back for both of them.",
                replacementApplied: false,
                replacedWriteID: nil,
                startLine: 3,
                endLine: 5,
                committedAt: Date()
            )
            return ScreenplayDraftSaveIntentPolicy.intent(
                draft: current, selectedProjectID: " project-a ",
                isManualDraftEditing: false, committedWrite: committedWrite)
        }
        let lf = draft.replacingOccurrences(of: "\r\n", with: "\n")
        XCTAssertEqual(intent(current: draft, committed: draft), .clementinePageWrite)
        XCTAssertEqual(intent(current: draft, committed: lf), .autosave)
        XCTAssertEqual(intent(current: lf, committed: draft), .autosave)
    }

    @MainActor
    func testPageWriteSaveIntentRejectsManualStaleAndCrossProjectDrafts() {
        let draft = "INT. FERRY - NIGHT\n\nMara turns back."
        let committedWrite = ScreenplayCommittedWrite(
            id: UUID(),
            writeID: "page-write-2",
            projectID: "project-a",
            previousDraft: "",
            committedDraft: draft,
            insertedText: draft,
            replacementApplied: false,
            replacedWriteID: nil,
            startLine: 1,
            endLine: 3,
            committedAt: Date()
        )

        XCTAssertEqual(
            ScreenplayDraftSaveIntentPolicy.intent(
                draft: draft,
                selectedProjectID: "project-a",
                isManualDraftEditing: true,
                committedWrite: committedWrite
            ),
            .autosave
        )
        XCTAssertEqual(
            ScreenplayDraftSaveIntentPolicy.intent(
                draft: draft + "\n\nA horn answers.",
                selectedProjectID: "project-a",
                isManualDraftEditing: false,
                committedWrite: committedWrite
            ),
            .autosave
        )
        XCTAssertEqual(
            ScreenplayDraftSaveIntentPolicy.intent(
                draft: draft,
                selectedProjectID: "project-b",
                isManualDraftEditing: false,
                committedWrite: committedWrite
            ),
            .autosave
        )
    }

    func testSaveReceiptRequiresMatchingProjectRequestVersionAndExactDraft() throws {
        let draft = "A note.\n"
        func confirmed(_ fields: [String: Any], version: [String: Any]) throws -> String? {
            var envelope = fields
            envelope["version"] = version
            let response = try JSONDecoder().decode(BackendScreenplayVersionMutationResponse.self,
                from: JSONSerialization.data(withJSONObject: envelope))
            return ScreenplayDraftSaveCompletionPolicy.confirmedVersionID(in: response, projectID: "p1",
                requestID: "request-1", draft: draft)
        }
        let historical: [String: Any] = ["id": "v2", "draft": draft, "projectId": "", "clientRequestId": ""]
        let version: [String: Any] = ["id": "v2", "projectId": "p1", "clientRequestId": "request-1", "draft": draft]
        XCTAssertEqual(try confirmed([:], version: historical), "v2")
        XCTAssertEqual(try confirmed(["versionId": "v2", "projectId": "p1", "replayed": true], version: version), "v2")
        XCTAssertNil(try confirmed(["versionId": "wrong"], version: version))
        XCTAssertNil(try confirmed(["serverVersionId": "newer"], version: version))
        XCTAssertNil(try confirmed(["project": ["id": "p1", "title": "Test", "activeVersionId": "newer"]], version: version))
        XCTAssertNil(try confirmed(["projectId": "other"], version: version))
        XCTAssertNil(try confirmed(["project": ["id": "other", "title": "Other"]], version: version))
        for (key, value) in [("clientRequestId", "another"), ("projectId", "other"), ("draft", "A note.")] {
            var wrong = version
            wrong[key] = value
            XCTAssertNil(try confirmed([:], version: wrong))
        }
    }

    func testDraftSaveCompletionKeepsNewerPageDirtyUntilItIsPersisted() {
        let savedDraft = "INT. FERRY - NIGHT\n\nMara turns back."

        XCTAssertFalse(ScreenplayDraftSaveCompletionPolicy.hasUnsavedChanges(currentDraft: savedDraft, savedDraft: savedDraft))
        XCTAssertTrue(ScreenplayDraftSaveCompletionPolicy.hasUnsavedChanges(
            currentDraft: "  \(savedDraft)\r\n",
            savedDraft: savedDraft
        ))
        XCTAssertTrue(ScreenplayDraftSaveCompletionPolicy.hasUnsavedChanges(
            currentDraft: savedDraft + "\n\nA second horn answers.",
            savedDraft: savedDraft
        ))
    }

    func testSaveReceiptKeepsCanonicallyEquivalentNewerBytesDirty() {
        let savedDraft = "INT. CAF\u{00C9} - NIGHT\n\nA cup cools."
        let newerDraft = "INT. CAFE\u{0301} - NIGHT\n\nA cup cools."
        XCTAssertEqual(newerDraft, savedDraft, "This regression requires canonical String equality.")
        XCTAssertNotEqual(Array(newerDraft.utf8), Array(savedDraft.utf8))

        XCTAssertTrue(ScreenplayDraftSaveCompletionPolicy.hasUnsavedChanges(
            currentDraft: newerDraft,
            savedDraft: savedDraft
        ), "A receipt for the composed draft must not acknowledge newer decomposed bytes.")
        XCTAssertTrue(ScreenplayDraftSaveCompletionPolicy.hasUnsavedChanges(
            currentDraft: savedDraft,
            savedDraft: newerDraft
        ), "Receipt identity must distinguish both Unicode representations.")
        XCTAssertFalse(ScreenplayDraftSaveCompletionPolicy.hasUnsavedChanges(
            currentDraft: newerDraft,
            savedDraft: newerDraft
        ), "An exact receipt still acknowledges the current bytes.")
        for edited in [" " + newerDraft, newerDraft + "\n", newerDraft + "\r\n"] {
            XCTAssertTrue(ScreenplayDraftSaveCompletionPolicy.hasUnsavedChanges(
                currentDraft: edited,
                savedDraft: newerDraft
            ), "An earlier receipt cannot acknowledge a writer's boundary whitespace edit.")
        }
        XCTAssertTrue(ScreenplayDraftSaveCompletionPolicy.hasUnsavedChanges(
            currentDraft: newerDraft + "\r\n",
            savedDraft: newerDraft + "\n"
        ), "Changing the line ending creates a new draft revision.")
    }

    func testDraftPublisherPreservesUnicodeByteChangesAndDropsOnlyExactDuplicates() {
        let composed = "Caf\u{00E9}"
        let decomposed = "Cafe\u{0301}"
        var received: [String] = []
        let subscription = [composed, composed, decomposed, decomposed, composed]
            .publisher
            .removeDuplicates(by: ScreenplayDraftSaveCompletionPolicy.hasSameBytes)
            .sink { received.append($0) }
        withExtendedLifetime(subscription) {
            XCTAssertEqual(received.map { Array($0.utf8) }, [composed, decomposed, composed].map { Array($0.utf8) })
        }
        XCTAssertFalse(ScreenplayDraftSaveCompletionPolicy.hasSameBytes(composed + "\n", composed),
            "Both draft publication and save receipts must preserve raw newline edits.")
    }

    func testDraftIntegrityFingerprintIsDeterministicAndContentSensitive() {
        XCTAssertEqual(
            ScreenplayDraftIntegrityFingerprint.value(for: "hello"),
            "a430d84680aabd0b"
        )
        XCTAssertNotEqual(
            ScreenplayDraftIntegrityFingerprint.value(for: "INT. ROOM - NIGHT\n\nHe waits."),
            ScreenplayDraftIntegrityFingerprint.value(for: "INT. ROOM - NIGHT\n\nHe waits, still.")
        )
    }

    func testDraftSaveCoalescingOnlyDropsIdenticalPendingIntent() {
        let draft = "INT. FERRY - NIGHT\n\nMara turns back."

        XCTAssertTrue(ScreenplayDraftSaveCoalescingPolicy.shouldCoalesce(
            activeDraft: draft,
            activeSource: "studio_clementine_page_write",
            activeNotes: "Saved from Clementine page write",
            activeBaseVersionOverride: nil,
            pendingDraft: draft,
            pendingSource: "studio_clementine_page_write",
            pendingNotes: "Saved from Clementine page write",
            pendingBaseVersionOverride: ""
        ))
        XCTAssertFalse(ScreenplayDraftSaveCoalescingPolicy.shouldCoalesce(
            activeDraft: draft, activeSource: "studio_clementine_page_write", activeNotes: "Saved from Clementine page write",
            activeBaseVersionOverride: nil, pendingDraft: "  \(draft)\r\n", pendingSource: "studio_clementine_page_write",
            pendingNotes: "Saved from Clementine page write", pendingBaseVersionOverride: ""
        ))
        XCTAssertFalse(ScreenplayDraftSaveCoalescingPolicy.shouldCoalesce(
            activeDraft: draft, activeSource: "studio_autosave", activeNotes: "", activeBaseVersionOverride: nil,
            pendingDraft: draft + "\n", pendingSource: "studio_autosave", pendingNotes: "", pendingBaseVersionOverride: nil
        ))
        XCTAssertFalse(ScreenplayDraftSaveCoalescingPolicy.shouldCoalesce(
            activeDraft: draft,
            activeSource: "studio_clementine_page_write",
            activeNotes: "Saved from Clementine page write",
            activeBaseVersionOverride: nil,
            pendingDraft: draft + "\n\nA second horn answers.",
            pendingSource: "studio_clementine_page_write",
            pendingNotes: "Saved from Clementine page write",
            pendingBaseVersionOverride: nil
        ))
        XCTAssertFalse(ScreenplayDraftSaveCoalescingPolicy.shouldCoalesce(
            activeDraft: draft,
            activeSource: "studio_snapshot",
            activeNotes: "First pass",
            activeBaseVersionOverride: "version-1",
            pendingDraft: draft,
            pendingSource: "studio_snapshot",
            pendingNotes: "Approved pass",
            pendingBaseVersionOverride: "version-2"
        ))
    }

    func testCommittedDraftAdoptionAcceptsExpectedPredecessorAndAlreadyAppliedDraft() {
        let projectID = "project-one"
        let previous = "INT. ROOM - NIGHT\n\nHe waits."
        let committed = previous + "\n\nThe door opens."

        XCTAssertTrue(ScreenplayCommittedDraftAdoptionPolicy.shouldAdopt(
            selectedProjectID: projectID,
            committedProjectID: projectID,
            currentDraft: previous,
            previousDraft: previous,
            committedDraft: committed
        ))
        XCTAssertTrue(ScreenplayCommittedDraftAdoptionPolicy.shouldAdopt(
            selectedProjectID: projectID,
            committedProjectID: projectID,
            currentDraft: committed,
            previousDraft: previous,
            committedDraft: committed
        ))
    }

    func testCommittedDraftAdoptionRejectsCrossProjectAndDivergedDrafts() {
        let previous = "INT. ROOM - NIGHT\n\nHe waits."
        let committed = previous + "\n\nThe door opens."

        XCTAssertFalse(ScreenplayCommittedDraftAdoptionPolicy.shouldAdopt(
            selectedProjectID: "project-one",
            committedProjectID: "project-two",
            currentDraft: previous,
            previousDraft: previous,
            committedDraft: committed
        ))
        XCTAssertFalse(ScreenplayCommittedDraftAdoptionPolicy.shouldAdopt(
            selectedProjectID: "project-one",
            committedProjectID: "project-one",
            currentDraft: "INT. ROOM - NIGHT\n\nA protected manual rewrite.",
            previousDraft: previous,
            committedDraft: committed
        ))
    }

    func testBridgeVersionAdoptionRequiresSameProjectNewVersionAndCommittedDraft() {
        XCTAssertTrue(ScreenplayBridgeVersionAdoptionPolicy.shouldAdoptCommittedPageWriteBase(
            selectedProjectId: " project-a ",
            preferredProjectId: "project-a",
            currentVersionId: "version-before",
            preferredVersionId: "version-after",
            committedDraft: "INT. ROOM - NIGHT"
        ))
        XCTAssertFalse(ScreenplayBridgeVersionAdoptionPolicy.shouldAdoptCommittedPageWriteBase(
            selectedProjectId: "project-a",
            preferredProjectId: "project-b",
            currentVersionId: "version-before",
            preferredVersionId: "version-after",
            committedDraft: "INT. ROOM - NIGHT"
        ))
        XCTAssertFalse(ScreenplayBridgeVersionAdoptionPolicy.shouldAdoptCommittedPageWriteBase(
            selectedProjectId: "project-a",
            preferredProjectId: "project-a",
            currentVersionId: "version-after",
            preferredVersionId: "version-after",
            committedDraft: "INT. ROOM - NIGHT"
        ))
        XCTAssertFalse(ScreenplayBridgeVersionAdoptionPolicy.shouldAdoptCommittedPageWriteBase(
            selectedProjectId: "project-a",
            preferredProjectId: "project-a",
            currentVersionId: "version-before",
            preferredVersionId: " ",
            committedDraft: "INT. ROOM - NIGHT"
        ))
        XCTAssertFalse(ScreenplayBridgeVersionAdoptionPolicy.shouldAdoptCommittedPageWriteBase(
            selectedProjectId: "project-a",
            preferredProjectId: "project-a",
            currentVersionId: "version-before",
            preferredVersionId: "version-after",
            committedDraft: "   "
        ))
    }

    func testHistoryMigrationPolicyOnlyMovesLiveDraftIntoProjectKey() {
        XCTAssertTrue(ScreenplayStudioHistoryMigrationPolicy.shouldMoveLiveDraftHistory(
            from: "live-draft",
            to: "project:project-a",
            liveDraftEntryCount: 1
        ))
        XCTAssertFalse(ScreenplayStudioHistoryMigrationPolicy.shouldMoveLiveDraftHistory(
            from: "project:old",
            to: "project:project-a",
            liveDraftEntryCount: 1
        ))
        XCTAssertFalse(ScreenplayStudioHistoryMigrationPolicy.shouldMoveLiveDraftHistory(
            from: "live-draft",
            to: "live-draft",
            liveDraftEntryCount: 1
        ))
        XCTAssertFalse(ScreenplayStudioHistoryMigrationPolicy.shouldMoveLiveDraftHistory(
            from: "live-draft",
            to: "project:project-a",
            liveDraftEntryCount: 0
        ))
        XCTAssertFalse(ScreenplayStudioHistoryMigrationPolicy.isProjectHistoryKey("project:   "))
        XCTAssertTrue(ScreenplayStudioHistoryMigrationPolicy.isProjectHistoryKey(" project:abc "))
    }

    func testHistoryKeyPolicyPrefersSelectedThenPreferredThenBindingProject() {
        XCTAssertEqual(
            ScreenplayStudioHistoryMigrationPolicy.activeHistoryKey(
                selectedProjectID: " selected-project ",
                preferredProjectID: "preferred-project",
                bindingProjectID: "binding-project"
            ),
            "project:selected-project"
        )
        XCTAssertEqual(
            ScreenplayStudioHistoryMigrationPolicy.activeHistoryKey(
                selectedProjectID: " ",
                preferredProjectID: " preferred-project ",
                bindingProjectID: "binding-project"
            ),
            "project:preferred-project"
        )
        XCTAssertEqual(
            ScreenplayStudioHistoryMigrationPolicy.activeHistoryKey(
                selectedProjectID: "",
                preferredProjectID: " ",
                bindingProjectID: " binding-project "
            ),
            "project:binding-project"
        )
    }

    func testHistoryKeyPolicyFallsBackToLiveDraftWithoutProjectContext() {
        XCTAssertEqual(
            ScreenplayStudioHistoryMigrationPolicy.activeHistoryKey(
                selectedProjectID: " ",
                preferredProjectID: "",
                bindingProjectID: "   "
            ),
            ScreenplayStudioHistoryMigrationPolicy.liveDraftKey
        )
    }

    func testLiveDraftTextPersistenceKeepsMeaningfulScreenplayExactly() {
        let draft = """

        INT. DINER - NIGHT

        CLEMENTINE
        Keep the last line alive.

        """

        XCTAssertEqual(ScreenplayLiveDraftTextPersistencePolicy.draftForStorage(draft), draft)
        XCTAssertEqual(ScreenplayLiveDraftTextPersistencePolicy.restoredDraft(from: draft), draft)
    }

    func testLiveDraftTextPersistenceClearsEmptyDrafts() {
        XCTAssertNil(ScreenplayLiveDraftTextPersistencePolicy.draftForStorage("   \n\t  "))
        XCTAssertEqual(ScreenplayLiveDraftTextPersistencePolicy.restoredDraft(from: nil), "")
        XCTAssertEqual(ScreenplayLiveDraftTextPersistencePolicy.restoredDraft(from: "   \n\t  "), "")
    }

    func testRestoredLiveDraftPromotionRequiresStudioDraftAndNoProject() {
        XCTAssertTrue(ScreenplayRestoredLiveDraftProjectPromotionPolicy.shouldCreateProject(
            isStudioSurfaceActive: true,
            draft: "INT. DINER - NIGHT",
            existingProjectID: "",
            isAutoCreatingProject: false,
            createKey: "draft-key",
            lastCreateKey: ""
        ))
        XCTAssertFalse(ScreenplayRestoredLiveDraftProjectPromotionPolicy.shouldCreateProject(
            isStudioSurfaceActive: false,
            draft: "INT. DINER - NIGHT",
            existingProjectID: "",
            isAutoCreatingProject: false,
            createKey: "draft-key",
            lastCreateKey: ""
        ))
        XCTAssertFalse(ScreenplayRestoredLiveDraftProjectPromotionPolicy.shouldCreateProject(
            isStudioSurfaceActive: true,
            draft: "   ",
            existingProjectID: "",
            isAutoCreatingProject: false,
            createKey: "draft-key",
            lastCreateKey: ""
        ))
        XCTAssertFalse(ScreenplayRestoredLiveDraftProjectPromotionPolicy.shouldCreateProject(
            isStudioSurfaceActive: true,
            draft: "INT. DINER - NIGHT",
            existingProjectID: "project-existing",
            isAutoCreatingProject: false,
            createKey: "draft-key",
            lastCreateKey: ""
        ))
        XCTAssertFalse(ScreenplayRestoredLiveDraftProjectPromotionPolicy.shouldCreateProject(
            isStudioSurfaceActive: true,
            draft: "INT. DINER - NIGHT",
            existingProjectID: "",
            isAutoCreatingProject: true,
            createKey: "draft-key",
            lastCreateKey: ""
        ))
        XCTAssertFalse(ScreenplayRestoredLiveDraftProjectPromotionPolicy.shouldCreateProject(
            isStudioSurfaceActive: true,
            draft: "INT. DINER - NIGHT",
            existingProjectID: "",
            isAutoCreatingProject: false,
            createKey: "draft-key",
            lastCreateKey: "draft-key"
        ))
    }

    func testSaveFailurePresentationDistinguishesManualAutosaveAndSnapshot() {
        XCTAssertEqual(
            ScreenplayDraftSaveRecoveryPresentationPolicy.failureStatus(source: "studio_manual"),
            "Save failed"
        )
        XCTAssertEqual(
            ScreenplayDraftSaveRecoveryPresentationPolicy.failureStatus(source: "studio_conflict_resolve"),
            "Save failed"
        )
        XCTAssertEqual(
            ScreenplayDraftSaveRecoveryPresentationPolicy.failureStatus(source: "studio_snapshot"),
            "Snapshot failed"
        )
        XCTAssertEqual(
            ScreenplayDraftSaveRecoveryPresentationPolicy.failureStatus(source: "studio_autosave"),
            "Autosave failed"
        )
    }

    func testSaveFailurePresentationExplainsLocalRecoveryAndRetry() {
        let manualInfo = ScreenplayDraftSaveRecoveryPresentationPolicy.recoveryInfo(source: "studio_manual")
        XCTAssertTrue(manualInfo.contains("local draft is preserved"))
        XCTAssertTrue(manualInfo.contains("retry Save"))

        let autosaveInfo = ScreenplayDraftSaveRecoveryPresentationPolicy.recoveryInfo(source: "studio_autosave")
        XCTAssertTrue(autosaveInfo.contains("local draft is preserved"))
        XCTAssertTrue(autosaveInfo.contains("next edit"))

        XCTAssertEqual(
            ScreenplayDraftSaveRecoveryPresentationPolicy.failureError(
                source: "studio_manual",
                underlying: "The network connection was lost."
            ),
            "Save failed: The network connection was lost."
        )
    }

    func testSuccessfulSaveClearsStaleRecoveryGuidance() {
        XCTAssertTrue(
            ScreenplayDraftSaveRecoveryPresentationPolicy.shouldClearInfoAfterSuccessfulSave(
                "Autosave did not finish. Your local draft is preserved; it will retry on the next edit or you can press Save."
            )
        )
        XCTAssertTrue(
            ScreenplayDraftSaveRecoveryPresentationPolicy.shouldClearInfoAfterSuccessfulSave(
                "Kept your manual edits on the page. Save when you're ready."
            )
        )
        XCTAssertFalse(
            ScreenplayDraftSaveRecoveryPresentationPolicy.shouldClearInfoAfterSuccessfulSave(
                "Project ready."
            )
        )
    }

    func testSuccessfulDraftSaveClearsItsQueueNoticesAndPreservesOtherSyncGuidance() {
        typealias Policy = ScreenplayDraftSaveRecoveryPresentationPolicy
        XCTAssertTrue(Policy.shouldClearInfoAfterSuccessfulSave("Your draft will sync after reconnecting to this project."))
        XCTAssertTrue(Policy.shouldClearInfoAfterSuccessfulSave(Policy.PendingSaveNotice.waitingForEarlierSave.rawValue))
        XCTAssertTrue(Policy.shouldClearInfoAfterSuccessfulSave(Policy.PendingSaveNotice.waitingForConnection.rawValue))
        XCTAssertTrue(Policy.shouldClearInfoAfterSuccessfulSave(Policy.PendingSaveNotice.restoredFromQueue.rawValue))
        XCTAssertFalse(Policy.shouldClearInfoAfterSuccessfulSave("Project opened. Restore sync is pending."))
        XCTAssertFalse(Policy.shouldClearInfoAfterSuccessfulSave("Your outline change is saved locally and will retry automatically."))
    }

    func testSceneSessionRestorePolicyClearsOnlyMissingSelections() {
        let validIDs: Set<String> = ["scene-a", "scene-b"]

        XCTAssertFalse(ScreenplaySceneSessionRestorePolicy.shouldClearSelection(" scene-a ", validIDs: validIDs))
        XCTAssertTrue(ScreenplaySceneSessionRestorePolicy.shouldClearSelection("scene-old", validIDs: validIDs))
        XCTAssertFalse(ScreenplaySceneSessionRestorePolicy.shouldClearSelection("   ", validIDs: validIDs))
    }

    private func featurePlannerActionSnapshot(
        id: String = "planner-action",
        projectId: String,
        command: ScreenplayFeatureActionCommand = .writeNextScene,
        displayText: String = "Write next feature scene",
        requestID: String = "planner-request",
        submittedAt: TimeInterval = 1_700_000_000,
        routingModeRawValue: String? = nil
    ) -> ScreenplayFeaturePlannerActionSnapshot {
        ScreenplayFeaturePlannerActionSnapshot(
            id: id,
            projectId: projectId,
            projectTitle: "The Flood Courier",
            commandRawValue: command.rawValue,
            displayText: displayText,
            prompt: "Write the next scene directly into the screenplay draft.",
            currentAct: "Act II",
            sequenceLabel: "Midpoint Pressure",
            pageRangeText: "p41-p55",
            requestID: requestID,
            submittedAt: submittedAt,
            routingModeRawValue: routingModeRawValue ?? command.routingModeRawValue
        )
    }

    private func projectSummary(
        id: String,
        activeVersionId: String? = nil,
        lastVersionId: String? = nil,
        versions: [BackendScreenplayVersion]? = nil
    ) -> BackendScreenplayProjectSummary {
        BackendScreenplayProjectSummary(
            id: id,
            title: id,
            archived: nil,
            tags: nil,
            characters: nil,
            setting: nil,
            tone: nil,
            promptSeed: nil,
            logline: nil,
            themeArgument: nil,
            centralQuestion: nil,
            protagonistWant: nil,
            protagonistNeed: nil,
            antagonisticForce: nil,
            actPosition: nil,
            endingImage: nil,
            unresolvedSetups: nil,
            createdAt: nil,
            updatedAt: nil,
            versionCount: nil,
            lastPhase: nil,
            activeVersionId: activeVersionId,
            lastVersionId: lastVersionId,
            lastVersionAt: nil,
            formatScore: nil,
            storyScore: nil,
            confidenceClass: nil,
            latestExcerpt: nil,
            actCount: nil,
            sceneCount: nil,
            beatCount: nil,
            outlineUpdatedAt: nil,
            collaboratorCount: nil,
            approvedEmails: nil,
            commentCount: nil,
            lastCommentAt: nil,
            studioThreadViewState: nil,
            studioDiffAcknowledged: nil,
            studioAskNoteHistory: nil,
            collaborators: nil,
            comments: nil,
            versions: versions,
            outline: nil
        )
    }

    private func version(
        id: String,
        source: String? = nil,
        createdAt: TimeInterval? = nil,
        updatedAt: TimeInterval? = nil,
        draft: String? = nil
    ) -> BackendScreenplayVersion {
        BackendScreenplayVersion(
            id: id,
            projectId: "project",
            phase: "scene_draft",
            source: source,
            clientRequestId: nil,
            createdAt: createdAt,
            updatedAt: updatedAt,
            prompt: nil,
            notes: nil,
            formatScore: nil,
            storyScore: nil,
            confidenceClass: nil,
            warnings: nil,
            draft: draft,
            draftExcerpt: nil,
            studioWriteAnchors: nil,
            screenplayBindings: nil
        )
    }

    private func stableFingerprint(_ value: String) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in value.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1_099_511_628_211
        }
        return String(hash, radix: 16)
    }
}
