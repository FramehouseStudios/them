import XCTest
@testable import them

private final class HeldVersionReceipt: URLProtocol {
    @MainActor static var onPost: ((HeldVersionReceipt) -> Void)?
    @MainActor static var onProjectRead: ((HeldVersionReceipt) -> Void)?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        if request.httpMethod == "GET", request.url?.path == "/screenplay/projects/project-1" {
            DispatchQueue.main.async { Self.onProjectRead?(self) }
            return
        }
        if request.url?.path == "/screenplay/revision-colors" {
            reply(#"{"ranges":[]}"#)
            return
        }
        guard request.httpMethod == "POST", request.url?.path == "/screenplay/projects/project-1/version" else {
            // No session bootstrap or shared account changes in this test.
            let response = HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        DispatchQueue.main.async { Self.onPost?(self) }
    }

    override func stopLoading() {}

    func reply(_ body: String) {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class ScreenplayDraftSaveOutboxTests: XCTestCase {
    func testOrdinaryAcknowledgementCannotDiscardAnEarlierParkedConflict() async throws {
        let store = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let conflict = makeEntry(id: "conflict", draft: "Earlier unsynced words", createdAt: 100)
        try await store.enqueue(conflict)
        _ = try await store.retainConflict(projectId: "project-1", ownerUserId: "user-1")
        let newer = makeEntry(id: "newer", draft: "Different later words", createdAt: 200)
        try await store.enqueue(newer)
        let acknowledged = try await store.markSucceeded(id: newer.id, serverVersionId: "server-new")
        XCTAssertTrue(acknowledged)
        let reopened = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let retained = try await reopened.entriesForTesting()
        XCTAssertEqual(retained.map(\.id), [conflict.id])
        XCTAssertEqual(retained.first?.status, .parked)
        XCTAssertEqual(retained.first?.draft, conflict.draft)
    }

    func testExactServerConfirmationRetiresOnlyItsMatchingParkedCopy() async throws {
        let store = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let earlier = makeEntry(id: "earlier", draft: "Different unsynced words", createdAt: 100)
        let confirmed = makeEntry(id: "confirmed", draft: "Exact confirmed words", createdAt: 200)
        try await store.enqueue(earlier)
        try await store.enqueue(confirmed)
        _ = try await store.retainConflict(projectId: "project-1", ownerUserId: "user-1")
        let snapshot = try await store.pendingEntry(projectId: "project-1", ownerUserId: "user-1")
        let exactEntry = try XCTUnwrap(snapshot)
        XCTAssertEqual(exactEntry.id, confirmed.id)
        let acknowledged = try await store.markSucceeded(id: confirmed.id, serverVersionId: "server-new", expectedEntry: exactEntry)
        XCTAssertTrue(acknowledged)
        let reopened = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let retained = try await reopened.entriesForTesting()
        XCTAssertEqual(retained.map(\.id), [earlier.id])
        XCTAssertEqual(retained.first?.draft, earlier.draft)
        XCTAssertEqual(retained.first?.status, .parked)
    }

    func testLateOrdinaryAcknowledgementCannotDiscardItsParkedConflict() async throws {
        let store = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let conflict = makeEntry(id: "conflict", draft: "Writer words", createdAt: 100)
        try await store.enqueue(conflict)
        _ = try await store.retainConflict(projectId: "project-1", ownerUserId: "user-1")
        let acknowledged = try await store.markSucceeded(id: conflict.id, serverVersionId: "old-response")
        XCTAssertFalse(acknowledged, "The caller must not treat a parked save as settled.")
        let reopened = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let retained = try await reopened.entriesForTesting()
        XCTAssertEqual(retained.map(\.id), [conflict.id])
        XCTAssertEqual(retained.first?.status, .parked)
    }

    @MainActor
    func testStaleMatchingRefreshCannotEraseConflictBeforeNewerServerRefresh() async throws {
        let suite = "them.parent-conflict-authority.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ScreenplayStudioViewModel(localDraftRecoveryStore:
            ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: "recovery"),
            draftSaveOutbox: ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory))
        model.autosaveEnabled = false
        model.selectedProjectID = "project-1"
        let writer = "INT. ROOM - NIGHT\n\nHer original cafe\u{0301} words."
        let server = "INT. ROOM - NIGHT\n\nDifferent collaborator words."
        model.applyStructuralUITestDraft(server, versionID: "known-v2")
        model.fountainDraft = writer
        model.noteManualDraftEdit()
        let conflict = ScreenplayStudioViewModel.SaveConflictState(projectId: "project-1",
            baseVersionId: "server-v1", serverVersionId: "known-v2", serverDraft: server,
            serverDraftExcerpt: server, serverUpdatedAt: 200)
        model.conflictState = conflict
        for (id, draft) in [("cached-v1", writer), ("known-v2", server)] {
            let data = try JSONSerialization.data(withJSONObject: ["id": "project-1", "title": "Script",
                "activeVersionId": id, "versions": [["id": id, "draft": draft]]])
            let applied = await model.hydrateDraftRestoringQueuedSaves(from:
                try JSONDecoder().decode(BackendScreenplayProjectSummary.self, from: data))
            XCTAssertTrue(applied)
            XCTAssertEqual(model.conflictState, conflict, "A refresh is not the writer choosing a resolution.")
            XCTAssertEqual(model.latestVersionID, "known-v2")
            XCTAssertTrue(model.hasUnsavedDraftChanges)
            XCTAssertEqual(Array(model.fountainDraft.utf8), Array(writer.utf8))
        }
        model.applyServerVersionFromConflict()
        XCTAssertEqual(Array(model.fountainDraft.utf8), Array(server.utf8),
            "Explicit Load Server must remain connected.")
        XCTAssertEqual(model.latestVersionID, "known-v2")
        XCTAssertNil(model.conflictState)
        try? await Task.sleep(for: .milliseconds(1_100))
    }

    func testConfirmedAutosaveRetiresOnlyTheExactPassiveCopy() async throws {
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let draft = "Caf\u{0065}\u{0301}\r\n"
        let autosave = makeEntry(id: "passive", draft: draft)
        var manual = makeEntry(id: "manual", draft: draft, createdAt: 110, source: "studio_manual")
        manual.baseVersionId = "manual-base"
        let parked = makeEntry(id: "parked", draft: "Another writer choice.", createdAt: 120)
        try await queue.enqueue(autosave)
        try await queue.enqueue(manual)
        try await queue.enqueue(parked)
        try await queue.markParked(id: parked.id, error: ScreenplayDraftSaveOutbox.conflictReason)
        let wrongOwner = try await queue.markSatisfiedAutosave(id: autosave.id, projectId: autosave.projectId,
            ownerUserId: "other-user", confirmedDraft: draft, confirmedVersion: autosave.baseVersionId)
        let wrongBase = try await queue.markSatisfiedAutosave(id: autosave.id, projectId: autosave.projectId,
            ownerUserId: autosave.ownerUserId, confirmedDraft: draft, confirmedVersion: "another-version")
        let differentBytes = try await queue.markSatisfiedAutosave(id: autosave.id, projectId: autosave.projectId,
            ownerUserId: autosave.ownerUserId, confirmedDraft: "Café\r\n", confirmedVersion: autosave.baseVersionId)
        let explicit = try await queue.markSatisfiedAutosave(id: manual.id, projectId: manual.projectId,
            ownerUserId: manual.ownerUserId, confirmedDraft: draft, confirmedVersion: manual.baseVersionId)
        let acknowledged = try await queue.markSatisfiedAutosave(id: autosave.id, projectId: autosave.projectId,
            ownerUserId: autosave.ownerUserId, confirmedDraft: draft, confirmedVersion: autosave.baseVersionId)
        XCTAssertFalse(wrongOwner)
        XCTAssertFalse(wrongBase)
        XCTAssertFalse(differentBytes)
        XCTAssertFalse(explicit)
        XCTAssertTrue(acknowledged)
        let remaining = try await ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory).entriesForTesting()
        XCTAssertEqual(Set(remaining.map(\.id)), Set([manual.id, parked.id]))
        XCTAssertEqual(remaining.first(where: { $0.id == parked.id })?.status, .parked)
    }

    func testLateStatusCallbacksCannotReactivateConflictCopy() async throws {
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let entry = makeEntry(id: "late-callback", draft: "The writer's exact words.")
        try await queue.enqueue(entry)
        _ = try await queue.retainConflict(projectId: entry.projectId, ownerUserId: entry.ownerUserId)
        try await queue.markInflight(id: entry.id)
        try await queue.markRetryable(id: entry.id, error: "late network failure")
        try await queue.markParked(id: entry.id, error: "late unrelated failure")
        let retained = try await queue.entriesForTesting()
        XCTAssertEqual(retained.count, 1)
        XCTAssertEqual(retained.first?.status, .parked)
        XCTAssertEqual(retained.first?.lastError, ScreenplayDraftSaveOutbox.conflictReason)
        XCTAssertEqual(retained.first?.retries, 0)
        XCTAssertEqual(retained.first?.draft, entry.draft)
        let runnable = try await queue.beginNext(projectId: entry.projectId,
            ownerUserId: entry.ownerUserId, force: true)
        XCTAssertNil(runnable, "A late callback is not an explicit writer choice.")
    }

    func testOrdinarySaveCannotDispatchBeforeRestoredConflictHydrates() async throws {
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let original = makeEntry(id: "unresolved-original", draft: "Original writer words", createdAt: 100)
        try await queue.enqueue(original)
        _ = try await queue.retainConflict(projectId: original.projectId, ownerUserId: original.ownerUserId)

        // Relaunch can restore newer ordinary recovery before project detail
        // reconstructs conflictState. Its remembered base is not a writer choice.
        var restored = makeEntry(id: "restored-autosave", draft: "  Newer cafe\u{0301} words\r\n", createdAt: 200)
        restored.baseVersionId = "competing-v2"
        try await queue.enqueue(restored)
        try await queue.markInflight(id: restored.id)

        let reopened = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let copies = try await reopened.entriesForTesting()
        XCTAssertEqual(copies.map(\.id), [original.id, restored.id])
        XCTAssertEqual(copies.map(\.baseVersionId), ["server-v1", "competing-v2"],
            "Admission must not rewrite either immutable save's captured base.")
        XCTAssertEqual(copies.map { Array($0.draft.utf8) },
            [Array(original.draft.utf8), Array(restored.draft.utf8)])
        XCTAssertTrue(copies.allSatisfy { $0.status == .parked &&
            $0.lastError == ScreenplayDraftSaveOutbox.conflictReason && $0.retries == 0 },
            "An ordinary save must remain held even before conflict UI is reconstructed.")
        let runnable = try await reopened.beginNext(projectId: original.projectId,
            ownerUserId: original.ownerUserId, force: true)
        XCTAssertNil(runnable, "Only an explicit writer choice may replay this conflict chain.")
    }

    func testExplicitConflictChoiceCanDispatchWithoutReleasingOtherCopies() async throws {
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let original = makeEntry(id: "unresolved-original", createdAt: 100)
        try await queue.enqueue(original)
        _ = try await queue.retainConflict(projectId: original.projectId, ownerUserId: original.ownerUserId)
        var choice = makeEntry(id: "explicit-choice", draft: "Chosen writer words", createdAt: 200,
            source: "studio_conflict_resolve")
        choice.baseVersionId = "competing-v2"
        try await queue.enqueue(choice)
        let admitted = try await queue.markInflight(id: choice.id, resolvingConflict: true)
        XCTAssertTrue(admitted, "Keep Mine must remain connected to the canonical dispatch boundary.")
        let copies = try await queue.entriesForTesting()
        XCTAssertEqual(copies.first { $0.id == original.id }?.status, .parked)
        XCTAssertEqual(copies.first { $0.id == original.id }?.baseVersionId, "server-v1")
        XCTAssertEqual(copies.first { $0.id == choice.id }?.status, .inflight)
        XCTAssertEqual(copies.first { $0.id == choice.id }?.baseVersionId, "competing-v2")
        let replayed = try await queue.markInflight(id: original.id, resolvingConflict: true)
        XCTAssertFalse(replayed, "An allowance for a new choice cannot revive an old parked invocation.")

        // A killed process leaves the already chosen request inflight. Reload
        // changes it to pending without erasing the explicit resolution intent.
        let reopened = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let interrupted = try await reopened.entriesForTesting()
        XCTAssertEqual(interrupted.first { $0.id == choice.id }?.status, .pending)
        let resumed = try await reopened.beginNext(projectId: choice.projectId,
            ownerUserId: choice.ownerUserId, force: true)
        XCTAssertEqual(resumed?.id, choice.id)
        XCTAssertEqual(resumed?.status, .inflight)
        XCTAssertEqual(resumed?.source, "studio_conflict_resolve")
        XCTAssertEqual(resumed?.baseVersionId, "competing-v2")
        XCTAssertEqual(resumed?.draft, choice.draft)
        let retained = try await reopened.entriesForTesting()
        XCTAssertEqual(retained.first { $0.id == original.id }?.status, .parked)
        XCTAssertEqual(retained.first { $0.id == original.id }?.baseVersionId, "server-v1")
    }

    func testConflictAdmissionIsScopedToOwnerAndProject() async throws {
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let original = makeEntry(id: "unresolved-original")
        try await queue.enqueue(original)
        _ = try await queue.retainConflict(projectId: original.projectId, ownerUserId: original.ownerUserId)
        let otherOwner = makeEntry(id: "other-owner", ownerUserId: "user-2")
        let otherProject = makeEntry(id: "other-project", projectId: "project-2")
        for entry in [otherOwner, otherProject] {
            try await queue.enqueue(entry)
            let admitted = try await queue.markInflight(id: entry.id)
            XCTAssertTrue(admitted, "Another writer or project must not inherit this unresolved choice.")
        }
        let copies = try await queue.entriesForTesting()
        XCTAssertEqual(Set(copies.filter { $0.status == .inflight }.map(\.id)),
            Set([otherOwner.id, otherProject.id]))
        XCTAssertEqual(copies.first { $0.id == original.id }?.status, .parked)
        let reopened = try await ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory).entriesForTesting()
        XCTAssertEqual(Set(reopened.filter { $0.status == .pending }.map(\.id)),
            Set([otherOwner.id, otherProject.id]), "Only interrupted inflight entries become retryable after reload.")
        XCTAssertEqual(reopened.first { $0.id == original.id }?.status, .parked)
        for entry in [otherOwner, otherProject] {
            let retained = try XCTUnwrap(reopened.first { $0.id == entry.id })
            XCTAssertEqual(retained.ownerUserId, entry.ownerUserId)
            XCTAssertEqual(retained.projectId, entry.projectId)
            XCTAssertEqual(retained.baseVersionId, entry.baseVersionId)
            XCTAssertEqual(Array(retained.draft.utf8), Array(entry.draft.utf8))
        }
    }

    @MainActor
    func testRelaunchedExplicitChoiceResumesOnlyAgainstItsCapturedServerBase() async throws {
        let owner = BackendAuthClient.currentAuthSessionState().user?.userId ?? ""
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let original = makeEntry(id: "unresolved-original", draft: "Original submitted words", createdAt: 100,
            ownerUserId: owner)
        try await queue.enqueue(original)
        _ = try await queue.retainConflict(projectId: original.projectId, ownerUserId: owner)
        let raw = "  Chosen cafe\u{0301} writer words\r\n"
        var choice = makeEntry(id: "interrupted-choice", draft: raw, createdAt: 200,
            ownerUserId: owner, source: "studio_conflict_resolve")
        choice.baseVersionId = "competing-v2"
        try await queue.enqueue(choice)
        let admitted = try await queue.markInflight(id: choice.id, resolvingConflict: true)
        XCTAssertTrue(admitted)
        let reopened = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let suite = "them.relaunched-chosen-save.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let recovery = ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: "recovery")
        let model = ScreenplayStudioViewModel(localDraftRecoveryStore: recovery, draftSaveOutbox: reopened)
        model.autosaveEnabled = false
        model.selectedProjectID = original.projectId
        model.fountainDraft = ""
        let data = try JSONSerialization.data(withJSONObject: ["id": original.projectId, "title": "Script",
            "activeVersionId": "competing-v2", "versions": [["id": "competing-v2", "draft": "Collaborator words"]]])
        let project = try JSONDecoder().decode(BackendScreenplayProjectSummary.self, from: data)
        model.selectedProject = project
        let restored = await model.restorePendingDraftSaveBeforeProjectHydration()
        XCTAssertTrue(restored)
        let hydrated = await model.hydrateDraftRestoringQueuedSaves(from: project)
        XCTAssertTrue(hydrated)
        XCTAssertNil(model.conflictState, "Relaunch must not ask again for a choice already captured against this head.")
        XCTAssertEqual(model.latestVersionID, "competing-v2")
        XCTAssertEqual(Array(model.fountainDraft.utf8), Array(raw.utf8))
        XCTAssertTrue(model.hasUnsavedDraftChanges)
        let resumed = try await reopened.beginNext(projectId: original.projectId, ownerUserId: owner, force: true)
        XCTAssertEqual(resumed?.id, choice.id, "The normal post-hydration drain must still admit the chosen request.")
        XCTAssertEqual(resumed?.baseVersionId, "competing-v2")
        XCTAssertEqual(resumed.map { Array($0.draft.utf8) }, Array(raw.utf8))

        let advancedData = try JSONSerialization.data(withJSONObject: ["id": original.projectId, "title": "Script",
            "activeVersionId": "advanced-v3", "versions": [["id": "advanced-v3", "draft": "New collaborator revision"]]])
        let advanced = try JSONDecoder().decode(BackendScreenplayProjectSummary.self, from: advancedData)
        model.selectedProject = advanced
        let rechecked = await model.hydrateDraftRestoringQueuedSaves(from: advanced)
        XCTAssertTrue(rechecked)
        XCTAssertEqual(model.conflictState?.baseVersionId, "competing-v2")
        XCTAssertEqual(model.conflictState?.serverVersionId, "advanced-v3")
        XCTAssertEqual(Array(model.fountainDraft.utf8), Array(raw.utf8))
        XCTAssertTrue(model.hasUnsavedDraftChanges)
        let copies = try await ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory).entriesForTesting()
        XCTAssertEqual(copies.map(\.baseVersionId), ["server-v1", "competing-v2"])
        XCTAssertTrue(copies.allSatisfy { $0.status == .parked &&
            $0.lastError == ScreenplayDraftSaveOutbox.conflictReason })
        let blocked = try await reopened.beginNext(projectId: original.projectId, ownerUserId: owner, force: true)
        XCTAssertNil(blocked, "A newer canonical head requires a fresh explicit writer choice.")
    }

    @MainActor
    func testInterruptedKeepMineRequiresNewChoiceWhenAnotherRequestSavedIdenticalWords() async throws {
        let owner = BackendAuthClient.currentAuthSessionState().user?.userId ?? ""
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let original = makeEntry(id: "original", draft: "Earlier submitted words.", ownerUserId: owner)
        try await queue.enqueue(original)
        _ = try await queue.retainConflict(projectId: original.projectId, ownerUserId: owner)
        var choice = makeEntry(id: "keep-mine", draft: "  Chosen cafe\u{301} words.\r\n", createdAt: 200,
            ownerUserId: owner, source: "studio_conflict_resolve")
        choice.baseVersionId = "competing-v2"
        try await queue.enqueue(choice)
        let admitted = try await queue.markInflight(id: choice.id, resolvingConflict: true)
        XCTAssertTrue(admitted)

        let suite = "them.same-words-conflict.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let recovery = ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: "recovery")
        let reopened = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let model = ScreenplayStudioViewModel(localDraftRecoveryStore: recovery, draftSaveOutbox: reopened)
        model.autosaveEnabled = false
        let data = try JSONSerialization.data(withJSONObject: ["id": choice.projectId, "title": "Script",
            "activeVersionId": "advanced-v3", "versions": [["id": "advanced-v3", "projectId": choice.projectId,
                "clientRequestId": "different-request", "draft": choice.draft]]])
        let project = try JSONDecoder().decode(BackendScreenplayProjectSummary.self, from: data)
        model.selectedProjectID = project.id
        model.selectedProject = project
        let hydrated = await model.hydrateDraftRestoringQueuedSaves(from: project)
        XCTAssertTrue(hydrated)
        XCTAssertEqual(model.conflictState?.baseVersionId, choice.baseVersionId)
        XCTAssertEqual(model.conflictState?.serverVersionId, "advanced-v3")
        XCTAssertTrue(model.hasUnsavedDraftChanges)
        XCTAssertEqual(Data(model.fountainDraft.utf8), Data(choice.draft.utf8))
        let local = try XCTUnwrap(recovery.dirtyOrdinarySnapshot(ownerUserId: owner, projectId: project.id))
        XCTAssertEqual(Data(local.draft.utf8), Data(choice.draft.utf8))
        let persisted = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let copies = try await persisted.entriesForTesting()
        XCTAssertEqual(copies.map(\.id), [original.id, choice.id])
        XCTAssertEqual(copies.map(\.baseVersionId), [original.baseVersionId, choice.baseVersionId])
        XCTAssertEqual(copies.map { Data($0.draft.utf8) }, [Data(original.draft.utf8), Data(choice.draft.utf8)])
        XCTAssertTrue(copies.allSatisfy { $0.status == .parked && $0.lastError == ScreenplayDraftSaveOutbox.conflictReason })
        let next = try await persisted.beginNext(projectId: project.id, ownerUserId: owner, force: true)
        XCTAssertNil(next)

        // Relaunch once more before making the new choice. Both rows are now parked.
        let cold = ScreenplayStudioViewModel(localDraftRecoveryStore: recovery, draftSaveOutbox: persisted)
        cold.autosaveEnabled = false
        cold.selectedProjectID = project.id
        cold.selectedProject = project
        let reopenedAgain = await cold.hydrateDraftRestoringQueuedSaves(from: project)
        XCTAssertTrue(reopenedAgain)
        XCTAssertEqual(cold.conflictState?.baseVersionId, choice.baseVersionId)
        XCTAssertEqual(cold.conflictState?.serverVersionId, "advanced-v3")
        XCTAssertTrue(cold.hasUnsavedDraftChanges)
        XCTAssertEqual(Data(cold.fountainDraft.utf8), Data(choice.draft.utf8))
    }

    @MainActor
    func testRestoredConflictKeepsOriginalBaseBehindNewerHeldCopy() async throws {
        let owner = BackendAuthClient.currentAuthSessionState().user?.userId ?? ""
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let original = makeEntry(id: "unresolved-original", draft: "Submitted words", createdAt: 100,
            ownerUserId: owner)
        try await queue.enqueue(original)
        _ = try await queue.retainConflict(projectId: original.projectId, ownerUserId: owner)
        let raw = "  Newer cafe\u{0301} writer words\r\n"
        var newer = makeEntry(id: "newer-held-copy", draft: raw, createdAt: 200, ownerUserId: owner)
        newer.baseVersionId = "competing-v2"
        try await queue.enqueue(newer)
        let admitted = try await queue.markInflight(id: newer.id)
        XCTAssertFalse(admitted)
        let suite = "them.restored-conflict-admission.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let recovery = ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: "recovery")
        recovery.save(ownerUserId: owner, projectId: original.projectId, draft: raw,
            baseVersionId: "competing-v2", dirty: true, savedAt: 300)
        let data = try JSONSerialization.data(withJSONObject: ["id": original.projectId, "title": "Script",
            "activeVersionId": "competing-v2", "versions": [["id": "competing-v2", "draft": "Collaborator words"]]])
        let project = try JSONDecoder().decode(BackendScreenplayProjectSummary.self, from: data)
        let model = ScreenplayStudioViewModel(localDraftRecoveryStore: recovery, draftSaveOutbox: queue)
        model.autosaveEnabled = false
        model.selectedProjectID = original.projectId
        model.selectedProject = project
        model.applyStructuralUITestDraft("Collaborator words", versionID: "competing-v2")
        let restored = await model.restorePendingDraftSaveBeforeProjectHydration()
        XCTAssertTrue(restored)
        XCTAssertNil(model.conflictState, "The regression targets the real pre-detail admission window.")
        XCTAssertEqual(Array(model.fountainDraft.utf8), Array(raw.utf8))
        await model.manualSaveDraft()
        let held = try await ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory).entriesForTesting()
        XCTAssertEqual(held.count, 3, "The fresh manual intent must be durable without being sent.")
        XCTAssertTrue(held.allSatisfy { $0.status == .parked &&
            $0.lastError == ScreenplayDraftSaveOutbox.conflictReason && $0.retries == 0 })
        XCTAssertTrue(model.hasUnsavedDraftChanges)
        let hydrated = await model.hydrateDraftRestoringQueuedSaves(from: project)
        XCTAssertTrue(hydrated)
        XCTAssertEqual(model.conflictState?.baseVersionId, "server-v1",
            "The newest copy's remembered base must not mask the unresolved original authority.")
        XCTAssertEqual(model.conflictState?.serverVersionId, "competing-v2")
        XCTAssertEqual(model.latestVersionID, "competing-v2")
        XCTAssertEqual(Array(model.fountainDraft.utf8), Array(raw.utf8))
        XCTAssertTrue(model.hasUnsavedDraftChanges)
        XCTAssertEqual(recovery.payloads(ownerUserId: owner)[original.projectId]?["draft"] as? String, raw)
        let retained = try await ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory).entriesForTesting()
        XCTAssertEqual(retained.map(\.baseVersionId), ["server-v1", "competing-v2", "competing-v2"])
    }

    @MainActor
    func testManualSaveDuringConflictRetainsWordsWithoutReplayingTheChoice() async throws {
        let owner = BackendAuthClient.currentAuthSessionState().user?.userId ?? ""
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let suite = "them.ordinary-save-conflict.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ScreenplayStudioViewModel(localDraftRecoveryStore:
            ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: "recovery"), draftSaveOutbox: queue)
        model.autosaveEnabled = false
        let data = try JSONSerialization.data(withJSONObject: ["id": "project-1", "title": "Script"])
        model.selectedProject = try JSONDecoder().decode(BackendScreenplayProjectSummary.self, from: data)
        model.selectedProjectID = "project-1"
        let writer = "INT. ROOM - NIGHT\n\nThe writer's original cafe\u{0301} words."
        let server = "Different collaborator words."
        model.applyStructuralUITestDraft(server, versionID: "known-v2")
        model.fountainDraft = writer
        model.noteManualDraftEdit()
        try await queue.enqueue(replacingOwner(of: makeEntry(id: "submitted", draft: writer), with: owner))
        let conflict = ScreenplayStudioViewModel.SaveConflictState(projectId: "project-1",
            baseVersionId: "server-v1", serverVersionId: "known-v2", serverDraft: server,
            serverDraftExcerpt: server, serverUpdatedAt: 200)
        await model.handleDraftSaveConflict(conflict, ownerUserId: owner)
        await model.manualSaveDraft()
        XCTAssertEqual(model.conflictState, conflict)
        XCTAssertEqual(Array(model.fountainDraft.utf8), Array(writer.utf8))
        XCTAssertEqual(model.latestVersionID, "known-v2")
        XCTAssertTrue(model.hasUnsavedDraftChanges)
        let retained = try await queue.entriesForTesting()
        XCTAssertEqual(retained.count, 2, "Both immutable save intents need a local copy.")
        XCTAssertTrue(retained.allSatisfy { $0.status == .parked &&
            $0.lastError == ScreenplayDraftSaveOutbox.conflictReason && $0.retries == 0 })
        XCTAssertTrue(retained.allSatisfy { Array($0.draft.utf8) == Array(writer.utf8) })
        try? await Task.sleep(for: .milliseconds(1_100))
    }

    @MainActor
    func testQueuedUnicodeBytesSurviveCanonicallyEquivalentServerHydration() async throws {
        let owner = BackendAuthClient.currentAuthSessionState().user?.userId ?? ""
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let composed = "INT. CAF\u{00C9} - NIGHT\n\nA cup cools."
        let decomposed = "INT. CAFE\u{0301} - NIGHT\n\nA cup cools."
        XCTAssertEqual(composed, decomposed)
        XCTAssertNotEqual(Array(composed.utf8), Array(decomposed.utf8))
        let suite = "them.unicode-hydration.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ScreenplayStudioViewModel(localDraftRecoveryStore:
            ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: "recovery"), draftSaveOutbox: queue)
        model.autosaveEnabled = false
        model.selectedProjectID = "project-1"
        model.applyStructuralUITestDraft(composed, versionID: "server-v1")
        try await queue.enqueue(replacingOwner(of: makeEntry(id: "unicode-writer", draft: decomposed), with: owner))
        let data = try JSONSerialization.data(withJSONObject: ["id": "project-1", "title": "Script",
            "activeVersionId": "remote-v2", "versions": [["id": "remote-v2", "draft": composed]]])
        let applied = await model.hydrateDraftRestoringQueuedSaves(from:
            try JSONDecoder().decode(BackendScreenplayProjectSummary.self, from: data))
        XCTAssertTrue(applied)
        try? await Task.sleep(for: .milliseconds(1_100))
        XCTAssertEqual(Array(model.fountainDraft.utf8), Array(decomposed.utf8))
        XCTAssertTrue(model.hasUnsavedDraftChanges)
        let copies = try await ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory).entriesForTesting()
        XCTAssertEqual(copies.map { Array($0.draft.utf8) }, [Array(decomposed.utf8)],
            "Canonical String equality is not a receipt for these different bytes.")
    }

    @MainActor
    func testStaleMatchingMetadataCannotResolveKnownConflict() async throws {
        let owner = BackendAuthClient.currentAuthSessionState().user?.userId ?? ""
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let writer = "Writer words that still need a decision."
        let server = "Different collaborator words."
        try await queue.enqueue(replacingOwner(of: makeEntry(id: "protected-writer", draft: writer), with: owner))
        let suite = "them.stale-matching-conflict.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ScreenplayStudioViewModel(localDraftRecoveryStore:
            ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: "recovery"), draftSaveOutbox: queue)
        model.autosaveEnabled = false
        model.selectedProjectID = "project-1"
        model.applyStructuralUITestDraft(server, versionID: "known-v2")
        model.fountainDraft = writer
        model.noteManualDraftEdit()
        let conflict = ScreenplayStudioViewModel.SaveConflictState(projectId: "project-1",
            baseVersionId: "server-v1", serverVersionId: "known-v2", serverDraft: server,
            serverDraftExcerpt: server, serverUpdatedAt: 200)
        await model.handleDraftSaveConflict(conflict, ownerUserId: owner)
        XCTAssertEqual(model.conflictState, conflict)
        let data = try JSONSerialization.data(withJSONObject: ["id": "project-1", "title": "Script",
            "activeVersionId": "cached-v1", "versions": [["id": "cached-v1", "draft": writer, "updatedAt": 100]]])
        let applied = await model.hydrateDraftRestoringQueuedSaves(from:
            try JSONDecoder().decode(BackendScreenplayProjectSummary.self, from: data))
        XCTAssertTrue(applied)
        try? await Task.sleep(for: .milliseconds(1_100))
        XCTAssertEqual(model.conflictState, conflict, "Matching text cannot turn stale metadata into a writer's choice.")
        XCTAssertEqual(model.latestVersionID, "known-v2")
        XCTAssertTrue(model.hasUnsavedDraftChanges)
        XCTAssertEqual(Array(model.fountainDraft.utf8), Array(writer.utf8))
        let copies = try await ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory).entriesForTesting()
        XCTAssertEqual(copies.map(\.id), ["protected-writer"])
    }

    @MainActor
    func testMetadataReceiptRetiresOnlyMatchingCopyAndRetainsOtherConflicts() async throws {
        let owner = BackendAuthClient.currentAuthSessionState().user?.userId ?? ""
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let older = "An independently protected earlier draft."
        let confirmed = "The exact canonical head."
        try await queue.enqueue(replacingOwner(of: makeEntry(id: "older-protected", draft: older, createdAt: 100), with: owner))
        try await queue.enqueue(replacingOwner(of: makeEntry(id: "matching-head", draft: confirmed, createdAt: 101), with: owner))
        _ = try await queue.retainConflict(projectId: "project-1", ownerUserId: owner)
        let suite = "them.matching-copy-retention.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ScreenplayStudioViewModel(localDraftRecoveryStore:
            ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: "recovery"), draftSaveOutbox: queue)
        model.autosaveEnabled = false
        model.selectedProjectID = "project-1"
        let data = try JSONSerialization.data(withJSONObject: ["id": "project-1", "title": "Script",
            "activeVersionId": "confirmed-v3", "versions": [["id": "confirmed-v3", "draft": confirmed]]])
        let applied = await model.hydrateDraftRestoringQueuedSaves(from:
            try JSONDecoder().decode(BackendScreenplayProjectSummary.self, from: data))
        XCTAssertTrue(applied)
        try? await Task.sleep(for: .milliseconds(1_100))
        XCTAssertEqual(model.fountainDraft, confirmed)
        XCTAssertFalse(model.hasUnsavedDraftChanges, "Exact canonical acknowledgement remains connected.")
        let copies = try await ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory).entriesForTesting()
        XCTAssertEqual(copies.map(\.id), ["older-protected"])
        XCTAssertEqual(copies.map { Array($0.draft.utf8) }, [Array(older.utf8)])
        // A new launch must not promote A over B just because B's receipt
        // removed the newer row. A remains available for a deliberate restore.
        let secondQueue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let second = ScreenplayStudioViewModel(localDraftRecoveryStore:
            ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: "recovery"), draftSaveOutbox: secondQueue)
        second.autosaveEnabled = false
        second.selectedProjectID = "project-1"
        let reopened = await second.hydrateDraftRestoringQueuedSaves(from:
            try JSONDecoder().decode(BackendScreenplayProjectSummary.self, from: data))
        XCTAssertTrue(reopened)
        XCTAssertEqual(second.fountainDraft, confirmed)
        XCTAssertEqual(second.latestVersionID, "confirmed-v3")
        XCTAssertFalse(second.hasUnsavedDraftChanges)
        XCTAssertNil(second.conflictState)
        XCTAssertEqual(second.recoveryCandidate?.draft, older)
        XCTAssertEqual(copies.first?.supersededByVersionID, "confirmed-v3")
        let counts = await secondQueue.snapshot(ownerUserId: owner)
        XCTAssertEqual(counts.parkedCount, 0)
        let metadata = try await secondQueue.hydrationEntries(projectId: "project-1", ownerUserId: owner)
        XCTAssertNil(metadata.authority?.id)
        XCTAssertNil(metadata.pending?.id)
        second.restoreDraftFromRecovery()
        XCTAssertEqual(second.fountainDraft, older)
        XCTAssertTrue(second.hasUnsavedDraftChanges)
    }

    @MainActor
    func testMatchingWordsFromAnotherDeviceCannotAcknowledgeAnExplicitRequest() async throws {
        let owner = BackendAuthClient.currentAuthSessionState().user?.userId ?? ""
        for source in ["studio_snapshot", "studio_manual"] {
            let suite = "them.snapshot-receipt.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let directory = storageDirectory.appendingPathComponent(source)
            let words = "  Waiting for the cut.\r\n"
            let queue = ScreenplayDraftSaveOutbox(storageDirectory: directory)
            let request = makeEntry(id: "request", draft: words, ownerUserId: owner, source: source,
                                    notes: source == "studio_snapshot" ? "Undo the cut" : "")
            try await queue.enqueue(request)
            let cold = ScreenplayDraftSaveOutbox(storageDirectory: directory)
            let model = ScreenplayStudioViewModel(localDraftRecoveryStore:
                ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: "recovery"), draftSaveOutbox: cold)
            model.selectedProjectID = request.projectId
            model.autosaveEnabled = false
            let data = try JSONSerialization.data(withJSONObject: ["id": request.projectId, "title": "Sketch",
                "activeVersionId": "remote", "versions": [["id": "remote", "projectId": request.projectId,
                "clientRequestId": "foreign", "draft": words]]])
            let opened = await model.hydrateDraftRestoringQueuedSaves(from:
                try JSONDecoder().decode(BackendScreenplayProjectSummary.self, from: data))
            XCTAssertTrue(opened)
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertEqual(Data(model.fountainDraft.utf8), Data(words.utf8))
            XCTAssertTrue(model.hasUnsavedDraftChanges, source)
            let saved = try await ScreenplayDraftSaveOutbox(storageDirectory: directory).entriesForTesting()
            XCTAssertEqual(saved.map(\.id), [request.id], source)
            XCTAssertEqual(saved.map(\.source), [source])
            XCTAssertEqual(saved.map(\.notes), [request.notes])
            XCTAssertEqual(saved.map(\.baseVersionId), [request.baseVersionId])
        }
    }

    @MainActor
    func testMatchingNewerRecoveryDoesNotConfirmDifferentRunnableCut() async throws {
        let owner = BackendAuthClient.currentAuthSessionState().user?.userId ?? ""
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let cut = makeEntry(id: "cut", draft: "Partial", ownerUserId: owner)
        try await queue.enqueue(cut)
        let suite = "them.newer-undo.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: "recovery")
        let restored = "Restored.\r\n"
        store.save(ownerUserId: owner, projectId: cut.projectId, draft: restored,
                   baseVersionId: cut.baseVersionId, dirty: true, nativeEdit: true)
        let model = ScreenplayStudioViewModel(localDraftRecoveryStore: store, draftSaveOutbox: queue)
        model.autosaveEnabled = false
        model.selectedProjectID = cut.projectId
        let data = try JSONSerialization.data(withJSONObject: ["id": cut.projectId, "title": "Test",
            "activeVersionId": "foreign", "versions": [["id": "foreign", "draft": restored]]])
        let opened = await model.hydrateDraftRestoringQueuedSaves(from:
            try JSONDecoder().decode(BackendScreenplayProjectSummary.self, from: data))
        XCTAssertTrue(opened)
        XCTAssertTrue(model.hasUnsavedDraftChanges)
        XCTAssertEqual(model.fountainDraft, restored)
        XCTAssertEqual(store.dirtyOrdinarySnapshot(ownerUserId: owner, projectId: cut.projectId)?.draft, restored)
        let pending = try await queue.pendingEntry(projectId: cut.projectId, ownerUserId: owner)
        XCTAssertEqual(pending?.draft, cut.draft)
    }

    @MainActor
    func testParkedSnapshotBetweenAutosavesRemainsActionableAcrossReopens() async throws {
        let owner = BackendAuthClient.currentAuthSessionState().user?.userId ?? ""
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let latest = "The latest page.\n"
        try await queue.enqueue(makeEntry(id: "a", draft: "First", ownerUserId: owner))
        try await queue.enqueue(makeEntry(id: "b", draft: "Middle", createdAt: 101, ownerUserId: owner,
                                          source: "studio_snapshot", notes: "Before the cut"))
        try await queue.enqueue(makeEntry(id: "c", draft: latest, createdAt: 102, ownerUserId: owner))
        _ = try await queue.retainConflict(projectId: "project-1", ownerUserId: owner)
        let suite = "them.parked-snapshot.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for launch in 0..<2 {
            let cold = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
            let model = ScreenplayStudioViewModel(localDraftRecoveryStore:
                ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: "recovery"), draftSaveOutbox: cold)
            model.autosaveEnabled = false
            model.selectedProjectID = "project-1"
            let attempts = launch == 0 ? [("project-1", "v2")] :
                [("other", "v2"), ("project-1", "stale"), ("project-1", "v2")]
            for (projectID, headID) in attempts {
                let valid = projectID == "project-1" && headID == "v2"
                let data = try JSONSerialization.data(withJSONObject: ["id": "project-1", "title": "Sketch",
                    "activeVersionId": "v2", "versions": [["id": headID, "projectId": projectID,
                    "clientRequestId": "foreign", "draft": valid ? latest : "Wrong page"]]])
                let opened = await model.hydrateDraftRestoringQueuedSaves(from:
                    try JSONDecoder().decode(BackendScreenplayProjectSummary.self, from: data))
                XCTAssertEqual(opened, valid)
                XCTAssertEqual(model.conflictState?.serverVersionId, valid ? "v2" : nil)
                XCTAssertEqual(model.fountainDraft, latest)
                XCTAssertTrue(model.hasUnsavedDraftChanges)
            }
            let copies = try await cold.entriesForTesting()
            XCTAssertEqual(copies.map(\.id), ["a", "b", "c"])
            XCTAssertEqual(copies.map(\.notes), ["", "Before the cut", ""])
        }
    }

    @MainActor
    func testFirstSnapshotReconnectRequiresItsOwnReceiptEvenWhenWordsMatch() async throws {
        let owner = BackendAuthClient.currentAuthSessionState().user?.userId ?? ""
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HeldVersionReceipt.self]
        let session = URLSession(configuration: config)
        defer { HeldVersionReceipt.onProjectRead = nil; session.invalidateAndCancel() }
        let api = BackendMemoryAPI(session: session, baseURL: URL(string: "https://receipt.test")!,
            requestIdentityProvider: { _ in .init(sessionEpoch: 0, userID: "", clientToken: "", accessToken: "") })
        for own in [false, true] {
            let suite = "them.first-snapshot.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let dir = storageDirectory.appendingPathComponent(suite)
            let queue = ScreenplayDraftSaveOutbox(storageDirectory: dir)
            var entry = makeEntry(id: "first-save", draft: "First page.\r\n", ownerUserId: owner,
                                  source: "studio_snapshot", notes: "First  reading")
            entry.baseVersionId = ""
            try await queue.enqueue(entry)
            let model = ScreenplayStudioViewModel(localDraftRecoveryStore:
                ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: "recovery"),
                draftSaveOutbox: queue, draftSaveAPI: api, projectSelectionAPI: api)
            model.autosaveEnabled = false
            let version = ["id": "v1", "projectId": entry.projectId, "draft": entry.draft,
                "source": entry.source, "notes": "First reading", "clientRequestId": own ? entry.id : "other"]
            let project: [String: Any] = ["id": entry.projectId, "title": "Sketch",
                                          "activeVersionId": "v1", "versions": [version]]
            let data = try JSONSerialization.data(withJSONObject: project)
            let detail = try JSONDecoder().decode(BackendScreenplayProjectSummary.self, from: data)
            let payload = String(decoding: try JSONSerialization.data(withJSONObject: ["project": project]), as: UTF8.self)
            var read = false
            HeldVersionReceipt.onProjectRead = { request in read = true; request.reply(payload) }
            model.selectedProjectID = detail.id
            model.selectedProject = detail
            let opened = await model.hydrateDraftRestoringQueuedSaves(from: detail)
            XCTAssertTrue(opened)
            await model.resumeQueuedDraftSavesIfNeeded(force: true)
            XCTAssertTrue(read)
            let saved = try await ScreenplayDraftSaveOutbox(storageDirectory: dir).entriesForTesting()
            XCTAssertEqual(saved.map(\.notes), own ? [] : [entry.notes])
            XCTAssertEqual(model.conflictState?.serverVersionId, own ? nil : "v1")
            XCTAssertEqual(model.hasUnsavedDraftChanges, !own)
            XCTAssertEqual(Data(model.fountainDraft.utf8), Data(entry.draft.utf8))
        }
    }

    @MainActor
    func testRestoredParkedConflictStillOffersChoiceWhenHeadReturnsToItsOriginalVersion() async throws {
        let owner = BackendAuthClient.currentAuthSessionState().user?.userId ?? ""
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let entry = makeEntry(id: "interrupted", draft: "Writer's unsynced words.\r\n", ownerUserId: owner)
        try await queue.enqueue(entry)
        _ = try await queue.retainConflict(projectId: entry.projectId, ownerUserId: owner)
        let suite = "them.same-base-recovery.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ScreenplayStudioViewModel(localDraftRecoveryStore:
            ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: "recovery"),
            draftSaveOutbox: ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory))
        model.autosaveEnabled = false
        model.selectedProjectID = entry.projectId
        let data = try JSONSerialization.data(withJSONObject: ["id": entry.projectId, "title": "Project",
            "activeVersionId": entry.baseVersionId, "versions": [["id": entry.baseVersionId, "draft": "Server words."]]])
        let opened = await model.hydrateDraftRestoringQueuedSaves(from:
            try JSONDecoder().decode(BackendScreenplayProjectSummary.self, from: data))
        XCTAssertTrue(opened)
        XCTAssertEqual(model.fountainDraft, entry.draft)
        XCTAssertTrue(model.hasUnsavedDraftChanges)
        XCTAssertEqual(model.conflictState?.serverVersionId, entry.baseVersionId)
        XCTAssertEqual(model.conflictState?.serverDraft, "Server words.")
    }

    func testOrdinarySaveReceiptRetainsUnresolvedConflictCopies() async throws {
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        try await queue.enqueue(makeEntry(id: "protected", draft: "Protected earlier words.", createdAt: 100))
        _ = try await queue.retainConflict(projectId: "project-1", ownerUserId: "user-1")
        try await queue.enqueue(makeEntry(id: "ordinary", draft: "New ordinary save.", createdAt: 200))
        try await queue.markSucceeded(id: "ordinary", serverVersionId: "saved-v3")
        let copies = try await ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory).entriesForTesting()
        XCTAssertEqual(copies.map(\.id), ["protected"], "An ordinary save is not a conflict-resolution choice.")
    }

    func testOrdinaryReceiptDoesNotRebaseLaterParkedConflict() async throws {
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        try await queue.enqueue(makeEntry(id: "ordinary", draft: "Earlier save", createdAt: 100))
        try await queue.enqueue(makeEntry(id: "protected", draft: "Later protected words", createdAt: 200))
        try await queue.markParked(id: "protected", error: ScreenplayDraftSaveOutbox.conflictReason)
        let before = try await queue.entriesForTesting()
        let protected = try XCTUnwrap(before.first { $0.id == "protected" })
        try await queue.markSucceeded(id: "ordinary", serverVersionId: "saved-v3")
        let copies = try await ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory).entriesForTesting()
        XCTAssertEqual(copies, [protected], "An unrelated receipt cannot rewrite a protected copy's original base.")
    }

    func testMetadataReceiptRejectsChangedEntrySnapshot() async throws {
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        try await queue.enqueue(makeEntry(id: "writer"))
        let capturedEntry = try await queue.pendingEntry(projectId: "project-1", ownerUserId: "user-1")
        let captured = try XCTUnwrap(capturedEntry)
        _ = try await queue.retainConflict(projectId: "project-1", ownerUserId: "user-1")
        try await queue.markSucceeded(id: captured.id, serverVersionId: "metadata-v2",
            supersedesEarlierSaves: true, preserveConflictCopies: true, expectedEntry: captured)
        let retained = try await ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory).entriesForTesting()
        XCTAssertEqual(retained.map(\.id), [captured.id])
        XCTAssertEqual(retained.first?.status, .parked)
        XCTAssertEqual(retained.first?.baseVersionId, captured.baseVersionId)
        let freshEntry = try await queue.pendingEntry(projectId: "project-1", ownerUserId: "user-1")
        let fresh = try XCTUnwrap(freshEntry)
        try await queue.markSucceeded(id: fresh.id, serverVersionId: "metadata-v2",
            supersedesEarlierSaves: true, preserveConflictCopies: true, expectedEntry: fresh)
        let acknowledged = try await queue.entriesForTesting()
        XCTAssertTrue(acknowledged.isEmpty, "An unchanged exact snapshot can still be acknowledged.")
    }

    func testCanonicallyEquivalentDraftsStaySeparateSaveIntents() async throws {
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let composed = "CAF\u{00C9}"
        let decomposed = "CAFE\u{0301}"
        XCTAssertEqual(composed, decomposed)
        XCTAssertNotEqual(Array(composed.utf8), Array(decomposed.utf8))
        try await queue.enqueue(makeEntry(id: "first", draft: composed, createdAt: 100))
        do {
            try await queue.enqueue(makeEntry(id: "first", draft: decomposed, createdAt: 100))
            XCTFail("Reusing an ID for different bytes must be rejected.")
        } catch BackendMemoryAPIError.server(let status, let message) {
            XCTAssertEqual(status, 409)
            XCTAssertEqual(message, "screenplay_save_id_reused")
        }
        try await queue.enqueue(makeEntry(id: "second", draft: decomposed, createdAt: 200))
        try await queue.enqueue(makeEntry(id: "exact-duplicate", draft: decomposed, createdAt: 300))
        let copies = try await ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory).entriesForTesting()
        XCTAssertEqual(copies.map(\.id), ["first", "second"])
        XCTAssertEqual(copies.map { Array($0.draft.utf8) }, [Array(composed.utf8), Array(decomposed.utf8)])
    }

    @MainActor
    func testUnicodeEditDuringServerChoiceFetchRemainsProtected() async throws {
        let owner = BackendAuthClient.currentAuthSessionState().user?.userId ?? ""
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let composed = "CAF\u{00C9}"
        let decomposed = "CAFE\u{0301}"
        try await queue.enqueue(replacingOwner(of: makeEntry(id: "writer", draft: composed), with: owner))
        _ = try await queue.retainConflict(projectId: "project-1", ownerUserId: owner)
        let suite = "them.delayed-unicode-choice.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let deferred = DeferredConflictProject()
        let recovery = ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: "recovery")
        let model = ScreenplayStudioViewModel(localDraftRecoveryStore: recovery, draftSaveOutbox: queue,
            conflictProjectLoader: { _ in await deferred.load() })
        model.autosaveEnabled = false
        model.selectedProjectID = "project-1"
        model.fountainDraft = composed
        let conflict = ScreenplayStudioViewModel.SaveConflictState(projectId: "project-1",
            baseVersionId: "server-v1", serverVersionId: "remote", serverDraft: "",
            serverDraftExcerpt: "", serverUpdatedAt: 1)
        model.conflictState = conflict
        let task = Task { await model.loadMissingServerDraftForConflict(conflict,
            owner: ScreenplayStudioAuthContext(userID: owner,
                sessionIntentGeneration: BackendAuthClient.currentAuthSessionIntentGeneration()),
            draftAtChoice: composed, choiceTime: .now) }
        await fulfillment(of: [deferred.started], timeout: 2)
        model.fountainDraft = decomposed
        model.hasUnsavedDraftChanges = true
        recovery.save(ownerUserId: owner, projectId: "project-1", draft: decomposed,
            baseVersionId: "server-v1", dirty: true)
        let data = try JSONSerialization.data(withJSONObject: ["id": "project-1", "title": "Test",
            "activeVersionId": "remote", "versions": [["id": "remote", "draft": "Server words"]]])
        deferred.continuation?.resume(returning: try JSONDecoder().decode(BackendScreenplayProjectSummary.self, from: data))
        await task.value
        XCTAssertEqual(Array(model.fountainDraft.utf8), Array(decomposed.utf8))
        XCTAssertEqual(model.conflictState, conflict)
        XCTAssertTrue(model.hasUnsavedDraftChanges)
        let restored = try XCTUnwrap(recovery.payloads(ownerUserId: owner)["project-1"]?["draft"] as? String)
        XCTAssertEqual(Array(restored.utf8), Array(decomposed.utf8))
        let copies = try await queue.entriesForTesting()
        XCTAssertEqual(copies.map { Array($0.draft.utf8) }, [Array(composed.utf8)])
        try? await Task.sleep(nanoseconds: 1_100_000_000)
    }

    @MainActor
    func testStaleBlankObserverCannotClearQueuedWriterAuthorityOrRecovery() async throws {
        let owner = BackendAuthClient.currentAuthSessionState().user?.userId ?? ""
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let suite = "them.stale-draft-observer.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let recovery = ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: "recovery")
        let model = ScreenplayStudioViewModel(localDraftRecoveryStore: recovery, draftSaveOutbox: queue)
        model.autosaveEnabled = false
        model.selectedProjectID = "project-1"
        model.applyStructuralUITestDraft("", versionID: "server-v1")
        let writer = "INT. ROOM - NIGHT\n\nThe writer's exact offline words."
        model.fountainDraft = writer
        model.noteManualDraftEdit()
        try await queue.enqueue(replacingOwner(of: makeEntry(id: "writer", draft: writer), with: owner))

        // A queued Combine callback can start after a newer manual edit.
        // Exercise the production observer, not a duplicate policy/fake save.
        await model.handleDraftDebouncedChange("")
        XCTAssertTrue(model.hasUnsavedDraftChanges)
        XCTAssertTrue(model.isManualDraftEditing)
        XCTAssertEqual(recovery.payloads(ownerUserId: owner)["project-1"]?["draft"] as? String, writer)
        let data = try JSONSerialization.data(withJSONObject: ["id": "project-1", "title": "Script",
            "activeVersionId": "server-v1", "versions": [["id": "server-v1", "draft": ""]]])
        model.hydrateDraft(from: try JSONDecoder().decode(BackendScreenplayProjectSummary.self, from: data))
        XCTAssertEqual(model.fountainDraft, writer)
        XCTAssertTrue(model.hasUnsavedDraftChanges)
        let retained = try await queue.entriesForTesting()
        XCTAssertEqual(retained.map(\.draft), [writer])
        try? await Task.sleep(for: .milliseconds(1_100))
    }

    @MainActor
    func testParkedConflictRestoresChoiceWhenNewerRecoveryAlreadyNamesServerHead() async throws {
        // Adapt original #962's authority regression to this earlier model's
        // existing injected queue; no later transport framework is required.
        for textRestoredFirst in [false, true] {
            let owner = BackendAuthClient.currentAuthSessionState().user?.userId ?? ""
            let directory = storageDirectory.appendingPathComponent("metadata-\(textRestoredFirst)", isDirectory: true)
            let queue = ScreenplayDraftSaveOutbox(storageDirectory: directory)
            let submitted = "Earlier submitted writer words"
            try await queue.enqueue(replacingOwner(of: makeEntry(id: "retained", draft: submitted), with: owner))
            _ = try await queue.retainConflict(projectId: "project-1", ownerUserId: owner)
            let suite = "them.parked-authority.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let recovery = ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: "recovery")
            let model = ScreenplayStudioViewModel(localDraftRecoveryStore: recovery, draftSaveOutbox: queue)
            model.autosaveEnabled = false
            model.selectedProjectID = "project-1"
            model.applyStructuralUITestDraft("Collaborator words", versionID: "remote")
            let raw = "  Newer writer words cafe\u{0301}\r\n\t "
            if textRestoredFirst {
                model.fountainDraft = raw
                model.noteManualDraftEdit()
            }
            // The structural setup clears ordinary recovery; install it after.
            recovery.save(ownerUserId: owner, projectId: "project-1", draft: raw,
                baseVersionId: "remote", dirty: true, savedAt: 200)
            let data = try JSONSerialization.data(withJSONObject: ["id": "project-1", "title": "Script",
                "activeVersionId": "remote", "versions": [["id": "remote", "draft": "Collaborator words"]]])
            let applied = await model.hydrateDraftRestoringQueuedSaves(from:
                try JSONDecoder().decode(BackendScreenplayProjectSummary.self, from: data))
            XCTAssertTrue(applied)
            XCTAssertEqual(Array(model.fountainDraft.utf8), Array(raw.utf8))
            XCTAssertEqual(model.conflictState?.projectId, "project-1")
            XCTAssertEqual(model.conflictState?.baseVersionId, "server-v1")
            XCTAssertEqual(model.conflictState?.serverVersionId, "remote")
            XCTAssertTrue(model.hasUnsavedDraftChanges)
            await model.resumeQueuedDraftSavesIfNeeded(force: true)
            let retained = try await ScreenplayDraftSaveOutbox(storageDirectory: directory).entriesForTesting()
            XCTAssertEqual(retained.count, 1)
            XCTAssertEqual(retained.first?.draft, submitted)
            XCTAssertEqual(retained.first?.baseVersionId, "server-v1")
            XCTAssertEqual(retained.first?.status, .parked)
            try? await Task.sleep(nanoseconds: 1_100_000_000)
        }
    }

    @MainActor
    func testConflictChoiceSurvivesOrdinaryHydrationUntilExplicitServerChoice() async throws {
        let owner = BackendAuthClient.currentAuthSessionState().user?.userId ?? ""
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let local = "  Submitted writer words\r\n"
        try await queue.enqueue(replacingOwner(of: makeEntry(id: "submitted", draft: local,
            createdAt: Date().timeIntervalSince1970 + 300), with: owner))
        let suite = "them.conflict-refresh-choice.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ScreenplayStudioViewModel(localDraftRecoveryStore:
            ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: "recovery"), draftSaveOutbox: queue)
        model.autosaveEnabled = false
        model.selectedProjectID = "project-1"
        model.applyStructuralUITestDraft("Collaborator words", versionID: "remote")
        let conflict = ScreenplayStudioViewModel.SaveConflictState(projectId: "project-1",
            baseVersionId: "server-v1", serverVersionId: "remote", serverDraft: "Collaborator words",
            serverDraftExcerpt: "Collaborator words", serverUpdatedAt: 0)
        await model.handleDraftSaveConflict(conflict, ownerUserId: owner)
        XCTAssertEqual(model.conflictState, conflict)
        let data = try JSONSerialization.data(withJSONObject: ["id": "project-1", "title": "Script",
            "activeVersionId": "remote", "versions": [["id": "remote", "draft": "Collaborator words"]]])
        let applied = await model.hydrateDraftRestoringQueuedSaves(from:
            try JSONDecoder().decode(BackendScreenplayProjectSummary.self, from: data))
        XCTAssertTrue(applied)
        XCTAssertEqual(Array(model.fountainDraft.utf8), Array(local.utf8))
        XCTAssertEqual(model.conflictState, conflict, "A metadata refresh is not a writer's resolution.")
        XCTAssertTrue(model.hasUnsavedDraftChanges)
        model.applyServerVersionFromConflict()
        XCTAssertEqual(model.fountainDraft, "Collaborator words")
        XCTAssertEqual(model.latestVersionID, "remote")
        XCTAssertNil(model.conflictState)
        try? await Task.sleep(nanoseconds: 1_100_000_000)
        let remaining = try await queue.entriesForTesting()
        XCTAssertTrue(remaining.isEmpty, "Only the explicit server choice should discard this conflict.")
    }

    @MainActor
    func testProjectHydrationRestoresParkedWriterSaveBeforeRemoteDraft() async throws {
        // Original #928's real-model regression, seeded through the existing
        // parked-entry API so it also executes before #925 is ported here.
        let owner = BackendAuthClient.currentAuthSessionState().user?.userId ?? ""
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let local = "  Writer words cafe\u{0301}\r\n"
        try await queue.enqueue(replacingOwner(of: makeEntry(id: "parked", draft: local), with: owner))
        try await queue.markParked(id: "parked", error: ScreenplayDraftSaveOutbox.conflictReason)
        let suite = "them.parked-project-hydration.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ScreenplayStudioViewModel(localDraftRecoveryStore:
            ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: "recovery"), draftSaveOutbox: queue)
        model.autosaveEnabled = false
        model.selectedProjectID = "project-1"
        model.applyStructuralUITestDraft("Collaborator words", versionID: "remote")
        let data = try JSONSerialization.data(withJSONObject: ["id": "project-1", "title": "Test",
            "activeVersionId": "remote", "versions": [["id": "remote", "draft": "Collaborator words"]]])
        await model.hydrateDraftRestoringQueuedSaves(from:
            try JSONDecoder().decode(BackendScreenplayProjectSummary.self, from: data))
        XCTAssertEqual(Array(model.fountainDraft.utf8), Array(local.utf8))
        XCTAssertTrue(model.hasUnsavedDraftChanges)
        XCTAssertNotNil(model.conflictState)
        let copies = try await queue.entriesForTesting()
        XCTAssertEqual(copies.map(\.draft), [local])
        try? await Task.sleep(nanoseconds: 1_100_000_000)
    }

    @MainActor
    func testUnreadableQueueBlocksHydrationWithoutDiscardingPageAndValidRetryRecovers() async throws {
        try FileManager.default.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
        let manifestURL = storageDirectory.appendingPathComponent("queue.json")
        let corruptData = Data("{not-json".utf8)
        try corruptData.write(to: manifestURL)
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let suite = "them.unreadable-hydration.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ScreenplayStudioViewModel(
            localDraftRecoveryStore: ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: "recovery"),
            draftSaveOutbox: queue
        )
        model.autosaveEnabled = false
        model.selectedProjectID = "project-1"
        let visible = "INT. ROOM - NIGHT\n\nThe visible writer words.\n"
        model.applyStructuralUITestDraft(visible, versionID: "visible-base")
        let data = try JSONSerialization.data(withJSONObject: ["id": "project-1", "title": "Test",
            "activeVersionId": "remote", "versions": [["id": "remote", "draft": "Collaborator words"]]])
        let project = try JSONDecoder().decode(BackendScreenplayProjectSummary.self, from: data)
        for _ in 0..<2 {
            let applied = await model.hydrateDraftRestoringQueuedSaves(from: project)
            XCTAssertFalse(applied, "An unreadable queue is not evidence that no local saves exist.")
            XCTAssertEqual(Array(model.fountainDraft.utf8), Array(visible.utf8))
            XCTAssertEqual(model.latestVersionID, "visible-base")
            XCTAssertFalse(model.errorText.isEmpty, "The writer must be told why server text was not loaded.")
            XCTAssertEqual(try Data(contentsOf: manifestURL), corruptData)
        }

        // Only this test repairs its owned fixture. Production must never
        // replace an unreadable manifest with an empty queue automatically.
        try Data("[]".utf8).write(to: manifestURL, options: .atomic)
        let recovered = await model.hydrateDraftRestoringQueuedSaves(from: project)
        XCTAssertTrue(recovered)
        XCTAssertEqual(model.fountainDraft, "Collaborator words")
        XCTAssertEqual(model.latestVersionID, "remote")
        XCTAssertTrue(model.errorText.isEmpty, "A successful retry must clear the queue-read warning.")
        model.errorText = "Unrelated failure"
        let repeated = await model.hydrateDraftRestoringQueuedSaves(from: project)
        XCTAssertTrue(repeated)
        XCTAssertEqual(model.errorText, "Unrelated failure")
        try? await Task.sleep(nanoseconds: 1_100_000_000)
    }

    @MainActor
    func testProjectHydrationRestoresQueuedWriterSaveBeforeRemoteDraft() async throws {
        // Adapt original #928's parked-copy regression to this earlier
        // parent's active outbox, alongside the parked-conflict regression above.
        let owner = BackendAuthClient.currentAuthSessionState().user?.userId ?? ""
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let local = "Writer words cafe\u{0301}\n"
        try await queue.enqueue(replacingOwner(of: makeEntry(id: "queued", draft: local), with: owner))
        let suite = "them.project-hydration.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let recovery = ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: "recovery")
        let model = ScreenplayStudioViewModel(localDraftRecoveryStore: recovery, draftSaveOutbox: queue)
        model.autosaveEnabled = false
        model.selectedProjectID = "project-1"
        let data = try JSONSerialization.data(withJSONObject: ["id": "project-1", "title": "Test",
            "activeVersionId": "remote", "versions": [["id": "remote", "draft": "Collaborator words"]]])
        let applied = await model.hydrateDraftRestoringQueuedSaves(from:
            try JSONDecoder().decode(BackendScreenplayProjectSummary.self, from: data))
        XCTAssertTrue(applied)
        XCTAssertEqual(Array(model.fountainDraft.utf8), Array(local.utf8))
        XCTAssertTrue(model.hasUnsavedDraftChanges)
        XCTAssertNotNil(model.conflictState)
        let copies = try await queue.entriesForTesting()
        XCTAssertEqual(copies.map(\.draft), [local])
        try? await Task.sleep(nanoseconds: 1_100_000_000)
    }

    @MainActor
    func testRestoredManualSaveDoesNotGenerateAnotherAutosaveDuringBackoff() async throws {
        let owner = BackendAuthClient.currentAuthSessionState().user?.userId ?? ""
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let suite = "them.open-during-backoff.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let recovery = ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: "recovery")
        let project = try JSONDecoder().decode(BackendScreenplayProjectSummary.self, from:
            Data(#"{"id":"project-1","title":"Sketch","activeVersionId":"server-v1","versions":[{"id":"server-v1","projectId":"project-1","draft":"Previous page."}]}"#.utf8))
        let manual = "A manual edit.   \r\n"
        try await queue.enqueue(makeEntry(id: "manual", draft: manual, ownerUserId: owner, source: "studio_manual"))
        try await queue.markRetryable(id: "manual", error: "offline", now: Date().addingTimeInterval(120))
        let model = ScreenplayStudioViewModel(localDraftRecoveryStore: recovery, draftSaveOutbox: queue)
        model.selectedProjectID = project.id
        model.selectedProject = project
        let applied = await model.hydrateDraftRestoringQueuedSaves(from: project)
        XCTAssertTrue(applied)
        // Let the actual Combine observer run with no new typing and a delayed retry.
        try await Task.sleep(for: .milliseconds(1400))
        let restored = try await queue.entriesForTesting()
        XCTAssertEqual(restored.map(\.id), ["manual"])
        XCTAssertEqual(Data(model.fountainDraft.utf8), Data(manual.utf8))
        XCTAssertTrue(model.hasUnsavedDraftChanges)

        // An actual keystroke while the same retry waits must still be saved.
        let edit = manual + "Another line.\n"
        model.publishNativeEditorDraft(edit)
        model.noteManualDraftEdit()
        for _ in 0..<80 {
            if try await queue.entriesForTesting().last?.draft.utf8.elementsEqual(edit.utf8) == true { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let reopened = try await ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory).entriesForTesting()
        XCTAssertEqual(reopened.map(\.source), ["studio_manual", "studio_autosave"])
        XCTAssertEqual(reopened.map { Data($0.draft.utf8) }, [Data(manual.utf8), Data(edit.utf8)])
    }

    @MainActor
    func testPreselectionMirrorCannotHideQueuedWordsWhenCollaboratorChangedPage() async throws {
        let owner = BackendAuthClient.currentAuthSessionState().user?.userId ?? ""
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let suite = "them.cold-competing-edit.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let recovery = ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: "recovery")
        let project = try JSONDecoder().decode(BackendScreenplayProjectSummary.self, from:
            Data(#"{"id":"project-1","title":"Sketch","activeVersionId":"server-v2","versions":[{"id":"server-v2","projectId":"project-1","draft":"Collaborator edit."}]}"#.utf8))
        let manual = "Local edit. \n"
        try await queue.enqueue(makeEntry(id: "manual", draft: manual, ownerUserId: owner, source: "studio_manual"))
        let model = ScreenplayStudioViewModel(localDraftRecoveryStore: recovery, draftSaveOutbox: queue)
        model.fountainDraft = manual
        await model.handleDraftDebouncedChange(manual)
        model.selectedProjectID = project.id
        model.selectedProject = project
        let applied = await model.hydrateDraftRestoringQueuedSaves(from: project)
        XCTAssertTrue(applied)
        XCTAssertEqual(model.conflictState?.serverVersionId, "server-v2")
        XCTAssertEqual(model.conflictState?.baseVersionId, "server-v1")
        XCTAssertEqual(Data(model.fountainDraft.utf8), Data(manual.utf8))
        XCTAssertTrue(model.hasUnsavedDraftChanges)
        let retained = try await queue.entriesForTesting()
        XCTAssertEqual(retained.map(\.id), ["manual"])
        XCTAssertEqual(recovery.dirtyOrdinarySnapshot(ownerUserId: owner, projectId: project.id)?.draft, manual)
    }

    @MainActor
    func testColdLaunchMirrorCannotQueueItselfBehindManualSave() async throws {
        let owner = BackendAuthClient.currentAuthSessionState().user?.userId ?? ""
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let suite = "them.cold-mirror.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let recovery = ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: "recovery")
        let seed = "INT. ROOM - NIGHT\n\nHe waits, still."
        let manual = seed + "\n\nWriter's added line.\n"
        let project = try JSONDecoder().decode(BackendScreenplayProjectSummary.self, from:
            JSONSerialization.data(withJSONObject: ["id": "project-1", "title": "Sketch", "activeVersionId": "server-v1",
                "versions": [["id": "server-v1", "projectId": "project-1", "draft": seed]]]))
        try await queue.enqueue(makeEntry(id: "manual", draft: manual, ownerUserId: owner, source: "studio_manual"))
        let model = ScreenplayStudioViewModel(localDraftRecoveryStore: recovery, draftSaveOutbox: queue)
        model.fountainDraft = seed
        model.selectedProjectID = project.id
        model.selectedProject = project
        XCTAssertTrue(model.debugLoadedDraftProjectID.isEmpty)

        // The mirror observation settles after selection, before project detail.
        await model.handleDraftDebouncedChange(seed)
        let beforeDetail = try await queue.entriesForTesting()
        XCTAssertEqual(beforeDetail.map(\.draft), [manual])
        XCTAssertNil(recovery.dirtyOrdinarySnapshot(ownerUserId: owner, projectId: project.id))
        model.autosaveEnabled = false
        let hydrated = await model.hydrateDraftRestoringQueuedSaves(from: project)
        XCTAssertTrue(hydrated)
        XCTAssertEqual(Data(model.fountainDraft.utf8), Data(manual.utf8))
        XCTAssertEqual(model.debugLoadedDraftProjectID, project.id)
        XCTAssertTrue(model.hasUnsavedDraftChanges)
    }

    @MainActor
    func testTypingWhileOpeningNamedDraftSurvivesFirstHydration() async throws {
        let owner = BackendAuthClient.currentAuthSessionState().user?.userId ?? ""
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let suite = "them.edit-during-open.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let recovery = ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: "recovery")
        let project = try JSONDecoder().decode(BackendScreenplayProjectSummary.self, from:
            Data(#"{"id":"project-1","title":"Sketch","activeVersionId":"server-v1","versions":[{"id":"server-v1","projectId":"project-1","draft":"Previous page."}]}"#.utf8))
        let manual = "The writer's offline page.\n"
        let edited = manual + "One more line.   \n"
        for hasQueuedSave in [false, true] {
            if hasQueuedSave {
                // The device clock can shift between the old request and today's opening keystroke.
                try await queue.enqueue(makeEntry(id: "manual", draft: manual, createdAt: Date().timeIntervalSince1970 + 300,
                    ownerUserId: owner, source: "studio_manual"))
            }
            let model = ScreenplayStudioViewModel(localDraftRecoveryStore: recovery, draftSaveOutbox: queue)
            model.autosaveEnabled = false
            model.hydrateDraft(from: try JSONDecoder().decode(BackendScreenplayProjectSummary.self, from:
                Data(#"{"id":"","title":"Blank","versions":[]}"#.utf8)))
            model.selectedProjectID = project.id
            model.selectedProject = project
            model.publishNativeEditorDraft(edited)
            model.noteManualDraftEdit()
            XCTAssertTrue(model.debugLoadedDraftProjectID.isEmpty)
            await model.handleDraftDebouncedChange(edited)
            XCTAssertEqual(recovery.dirtyOrdinarySnapshot(ownerUserId: owner, projectId: project.id)?.draft, edited)

            let hydrated = await model.hydrateDraftRestoringQueuedSaves(from: project)
            XCTAssertTrue(hydrated)
            XCTAssertEqual(model.debugLoadedDraftProjectID, project.id)
            XCTAssertEqual(model.latestVersionID, hasQueuedSave ? "server-v1" : "")
            XCTAssertEqual(Data(model.fountainDraft.utf8), Data(edited.utf8))
            let kept = try XCTUnwrap(recovery.dirtyOrdinarySnapshot(ownerUserId: owner, projectId: project.id))
            XCTAssertEqual(kept.baseVersionId, hasQueuedSave ? "server-v1" : "")
            XCTAssertEqual(Data(kept.draft.utf8), Data(edited.utf8))
            XCTAssertTrue(model.hasUnsavedDraftChanges)
            if hasQueuedSave {
                // Quit before the autosave delay, then return to the same project.
                let reopenedQueue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
                let reopened = ScreenplayStudioViewModel(localDraftRecoveryStore:
                    ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: "recovery"), draftSaveOutbox: reopenedQueue)
                reopened.selectedProjectID = project.id
                reopened.selectedProject = project
                let restored = await reopened.hydrateDraftRestoringQueuedSaves(from: project)
                XCTAssertTrue(restored)
                XCTAssertEqual(Data(reopened.fountainDraft.utf8), Data(edited.utf8))
                await reopened.handleDraftDebouncedChange(reopened.fountainDraft)
                let rows = try await reopenedQueue.entriesForTesting()
                XCTAssertEqual(rows.map { Data($0.draft.utf8) }, [Data(manual.utf8), Data(edited.utf8)])
                let savedEdit = try XCTUnwrap(recovery.dirtyOrdinarySnapshot(ownerUserId: owner, projectId: project.id))
                XCTAssertNotNil(savedEdit.localEditRevision)
                let last = try XCTUnwrap(rows.last)
                XCTAssertEqual(last.localEditRevision, savedEdit.localEditRevision)
                XCTAssertFalse(last.predatesRecovery(revision: savedEdit.localEditRevision, savedAt: last.createdAt + 900))
            }
        }
    }

    func testRebaseAfterRollbackReleasesWaitingUndo() async throws {
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let cut = makeEntry(id: "cut", draft: "Cut", createdAt: 600)
        let undo = makeEntry(id: "undo", draft: "Original", createdAt: 601)
        for edit in [cut, undo] { try await queue.enqueue(edit) }
        let first = try await queue.beginNext(projectId: cut.projectId, ownerUserId: cut.ownerUserId,
            now: Date(timeIntervalSince1970: 300))
        XCTAssertEqual(first?.id, cut.id)
        try await queue.markSucceeded(id: cut.id, serverVersionId: "v2", now: Date(timeIntervalSince1970: 301))
        let second = try await queue.beginNext(projectId: cut.projectId, ownerUserId: cut.ownerUserId,
            now: Date(timeIntervalSince1970: 302))
        XCTAssertEqual(second?.id, undo.id)
        XCTAssertEqual(second?.baseVersionId, "v2")
    }

    func testUndoOrderSurvivesClockReversalAndRelaunch() async throws {
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let cut = makeEntry(id: "z-cut", draft: "Cut", createdAt: 600)
        let undo = makeEntry(id: "b-undo", draft: "Original\n", createdAt: 300)
        let next = makeEntry(id: "a-next", draft: "Original\nAction.\n", createdAt: 300)
        for edit in [cut, undo, next] { try await queue.enqueue(edit) }
        let reopened = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let rows = try await reopened.entriesForTesting()
        XCTAssertEqual(rows.map(\.id), [cut.id, undo.id, next.id])
        let first = try await reopened.beginNext(projectId: cut.projectId, ownerUserId: cut.ownerUserId,
            now: Date(timeIntervalSince1970: 301))
        XCTAssertEqual(first?.id, cut.id)
        try await reopened.markSucceeded(id: cut.id, serverVersionId: "v2", supersedesEarlierSaves: true)
        let remaining = try await reopened.entriesForTesting()
        XCTAssertEqual(remaining.map(\.id), [undo.id, next.id])
        XCTAssertEqual(remaining.map(\.baseVersionId), ["v2", "v2"])
    }

    @MainActor
    func testUnassignedOpeningEditCannotBecomeAnotherProjectsDraft() async throws {
        let owner = BackendAuthClient.currentAuthSessionState().user?.userId ?? ""
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let suite = "them.live-during-open.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let recovery = ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: "recovery")
        let model = ScreenplayStudioViewModel(localDraftRecoveryStore: recovery, draftSaveOutbox: queue)
        model.hydrateDraft(from: try JSONDecoder().decode(BackendScreenplayProjectSummary.self, from:
            Data(#"{"id":"","title":"Blank","versions":[]}"#.utf8)))
        let live = "The unassigned page.  \n"
        model.publishNativeEditorDraft(live)
        model.noteManualDraftEdit()
        let next = try JSONDecoder().decode(BackendScreenplayProjectSummary.self, from:
            Data(#"{"id":"project-1","title":"Existing project","versions":[]}"#.utf8))
        try await queue.enqueue(makeEntry(id: "existing", ownerUserId: owner))
        model.selectedProjectID = next.id
        model.selectedProject = next
        let opened = await model.hydrateDraftRestoringQueuedSaves(from: next)
        XCTAssertFalse(opened)
        XCTAssertTrue(model.selectedProjectID.isEmpty)
        XCTAssertNil(model.selectedProject)
        XCTAssertEqual(Data(model.fountainDraft.utf8), Data(live.utf8))
        XCTAssertTrue(model.hasUnsavedDraftChanges)
        XCTAssertNil(recovery.dirtyOrdinarySnapshot(ownerUserId: owner, projectId: next.id))
        let rows = try await queue.entriesForTesting()
        XCTAssertEqual(rows.map(\.id), ["existing"])
    }

    @MainActor
    func testEditDuringProjectSwitchStaysWithDisplayedPage() async throws {
        let owner = BackendAuthClient.currentAuthSessionState().user?.userId ?? ""
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let suite = "them.switch-during-edit.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let recovery = ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: "recovery")
        let second = try JSONDecoder().decode(BackendScreenplayProjectSummary.self, from:
            Data(#"{"id":"project-2","title":"Sketch","activeVersionId":"server-v1","versions":[{"id":"server-v1","projectId":"project-2","draft":"B before the save."}]}"#.utf8))
        try await queue.enqueue(makeEntry(id: "B-manual", draft: "B from the writer.\n",
            projectId: second.id, ownerUserId: owner, source: "studio_manual"))

        for firstWasHydrated in [false, true] {
            let model = ScreenplayStudioViewModel(localDraftRecoveryStore: recovery, draftSaveOutbox: queue)
            model.autosaveEnabled = false
            model.hydrateDraft(from: try JSONDecoder().decode(BackendScreenplayProjectSummary.self, from:
                Data(#"{"id":"","title":"Blank","versions":[]}"#.utf8)))
            model.selectedProjectID = "project-1"
            if firstWasHydrated {
                model.applyStructuralUITestDraft("A from the writer.", versionID: "A1")
            } else {
                model.publishNativeEditorDraft("A from the writer.")
                model.noteManualDraftEdit()
            }
            // Selection changed, but the first project's text is still visible.
            model.selectedProjectID = second.id
            model.selectedProject = second
            let outgoing = "A's edit during selection. \n"
            model.publishNativeEditorDraft(outgoing)
            model.noteManualDraftEdit()
            await model.handleDraftDebouncedChange(outgoing)
            await model.manualSaveDraft()
            let pending = try await queue.entriesForTesting()
            XCTAssertEqual(pending.map(\.id), ["B-manual"])
            XCTAssertEqual(recovery.dirtyOrdinarySnapshot(ownerUserId: owner, projectId: "project-1")?.draft, outgoing)
            XCTAssertNotEqual(recovery.dirtyOrdinarySnapshot(ownerUserId: owner, projectId: second.id)?.draft, outgoing)
            let applied = await model.hydrateDraftRestoringQueuedSaves(from: second)
            XCTAssertTrue(applied)
            XCTAssertEqual(model.fountainDraft, "B from the writer.\n")
            XCTAssertEqual(model.debugLoadedDraftProjectID, second.id)

            let first = try JSONDecoder().decode(BackendScreenplayProjectSummary.self, from:
                Data(#"{"id":"project-1","title":"Sketch","activeVersionId":"A1","versions":[{"id":"A1","projectId":"project-1","draft":"A from the writer."}]}"#.utf8))
            model.selectedProjectID = first.id
            model.selectedProject = first
            let returned = await model.hydrateDraftRestoringQueuedSaves(from: first)
            XCTAssertTrue(returned)
            XCTAssertEqual(model.recoveryCandidate?.draft, outgoing)
            await model.handleDraftDebouncedChange(model.fountainDraft)
            XCTAssertEqual(model.recoveryCandidate?.draft, outgoing)
            XCTAssertEqual(recovery.dirtyOrdinarySnapshot(ownerUserId: owner, projectId: first.id)?.draft, outgoing)
        }
        let rows = try await queue.entriesForTesting()
        XCTAssertEqual(rows.map(\.draft), ["B from the writer.\n"])
    }

    private let heldCut = "Cafe\u{301}\r\n"
    private var heldOriginal: String { heldCut + "Last line.  \r\n" }

    @MainActor
    private func saveWithHeldReceipt(returnedDraft: String, whileWaiting: (ScreenplayStudioViewModel) async -> Void)
        async throws -> (ScreenplayStudioViewModel, String) {
        let domain = "them.held-receipt.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HeldVersionReceipt.self]
        let session = URLSession(configuration: config)
        defer { HeldVersionReceipt.onPost = nil; session.invalidateAndCancel() }
        let api = BackendMemoryAPI(session: session, baseURL: URL(string: "https://receipt.test")!,
            requestIdentityProvider: { _ in .init(sessionEpoch: 0, userID: "", clientToken: "", accessToken: "") })
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let recovery = ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: "recovery")
        let model = ScreenplayStudioViewModel(localDraftRecoveryStore: recovery, draftSaveOutbox: queue, draftSaveAPI: api)
        let project = try JSONDecoder().decode(BackendScreenplayProjectSummary.self, from:
            Data(#"{"id":"project-1","title":"Held receipt"}"#.utf8))
        model.selectedProjectID = project.id
        model.selectedProject = project
        model.autosaveEnabled = false
        model.applyStructuralUITestDraft(heldOriginal, versionID: "v1")
        model.fountainDraft = heldCut
        model.noteManualDraftEdit()
        let posted = expectation(description: "Waiting on the first draft save")
        var held: HeldVersionReceipt?
        HeldVersionReceipt.onPost = { request in
            guard held == nil else {
                XCTFail("Unexpected second save")
                request.reply("{}")
                return
            }
            held = request
            posted.fulfill()
        }
        let first = Task { await model.manualSaveDraft() }
        await fulfillment(of: [posted], timeout: 3)
        let request = try XCTUnwrap(held)
        let inflight = try await queue.entriesForTesting()
        XCTAssertEqual(inflight.map(\.status), [.inflight])
        let requestID = try XCTUnwrap(inflight.first?.id)
        let response = try JSONSerialization.data(withJSONObject: ["version": ["id": "v2", "projectId": project.id,
            "draft": returnedDraft, "clientRequestId": requestID]])
        await whileWaiting(model)
        request.reply(String(decoding: response, as: UTF8.self))
        await first.value
        return (model, requestID)
    }

    @MainActor
    func testIdenticalManualSaveWhileAwaitingExactReceiptDoesNotStayDirty() async throws {
        let (model, _) = try await saveWithHeldReceipt(returnedDraft: heldCut) { await $0.manualSaveDraft() }
        let entries = try await ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory).entriesForTesting()
        XCTAssertTrue(entries.isEmpty)
        XCTAssertEqual(model.latestVersionID, "v2")
        XCTAssertFalse(model.hasUnsavedDraftChanges)
        XCTAssertEqual(model.autosaveStatusText, "Saved now")
    }

    @MainActor
    func testRejectedExactReceiptRetainsPendingUndoSnapshotAcrossRelaunch() async throws {
        let (model, requestID) = try await saveWithHeldReceipt(returnedDraft: "Café\r\n") { model in
            model.fountainDraft = heldOriginal
            model.noteManualDraftEdit()
            model.snapshotLabel = "Undo the cut"
            await model.createRevisionSnapshot()
        }
        let cold = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let entries = try await cold.entriesForTesting()
        XCTAssertEqual(entries.map(\.status), [.parked, .pending])
        XCTAssertEqual(entries.map { Data($0.draft.utf8) }, [Data(heldCut.utf8), Data(heldOriginal.utf8)])
        XCTAssertEqual(entries.map(\.baseVersionId), ["v1", "v1"])
        XCTAssertEqual(entries.map(\.source), ["studio_manual", "studio_snapshot"])
        XCTAssertEqual(entries.map(\.notes), ["", "Undo the cut"])
        XCTAssertEqual(entries.first?.id, requestID)
        XCTAssertTrue(model.hasUnsavedDraftChanges)
        let owner = BackendAuthClient.currentAuthSessionState().user?.userId ?? ""
        let next = try await cold.beginNext(projectId: model.selectedProjectID, ownerUserId: owner, force: true)
        XCTAssertEqual(next?.source, "studio_snapshot")
        XCTAssertEqual(next?.id, entries.last?.id)
    }

    @MainActor
    func testUndoBackToAcknowledgedPageFollowsPendingCut() async throws {
        let owner = BackendAuthClient.currentAuthSessionState().user?.userId ?? ""
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let domain = "them.undo-order.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let recovery = ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: "recovery")
        let model = ScreenplayStudioViewModel(localDraftRecoveryStore: recovery, draftSaveOutbox: queue)
        let original = "INT. ROOM - DAY\n\nThe note flutters.\n"
        let cut = "INT. ROOM - DAY\n"
        let project = try JSONDecoder().decode(BackendScreenplayProjectSummary.self, from:
            Data(#"{"id":"project-1","title":"Undo"}"#.utf8))
        model.selectedProjectID = project.id
        model.selectedProject = project
        model.autosaveEnabled = true
        model.applyStructuralUITestDraft(original, versionID: "server-v1")
        model.fountainDraft = cut
        model.noteManualDraftEdit()
        try await queue.enqueue(replacingOwner(of: makeEntry(id: "cut", draft: cut), with: owner))
        try await queue.markInflight(id: "cut")
        model.fountainDraft = original
        model.noteManualDraftEdit()
        XCTAssertEqual(recovery.dirtyOrdinarySnapshot(ownerUserId: owner, projectId: project.id)?.draft, original)
        await model.handleDraftDebouncedChange(original)
        model.autosaveEnabled = false
        XCTAssertTrue(model.hasUnsavedDraftChanges)
        let persisted = try await ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory).entriesForTesting()
        XCTAssertEqual(persisted.map { Data($0.draft.utf8) }, [Data(cut.utf8), Data(original.utf8)])
        XCTAssertEqual(recovery.dirtyOrdinarySnapshot(ownerUserId: owner, projectId: project.id)?.draft, original)
        // A fresh model must retain the restored words when stale detail still
        // shows that same original, and when a previous POST lost its response.
        let restarted = ScreenplayStudioViewModel(localDraftRecoveryStore: recovery,
            draftSaveOutbox: ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory))
        restarted.selectedProjectID = project.id
        restarted.selectedProject = project
        restarted.autosaveEnabled = false
        for (version, requestID, text) in [("server-v1", "old", original), ("server-v2", "cut", cut)] {
            let json = try JSONSerialization.data(withJSONObject: ["id": project.id, "title": "Undo",
                "activeVersionId": version, "versions": [["id": version, "projectId": project.id,
                    "clientRequestId": requestID, "draft": text]]])
            let detail = try JSONDecoder().decode(BackendScreenplayProjectSummary.self, from: json)
            let restored = await restarted.hydrateDraftRestoringQueuedSaves(from: detail)
            XCTAssertTrue(restored)
            XCTAssertNil(restarted.conflictState)
            XCTAssertTrue(restarted.hasUnsavedDraftChanges)
            XCTAssertEqual(Data(restarted.fountainDraft.utf8), Data(original.utf8))
            XCTAssertEqual(recovery.dirtyOrdinarySnapshot(ownerUserId: owner, projectId: project.id)?.draft, original)
        }

    }

    @MainActor
    func testConflictOnEarlierCutPreservesManualUndoMatchingCompetingDraft() async throws {
        let owner = BackendAuthClient.currentAuthSessionState().user?.userId ?? ""
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let suite = "them.undo-conflict.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let recovery = ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: "recovery")
        let model = ScreenplayStudioViewModel(localDraftRecoveryStore: recovery, draftSaveOutbox: queue)
        model.autosaveEnabled = false
        let cut = makeEntry(id: "cut", draft: "INT. ROOM - DAY\r\n", ownerUserId: owner)
        let original = cut.draft + "\r\nThe note flutters.  \r\n"
        model.selectedProjectID = cut.projectId
        model.applyStructuralUITestDraft(original, versionID: cut.baseVersionId)
        model.fountainDraft = cut.draft
        model.noteManualDraftEdit()
        try await queue.enqueue(cut)
        try await queue.markInflight(id: cut.id)
        model.fountainDraft = original
        model.noteManualDraftEdit()

        // The cut's conflict arrives before the Undo's debounced observer runs.
        let conflict = ScreenplayStudioViewModel.SaveConflictState(projectId: cut.projectId,
            baseVersionId: cut.baseVersionId, serverVersionId: "competing-v2", serverDraft: original,
            serverDraftExcerpt: original, serverUpdatedAt: 200)
        await model.handleDraftSaveConflict(conflict, ownerUserId: owner)
        XCTAssertEqual(Data(model.fountainDraft.utf8), Data(original.utf8))
        await model.handleDraftDebouncedChange(original)
        XCTAssertEqual(model.conflictState, conflict)
        XCTAssertTrue(model.hasUnsavedDraftChanges)
        XCTAssertEqual(Data(model.fountainDraft.utf8), Data(original.utf8))
        let local = try XCTUnwrap(recovery.dirtyOrdinarySnapshot(ownerUserId: owner, projectId: cut.projectId))
        XCTAssertEqual(Data(local.draft.utf8), Data(original.utf8))
        let copies = try await ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory).entriesForTesting()
        XCTAssertEqual(copies.map(\.id), [cut.id])
        XCTAssertEqual(copies.map(\.status), [.parked])
        XCTAssertEqual(copies.map { Data($0.draft.utf8) }, [Data(cut.draft.utf8)])

        let data = try JSONSerialization.data(withJSONObject: ["id": cut.projectId, "title": "Script",
            "activeVersionId": "competing-v2", "versions": [["id": "competing-v2", "draft": original]]])
        let project = try JSONDecoder().decode(BackendScreenplayProjectSummary.self, from: data)
        let cold = ScreenplayStudioViewModel(localDraftRecoveryStore: recovery,
            draftSaveOutbox: ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory))
        cold.autosaveEnabled = false
        cold.selectedProjectID = project.id
        cold.selectedProject = project
        let hydrated = await cold.hydrateDraftRestoringQueuedSaves(from: project)
        XCTAssertTrue(hydrated)
        XCTAssertEqual(cold.conflictState?.serverVersionId, "competing-v2")
        XCTAssertTrue(cold.hasUnsavedDraftChanges)
        XCTAssertEqual(Data(cold.fountainDraft.utf8), Data(original.utf8))
    }

    func testUndoCannotBeDeduplicatedAcrossCutOrSettledByStaleMetadata() async throws {
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let original = "INT. EMPTY ROOM - DAY\n"
        let cut = "INT. EMPTY ROOM - DAY"
        try await queue.enqueue(makeEntry(id: "first", draft: original, createdAt: 100))
        try await queue.markInflight(id: "first")
        try await queue.enqueue(makeEntry(id: "cut", draft: cut, createdAt: 200))
        let undo = makeEntry(id: "undo", draft: original, createdAt: 300)
        try await queue.enqueue(undo)
        try await queue.enqueue(makeEntry(id: "same-undo", draft: original, createdAt: 400))
        let stale = try await queue.markSucceeded(id: undo.id, serverVersionId: "server-v1",
            supersedesEarlierSaves: true, preserveConflictCopies: true, expectedEntry: undo)
        XCTAssertFalse(stale)
        let beforeDrain = try await queue.entriesForTesting()
        XCTAssertEqual(beforeDrain.map(\.id), ["first", "cut", "undo"])
        try await queue.markSucceeded(id: "first", serverVersionId: "v2")
        let afterFirst = try await queue.entriesForTesting()
        XCTAssertEqual(afterFirst.map(\.id), ["cut", "undo"])
        XCTAssertEqual(afterFirst.map(\.baseVersionId), ["v2", "v2"])
        try await queue.markSucceeded(id: "cut", serverVersionId: "v3")
        let reopened = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let next = try await reopened.beginNext(projectId: "project-1", ownerUserId: "user-1", force: true)
        XCTAssertEqual(next?.id, "undo")
        XCTAssertEqual(next?.draft.utf8.count, original.utf8.count)
        XCTAssertEqual(next?.baseVersionId, "v3")
    }

    @MainActor
    func testBoundaryWhitespaceEditStaysDirtyThroughDebounce() async throws {
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let suite = "them.boundary-save.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let recovery = ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: "recovery")
        let model = ScreenplayStudioViewModel(localDraftRecoveryStore: recovery, draftSaveOutbox: queue)
        model.autosaveEnabled = false
        model.selectedProjectID = "project-1"
        let saved = "  INT. ROOM - NIGHT\r\nWriter words.\r\n"
        model.applyStructuralUITestDraft(saved, versionID: "saved")
        model.fountainDraft = saved + "\n"
        model.noteManualDraftEdit()
        try? await Task.sleep(nanoseconds: 1_100_000_000)
        XCTAssertTrue(model.hasUnsavedDraftChanges)
        XCTAssertEqual(Array(model.fountainDraft.utf8), Array((saved + "\n").utf8))
        let owner = BackendAuthClient.currentAuthSessionState().user?.userId ?? ""
        XCTAssertEqual(recovery.payloads(ownerUserId: owner)["project-1"]?["draft"] as? String, saved + "\n")
    }

    func testQueueDoesNotCoalesceWhitespaceDistinctWriterDrafts() async throws {
        let store = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let drafts = ["Writer words", "Writer words\n", "  Writer words\r\n", "Writer words\r\n"]
        for (index, draft) in drafts.enumerated() {
            try await store.enqueue(makeEntry(id: "exact-\(index)", draft: draft, createdAt: Double(index + 100)))
        }
        let restored = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let copies = try await restored.entriesForTesting()
        XCTAssertEqual(copies.map(\.draft), drafts)
    }

    func testSaveIdentifierRejectsWhitespaceDistinctReuse() async throws {
        let store = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        try await store.enqueue(makeEntry(id: "exact-id", draft: "Writer words"))
        do {
            try await store.enqueue(makeEntry(id: "exact-id", draft: "Writer words\n"))
            XCTFail("A changed payload must not acknowledge the earlier request.")
        } catch BackendMemoryAPIError.server(let status, _) { XCTAssertEqual(status, 409) }
    }

    func testQueueRetainsUnicodeByteDistinctWriterDrafts() async throws {
        let store = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let drafts = ["Caf\u{00e9}", "Cafe\u{0301}"]
        for (index, draft) in drafts.enumerated() {
            try await store.enqueue(makeEntry(id: "unicode-\(index)", draft: draft, createdAt: Double(index + 100)))
        }
        let copies = try await store.entriesForTesting()
        XCTAssertEqual(copies.count, 2)
        XCTAssertEqual(copies.map { Array($0.draft.utf8) }, drafts.map { Array($0.utf8) })
    }

    @MainActor
    func testRevertingToSavedRawTextDoesNotBecomeDirtyAfterDebounce() async throws {
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let suite = "them.save-revert.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ScreenplayStudioViewModel(localDraftRecoveryStore:
            ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: "recovery"), draftSaveOutbox: queue)
        model.selectedProjectID = "project-1"
        let saved = "  INT. ROOM - NIGHT\r\n\r\nWriter words.\r\n"
        model.applyStructuralUITestDraft(saved, versionID: "saved")
        model.fountainDraft = "Changed writer words"
        model.noteManualDraftEdit()
        XCTAssertTrue(model.hasUnsavedDraftChanges)
        model.fountainDraft = saved
        model.noteManualDraftEdit()
        try? await Task.sleep(nanoseconds: 1_100_000_000)
        XCTAssertEqual(model.fountainDraft, saved)
        XCTAssertFalse(model.hasUnsavedDraftChanges)
        let copies = try await queue.entriesForTesting()
        XCTAssertTrue(copies.isEmpty)
    }

    @MainActor
    func testEmptyProjectHydrationDoesNotKeepAnotherProjectsCleanPage() async throws {
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let suite = "them.empty-project.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ScreenplayStudioViewModel(localDraftRecoveryStore:
            ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: "recovery"), draftSaveOutbox: queue)
        model.selectedProjectID = "old-project"
        model.applyStructuralUITestDraft("Old project words", versionID: "old")
        model.selectedProjectID = "new-project"
        let data = try JSONSerialization.data(withJSONObject: ["id": "new-project", "title": "New", "versions": []])
        model.hydrateDraft(from: try JSONDecoder().decode(BackendScreenplayProjectSummary.self, from: data))
        XCTAssertEqual(model.fountainDraft, "")
        XCTAssertEqual(model.latestVersionID, "")
        try? await Task.sleep(nanoseconds: 1_100_000_000)
    }

    @MainActor
    private final class DeferredConflictProject {
        let started = XCTestExpectation(description: "Canonical fetch started")
        var continuation: CheckedContinuation<BackendScreenplayProjectSummary, Never>?
        func load() async -> BackendScreenplayProjectSummary {
            await withCheckedContinuation { continuation in
                self.continuation = continuation
                started.fulfill()
            }
        }
    }

    @MainActor
    func testTypingDuringServerChoiceFetchPreservesNewerEditorAndQueuedCopy() async throws {
        let owner = BackendAuthClient.currentAuthSessionState().user?.userId ?? ""
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        try await queue.enqueue(replacingOwner(of: makeEntry(id: "writer"), with: owner))
        _ = try await queue.retainConflict(projectId: "project-1", ownerUserId: owner)
        let suite = "them.delayed-conflict-fetch.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let deferred = DeferredConflictProject()
        let recovery = ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: "recovery")
        let model = ScreenplayStudioViewModel(localDraftRecoveryStore: recovery, draftSaveOutbox: queue,
            conflictProjectLoader: { _ in await deferred.load() })
        model.selectedProjectID = "project-1"
        model.fountainDraft = "Draft one"
        let conflict = ScreenplayStudioViewModel.SaveConflictState(projectId: "project-1",
            baseVersionId: "server-v1", serverVersionId: "remote", serverDraft: "",
            serverDraftExcerpt: "", serverUpdatedAt: 1)
        model.conflictState = conflict
        let task = Task { await model.loadMissingServerDraftForConflict(conflict,
            owner: ScreenplayStudioAuthContext(userID: owner,
                sessionIntentGeneration: BackendAuthClient.currentAuthSessionIntentGeneration()),
            draftAtChoice: "Draft one", choiceTime: .now) }
        await fulfillment(of: [deferred.started], timeout: 2)
        model.fountainDraft = "Newer words typed during fetch\n"
        model.hasUnsavedDraftChanges = true
        recovery.save(ownerUserId: owner, projectId: "project-1", draft: model.fountainDraft,
            baseVersionId: "server-v1", dirty: true)
        let data = try JSONSerialization.data(withJSONObject: ["id": "project-1", "title": "Test",
            "activeVersionId": "remote", "versions": [["id": "remote", "draft": "Server words"]]])
        deferred.continuation?.resume(returning: try JSONDecoder().decode(BackendScreenplayProjectSummary.self, from: data))
        await task.value
        XCTAssertEqual(model.fountainDraft, "Newer words typed during fetch\n")
        XCTAssertEqual(model.conflictState, conflict)
        XCTAssertTrue(model.hasUnsavedDraftChanges)
        XCTAssertEqual(recovery.payloads(ownerUserId: owner)["project-1"]?["draft"] as? String, model.fountainDraft)
        let copies = try await queue.entriesForTesting()
        XCTAssertEqual(copies.map(\.draft), ["Draft one"])
        try? await Task.sleep(nanoseconds: 1_100_000_000)
    }

    @MainActor
    func testWhitespaceOnlyServerDifferenceCannotDiscardRawWriterCopy() async throws {
        let owner = BackendAuthClient.currentAuthSessionState().user?.userId ?? ""
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let raw = "Writer words\n"
        try await queue.enqueue(replacingOwner(of: makeEntry(id: "writer", draft: raw), with: owner))
        _ = try await queue.retainConflict(projectId: "project-1", ownerUserId: owner)
        let suite = "them.whitespace-conflict.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ScreenplayStudioViewModel(localDraftRecoveryStore:
            ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: "recovery"), draftSaveOutbox: queue)
        model.selectedProjectID = "project-1"
        await model.restorePendingDraftSaveBeforeProjectHydration()
        let data = try JSONSerialization.data(withJSONObject: ["id": "project-1", "title": "Test",
            "activeVersionId": "remote", "versions": [["id": "remote", "draft": "Writer words"]]])
        model.hydrateDraft(from: try JSONDecoder().decode(BackendScreenplayProjectSummary.self, from: data))
        try? await Task.sleep(nanoseconds: 1_100_000_000)
        XCTAssertEqual(model.fountainDraft, raw)
        XCTAssertTrue(model.hasUnsavedDraftChanges)
        XCTAssertNotNil(model.conflictState)
        let copies = try await queue.entriesForTesting()
        XCTAssertEqual(copies.map(\.draft), [raw])
        XCTAssertEqual(copies.first?.status, .parked)
    }

    @MainActor
    func testLoadServerRequiresCurrentProjectAndActiveVersionBeforeDiscarding() async throws {
        let owner = BackendAuthClient.currentAuthSessionState().user?.userId ?? ""
        let context = ScreenplayStudioAuthContext(userID: owner,
            sessionIntentGeneration: BackendAuthClient.currentAuthSessionIntentGeneration())
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let entry = makeEntry(id: "protected", ownerUserId: owner)
        try await queue.enqueue(entry)
        _ = try await queue.retainConflict(projectId: entry.projectId, ownerUserId: owner)
        let suite = "them.checked-server-choice.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let recovery = ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: "recovery")
        recovery.save(ownerUserId: owner, projectId: entry.projectId, draft: entry.draft,
                      baseVersionId: entry.baseVersionId, dirty: true)
        let conflict = ScreenplayStudioViewModel.SaveConflictState(projectId: entry.projectId,
            baseVersionId: entry.baseVersionId, serverVersionId: "current", serverDraft: "",
            serverDraftExcerpt: "", serverUpdatedAt: 1)
        for (project, version) in [("other", "current"), (entry.projectId, "stale"), (entry.projectId, "current")] {
            let valid = project == entry.projectId && version == "current"
            let data = try JSONSerialization.data(withJSONObject: ["id": entry.projectId, "title": "Sketch",
                "activeVersionId": "current", "versions": [["id": version, "projectId": project, "draft": "Server"]]])
            let model = ScreenplayStudioViewModel(localDraftRecoveryStore: recovery, draftSaveOutbox: queue,
                conflictProjectLoader: { _ in try JSONDecoder().decode(BackendScreenplayProjectSummary.self, from: data) })
            model.selectedProjectID = entry.projectId
            model.autosaveEnabled = false
            model.fountainDraft = entry.draft
            model.conflictState = conflict
            await model.loadMissingServerDraftForConflict(conflict, owner: context, draftAtChoice: entry.draft, choiceTime: .now)
            XCTAssertEqual(model.fountainDraft, valid ? "Server" : entry.draft)
            XCTAssertEqual(model.conflictState, valid ? nil : conflict)
            if !valid {
                XCTAssertEqual(recovery.dirtyOrdinarySnapshot(ownerUserId: owner, projectId: entry.projectId)?.draft, entry.draft)
                let retained = try await queue.pendingEntry(projectId: entry.projectId, ownerUserId: owner)
                XCTAssertEqual(retained?.id, entry.id)
            }
        }
    }

    @MainActor
    func testMissingServerFetchFailurePreservesConflictAndDurableWords() async throws {
        let owner = BackendAuthClient.currentAuthSessionState().user?.userId ?? ""
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        try await queue.enqueue(replacingOwner(of: makeEntry(id: "writer"), with: owner))
        _ = try await queue.retainConflict(projectId: "project-1", ownerUserId: owner)
        let suite = "them.failed-conflict-fetch.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let recovery = ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: "recovery")
        recovery.save(ownerUserId: owner, projectId: "project-1", draft: "Draft one",
            baseVersionId: "server-v1", dirty: true, savedAt: 100)
        let model = ScreenplayStudioViewModel(localDraftRecoveryStore: recovery, draftSaveOutbox: queue,
            conflictProjectLoader: { _ in throw URLError(.notConnectedToInternet) })
        model.selectedProjectID = "project-1"
        model.fountainDraft = "Draft one"
        let conflict = ScreenplayStudioViewModel.SaveConflictState(projectId: "project-1",
            baseVersionId: "server-v1", serverVersionId: "remote", serverDraft: "",
            serverDraftExcerpt: "", serverUpdatedAt: 1)
        model.conflictState = conflict
        await model.loadMissingServerDraftForConflict(conflict,
            owner: ScreenplayStudioAuthContext(userID: owner,
                sessionIntentGeneration: BackendAuthClient.currentAuthSessionIntentGeneration()),
            draftAtChoice: model.fountainDraft, choiceTime: .now)
        XCTAssertEqual(model.fountainDraft, "Draft one")
        XCTAssertEqual(model.conflictState, conflict)
        XCTAssertFalse(model.errorText.isEmpty)
        XCTAssertEqual(recovery.payloads(ownerUserId: owner)["project-1"]?["draft"] as? String, "Draft one")
        let copies = try await queue.entriesForTesting()
        XCTAssertEqual(copies.map(\.draft), ["Draft one"])
        try? await Task.sleep(nanoseconds: 1_100_000_000)
    }

    @MainActor
    func testCanonicalHydrationRetiresExactMatchingParkedCopyWithoutAnotherWrite() async throws {
        let owner = BackendAuthClient.currentAuthSessionState().user?.userId ?? ""
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let raw = "  Writer words\r\n"
        try await queue.enqueue(replacingOwner(of: makeEntry(id: "writer", draft: raw), with: owner))
        _ = try await queue.retainConflict(projectId: "project-1", ownerUserId: owner)
        let suite = "them.confirmed-conflict.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ScreenplayStudioViewModel(localDraftRecoveryStore:
            ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: "recovery"), draftSaveOutbox: queue)
        model.selectedProjectID = "project-1"
        await model.restorePendingDraftSaveBeforeProjectHydration()
        let data = try JSONSerialization.data(withJSONObject: ["id": "project-1", "title": "Test",
            "activeVersionId": "confirmed", "versions": [["id": "confirmed", "draft": raw]]])
        let project = try JSONDecoder().decode(BackendScreenplayProjectSummary.self, from: data)
        model.hydrateDraft(from: project)
        try? await Task.sleep(nanoseconds: 1_100_000_000)
        XCTAssertEqual(model.fountainDraft, raw)
        XCTAssertEqual(model.latestVersionID, "confirmed")
        XCTAssertFalse(model.hasUnsavedDraftChanges)
        let copies = try await queue.entriesForTesting()
        XCTAssertTrue(copies.isEmpty)
    }

    func testFailedConflictPersistenceAndDiscardNeverDropTheInMemoryCopies() async throws {
        let store = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        try await store.enqueue(makeEntry(id: "writer"))
        _ = try await store.retainConflict(projectId: "project-1", ownerUserId: "user-1")
        let before = try await store.entriesForTesting()
        let manifest = storageDirectory.appendingPathComponent("queue.json")
        try FileManager.default.moveItem(at: manifest, to: storageDirectory.appendingPathComponent("original.json"))
        try FileManager.default.createDirectory(at: manifest, withIntermediateDirectories: false)
        do {
            _ = try await store.retainConflict(projectId: "project-1", ownerUserId: "user-1")
            XCTFail("Writing over a directory should fail")
        } catch {}
        do {
            try await store.discardConflicts(projectId: "project-1", ownerUserId: "user-1", through: .now)
            XCTFail("Discard must not report durability when the manifest cannot be written")
        } catch {}
        do {
            try await store.markSucceeded(id: "writer", serverVersionId: "confirmed", supersedesEarlierSaves: true)
            XCTFail("Acknowledgement cleanup must not report durability when the manifest cannot be written")
        } catch {}
        let after = try await store.entriesForTesting()
        XCTAssertEqual(after, before)
    }

    @MainActor
    func testConflictHandlerRejectsAnotherProjectOwnerAndSignInGeneration() async throws {
        let owner = BackendAuthClient.currentAuthSessionState().user?.userId ?? ""
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        try await queue.enqueue(replacingOwner(of: makeEntry(id: "private"), with: owner))
        let model = ScreenplayStudioViewModel(localDraftRecoveryStore: ScreenplayLocalDraftRecoveryStore(), draftSaveOutbox: queue)
        model.selectedProjectID = "project-1"
        let conflict = ScreenplayStudioViewModel.SaveConflictState(projectId: "project-1",
            baseVersionId: "base", serverVersionId: "remote", serverDraft: "Remote",
            serverDraftExcerpt: "Remote", serverUpdatedAt: 1)
        await model.handleDraftSaveConflict(conflict, ownerUserId: owner + "-other")
        XCTAssertNil(model.conflictState)
        let stale = ScreenplayStudioAuthContext(userID: owner,
            sessionIntentGeneration: BackendAuthClient.currentAuthSessionIntentGeneration() + 1)
        await model.handleDraftSaveConflict(conflict, ownerUserId: owner, expectedContext: stale)
        XCTAssertNil(model.conflictState)
        model.selectedProjectID = "other-project"
        await model.handleDraftSaveConflict(conflict, ownerUserId: owner)
        XCTAssertNil(model.conflictState)
        let entries = try await queue.entriesForTesting()
        XCTAssertEqual(entries.first?.status, .pending)
    }

    @MainActor
    func testRelaunchMustPreferNewerUnsavedRecoveryOverOlderConflictedQueue() async throws {
        let owner = BackendAuthClient.currentAuthSessionState().user?.userId ?? ""
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        try await queue.enqueue(replacingOwner(of: makeEntry(id: "older", draft: "Submitted words", createdAt: 100), with: owner))
        _ = try await queue.retainConflict(projectId: "project-1", ownerUserId: owner)
        let suite = "them.conflict-relaunch.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let recovery = ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: "recovery")
        recovery.save(ownerUserId: owner, projectId: "project-1", draft: "  Newer writer words\r\n",
                      baseVersionId: "base-newer", dirty: true, savedAt: 200)
        let model = ScreenplayStudioViewModel(localDraftRecoveryStore: recovery, draftSaveOutbox: queue)
        model.selectedProjectID = "project-1"
        model.fountainDraft = ""
        await model.restorePendingDraftSaveBeforeProjectHydration()
        XCTAssertEqual(model.fountainDraft, "  Newer writer words\r\n")
        XCTAssertEqual(model.latestVersionID, "base-newer")
        XCTAssertEqual(recovery.payloads(ownerUserId: owner)["project-1"]?["draft"] as? String, "  Newer writer words\r\n")
        let copies = try await queue.entriesForTesting()
        XCTAssertEqual(copies.map(\.draft), ["Submitted words"])
        try? await Task.sleep(nanoseconds: 1_100_000_000)
    }

    @MainActor
    func testRealConflictHandlerRecoversQueuedWordsWhenEditorWasHydratedFromServer() async throws {
        let owner = BackendAuthClient.currentAuthSessionState().user?.userId ?? ""
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let local = "  INT. ROOM - NIGHT\r\n\r\nWriter words.\r\n"
        try await queue.enqueue(replacingOwner(of: makeEntry(id: "writer", draft: local), with: owner))
        let suite = "them.conflict-handler.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let recovery = ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: "recovery")
        let model = ScreenplayStudioViewModel(localDraftRecoveryStore: recovery, draftSaveOutbox: queue)
        model.selectedProjectID = "project-1"
        model.applyStructuralUITestDraft("Collaborator draft", versionID: "remote")
        let conflict = ScreenplayStudioViewModel.SaveConflictState(projectId: "project-1",
            baseVersionId: "server-v1", serverVersionId: "remote", serverDraft: "Collaborator draft",
            serverDraftExcerpt: "Collaborator draft", serverUpdatedAt: 1)
        await model.handleDraftSaveConflict(conflict, ownerUserId: owner)
        XCTAssertEqual(model.fountainDraft, local)
        XCTAssertEqual(model.conflictState, conflict)
        XCTAssertTrue(model.hasUnsavedDraftChanges)
        XCTAssertEqual(model.parkedDraftSaveCount, 1)
        XCTAssertEqual(recovery.payloads(ownerUserId: owner)["project-1"]?["draft"] as? String, local)
        let relaunched = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let copies = try await relaunched.entriesForTesting()
        XCTAssertEqual(copies.map(\.draft), [local])
        try? await Task.sleep(nanoseconds: 1_100_000_000)
    }

    @MainActor
    func testConflictRestoresWriterWhenNewestQueuedCopyMatchesCompetingServerDraft() async throws {
        let owner = BackendAuthClient.currentAuthSessionState().user?.userId ?? ""
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let local = "  INT. ROOM - NIGHT\r\n\r\nWriter words. \r\n"
        let server = "INT. ROOM - NIGHT\n\nThe collaborator leaves."
        try await queue.enqueue(replacingOwner(of: makeEntry(id: "writer", draft: local, createdAt: 100), with: owner))
        try await queue.enqueue(replacingOwner(of: makeEntry(id: "server-preview", draft: server, createdAt: 101), with: owner))
        let suite = "them.conflict-handler.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let recovery = ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: "recovery")
        let model = ScreenplayStudioViewModel(localDraftRecoveryStore: recovery, draftSaveOutbox: queue)
        model.selectedProjectID = "project-1"
        model.applyStructuralUITestDraft(server, versionID: "remote")
        let conflict = ScreenplayStudioViewModel.SaveConflictState(projectId: "project-1",
            baseVersionId: "server-v1", serverVersionId: "remote", serverDraft: server,
            serverDraftExcerpt: server, serverUpdatedAt: 1)

        await model.handleDraftSaveConflict(conflict, ownerUserId: owner)

        XCTAssertEqual(Array(model.fountainDraft.utf8), Array(local.utf8))
        XCTAssertTrue(model.hasUnsavedDraftChanges)
        XCTAssertEqual(model.conflictState, conflict)
        XCTAssertEqual(model.parkedDraftSaveCount, 2)
        XCTAssertEqual(recovery.payloads(ownerUserId: owner)["project-1"]?["draft"] as? String, local)

        let relaunched = ScreenplayStudioViewModel(localDraftRecoveryStore: recovery, draftSaveOutbox: queue)
        relaunched.selectedProjectID = "project-1"
        let data = try JSONSerialization.data(withJSONObject: [
            "id": "project-1", "title": "Script", "activeVersionId": "remote",
            "versions": [["id": "remote", "draft": server]]
        ])
        let project = try JSONDecoder().decode(BackendScreenplayProjectSummary.self, from: data)
        let hydrated = await relaunched.hydrateDraftRestoringQueuedSaves(from: project)
        XCTAssertTrue(hydrated)
        XCTAssertEqual(Array(relaunched.fountainDraft.utf8), Array(local.utf8))
        XCTAssertTrue(relaunched.hasUnsavedDraftChanges)
        XCTAssertEqual(relaunched.conflictState?.serverVersionId, "remote")

        let newerLocal = local + "\nA trailing writer line. "
        model.applyStructuralUITestDraft(server, versionID: "remote")
        recovery.save(ownerUserId: owner, projectId: "project-1", draft: newerLocal,
                      baseVersionId: "local-base", dirty: true, savedAt: 200)
        await model.handleDraftSaveConflict(conflict, ownerUserId: owner)
        await model.handleDraftDebouncedChange(newerLocal)
        XCTAssertEqual(Array(model.fountainDraft.utf8), Array(newerLocal.utf8))
        XCTAssertEqual(model.latestVersionID, "local-base")
        XCTAssertEqual(recovery.dirtyOrdinarySnapshot(ownerUserId: owner, projectId: "project-1")?.baseVersionId, "local-base")
    }

    @MainActor
    func testRealConflictHandlerKeepsNewerEditorWorkAndAllSubmittedCopies() async throws {
        let owner = BackendAuthClient.currentAuthSessionState().user?.userId ?? ""
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        try await queue.enqueue(replacingOwner(of: makeEntry(id: "submitted", draft: "Submitted words"), with: owner))
        let suite = "them.conflict-handler.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let recovery = ScreenplayLocalDraftRecoveryStore(defaults: defaults, key: "recovery")
        let model = ScreenplayStudioViewModel(localDraftRecoveryStore: recovery, draftSaveOutbox: queue)
        model.selectedProjectID = "project-1"
        model.fountainDraft = "Newer writer edits"
        model.hasUnsavedDraftChanges = true
        let conflict = ScreenplayStudioViewModel.SaveConflictState(projectId: "project-1",
            baseVersionId: "server-v1", serverVersionId: "remote", serverDraft: "Collaborator draft",
            serverDraftExcerpt: "Collaborator draft", serverUpdatedAt: 1)
        await model.handleDraftSaveConflict(conflict, ownerUserId: owner)
        XCTAssertEqual(model.fountainDraft, "Newer writer edits")
        XCTAssertEqual(recovery.payloads(ownerUserId: owner)["project-1"]?["draft"] as? String, "Newer writer edits")
        let copies = try await queue.entriesForTesting()
        XCTAssertEqual(copies.map(\.draft), ["Submitted words"])
        XCTAssertEqual(copies.first?.status, .parked)
        try? await Task.sleep(nanoseconds: 1_100_000_000)
    }

    func testConflictRetainsEveryDraftAcrossRelaunchWithoutAutomaticReplay() async throws {
        let store = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let first = makeEntry(id: "first", draft: "  First draft\r\n", createdAt: 100)
        let newest = makeEntry(id: "newest", draft: "Newest draft\n", createdAt: 101)
        try await store.enqueue(first)
        try await store.enqueue(newest)
        let retained = try await store.retainConflict(projectId: "project-1", ownerUserId: "user-1")
        XCTAssertEqual(retained?.draft, newest.draft)
        let relaunched = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let entries = try await relaunched.entriesForTesting()
        XCTAssertEqual(entries.map(\.draft), [first.draft, newest.draft])
        XCTAssertTrue(entries.allSatisfy { $0.status == .parked })
        let retry = try await relaunched.beginNext(projectId: "project-1", ownerUserId: "user-1", force: true)
        XCTAssertNil(retry)
        let restored = try await relaunched.pendingEntry(projectId: "project-1", ownerUserId: "user-1")
        XCTAssertEqual(restored?.draft, newest.draft)
    }

    func testConflictResolutionRetiresOlderCopiesOnlyAfterServerConfirmation() async throws {
        let store = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        try await store.enqueue(makeEntry(id: "old", createdAt: 100))
        try await store.enqueue(replacingOwner(of: makeEntry(id: "private", createdAt: 100), with: "user-2"))
        _ = try await store.retainConflict(projectId: "project-1", ownerUserId: "user-1")
        try await store.enqueue(makeEntry(id: "choice", draft: "Chosen draft", createdAt: 102))
        try await store.enqueue(makeEntry(id: "newer-edit", draft: "Newer edit", createdAt: 103))
        let before = try await store.entriesForTesting()
        XCTAssertEqual(before.count, 4)
        try await store.markSucceeded(id: "choice", serverVersionId: "confirmed",
                                      supersedesEarlierSaves: true)
        let after = try await store.entriesForTesting()
        XCTAssertEqual(Set(after.map(\.id)), ["private", "newer-edit"])
        XCTAssertEqual(after.first { $0.id == "newer-edit" }?.baseVersionId, "confirmed")
    }

    func testExplicitServerChoiceCannotDiscardOtherOwnerOrLaterConflict() async throws {
        let store = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        try await store.enqueue(makeEntry(id: "old", createdAt: 600))
        try await store.enqueue(replacingOwner(of: makeEntry(id: "private", createdAt: 100), with: "user-2"))
        // The writer can act as soon as the conflict is published, even
        // before the queue has finished parking the existing request.
        let choice = ContinuousClock.now
        _ = try await store.retainConflict(projectId: "project-1", ownerUserId: "user-1")
        try await store.enqueue(makeEntry(id: "later", draft: "Later writer text", createdAt: 200))
        _ = try await store.retainConflict(projectId: "project-1", ownerUserId: "user-1")
        try await store.discardConflicts(projectId: "project-1", ownerUserId: "user-1", through: choice)
        let after = try await store.entriesForTesting()
        XCTAssertEqual(Set(after.map(\.id)), ["private", "later"])
    }

    func testHeldSaveIsPersistedSeparatelyFromAnIdenticalRunnableSave() async throws {
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let active = makeEntry(id: "active", draft: "Exact writer words", createdAt: 100)
        var held = makeEntry(id: "held", draft: active.draft, createdAt: 101)
        held.status = .parked
        held.nextAttemptAt = 0
        held.lastError = "Writer choice required"
        try await queue.enqueue(active)
        try await queue.enqueue(held)

        let reopened = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let stored = try await reopened.entriesForTesting()
        XCTAssertEqual(stored, [active, held], "Same text is not permission to drop a separate held intent.")
        let next = try await reopened.beginNext(projectId: active.projectId, ownerUserId: active.ownerUserId, force: true)
        XCTAssertEqual(next?.id, active.id)
        try await reopened.remove(id: active.id)
        let replay = try await reopened.beginNext(projectId: held.projectId, ownerUserId: held.ownerUserId, force: true)
        XCTAssertNil(replay, "Even force-reconnect must not automatically submit held writer words.")
    }

    func testExistingIdentifierCanBeHeldInOneDurableWrite() async throws {
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        var held = makeEntry(id: "existing")
        try await queue.enqueue(held)
        held.status = .parked
        held.nextAttemptAt = 0
        held.lastError = "Writer choice required"
        try await queue.enqueue(held)
        let reopened = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let stored = try await reopened.entriesForTesting()
        XCTAssertEqual(stored, [held])
        let replay = try await reopened.beginNext(projectId: held.projectId, ownerUserId: held.ownerUserId, force: true)
        XCTAssertNil(replay)
    }

    func testFailedHeldWriteDoesNotLeaveAnInMemorySaveThatWasNeverPersisted() async throws {
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let active = makeEntry(id: "active")
        try await queue.enqueue(active)
        let manifest = storageDirectory.appendingPathComponent("queue.json")
        // Break only this test's owned destination; exercise a real write failure.
        try FileManager.default.removeItem(at: manifest)
        try FileManager.default.createDirectory(at: manifest, withIntermediateDirectories: false)
        var held = makeEntry(id: "held", draft: "Held writer words")
        held.status = .parked
        do {
            try await queue.enqueue(held)
            XCTFail("A failed disk write must not report durable retention.")
        } catch {}
        let stored = try await queue.entriesForTesting()
        XCTAssertEqual(stored, [active], "Memory must roll back when durable admission fails.")
    }

    func testOrdinaryAcknowledgementCannotRetireParkedConflictCopies() async throws {
        let store = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        try await store.enqueue(makeEntry(id: "old", createdAt: 100))
        try await store.enqueue(makeEntry(id: "new", draft: "Exact words\r\n", createdAt: 101))
        _ = try await store.retainConflict(projectId: "project-1", ownerUserId: "user-1")
        let acknowledged = try await store.markSucceeded(id: "old", serverVersionId: "stale-success",
            requireUnparkedRequest: true)
        XCTAssertFalse(acknowledged)
        let relaunched = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let retained = try await relaunched.entriesForTesting()
        XCTAssertEqual(retained.map(\.id), ["old", "new"])
        XCTAssertTrue(retained.allSatisfy { $0.status == .parked && $0.baseVersionId == "server-v1" })
        XCTAssertEqual(Array(retained.last!.draft.utf8), Array("Exact words\r\n".utf8))
    }

    func testExplicitDiscardFencesLateAdmissionWithoutDependingOnWallClock() async throws {
        let store = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let authority = UUID()
        try await store.discardConflicts(projectId: "project-1", ownerUserId: "user-1", through: .now,
            authorityID: authority, authorityGeneration: 3)
        try await store.enqueueConflictCopy(makeEntry(id: "late", createdAt: 999),
            authorityID: authority, authorityGeneration: 3)
        var entries = try await store.entriesForTesting()
        XCTAssertTrue(entries.isEmpty)
        try await store.enqueueConflictCopy(makeEntry(id: "new-choice", createdAt: 90),
            authorityID: authority, authorityGeneration: 4)
        try await store.enqueueConflictCopy(makeEntry(id: "new-model", createdAt: 90),
            authorityID: UUID(), authorityGeneration: 1)
        try await store.enqueueConflictCopy(replacingOwner(of: makeEntry(id: "other-owner"), with: "user-2"),
            authorityID: authority, authorityGeneration: 1)
        entries = try await store.entriesForTesting()
        XCTAssertEqual(Set(entries.map(\.id)), ["new-choice", "new-model", "other-owner"])
        XCTAssertTrue(entries.allSatisfy { $0.status == .parked })
    }

    func testInterruptedSaveRetentionPreservesCapturedOwnerAndHonorsDiscard() async throws {
        let store = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let authority = UUID()
        let active = makeEntry(id: "interrupted", draft: "Writer cafe\u{0301} words.")
        let other = replacingOwner(of: makeEntry(id: "other-owner", draft: "Private words."), with: "user-2")
        try await store.enqueue(active)
        try await store.enqueue(other)
        try await store.markInflight(id: active.id)
        try await store.retainInterruptedSave(active, authorityID: authority, authorityGeneration: 1, onlyIfInflight: true)
        try await store.retainInterruptedSave(active, authorityID: authority, authorityGeneration: 1, onlyIfInflight: true)
        try await store.retainInterruptedSave(makeEntry(id: "already-retired"),
            authorityID: authority, authorityGeneration: 1, onlyIfInflight: true)
        let follower = makeEntry(id: "undispatched", draft: "Newer captured words.", createdAt: 101)
        try await store.retainInterruptedSave(follower, authorityID: authority, authorityGeneration: 1)
        let copies = try await store.entriesForTesting()
        XCTAssertEqual(copies.count, 3)
        XCTAssertEqual(copies.first { $0.id == active.id }?.status, .pending)
        XCTAssertEqual(copies.first { $0.id == active.id }?.retries, 1)
        XCTAssertEqual(copies.first { $0.id == follower.id }?.status, .parked)
        XCTAssertEqual(copies.first { $0.id == other.id }, other)
        let relaunched = try await ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory).entriesForTesting()
        XCTAssertEqual(relaunched, copies)
        XCTAssertEqual(relaunched.first { $0.id == active.id }.map { Array($0.draft.utf8) }, Array(active.draft.utf8))
        try await store.discardConflicts(projectId: "project-1", ownerUserId: "user-1", through: .now,
            authorityID: authority, authorityGeneration: 2)
        try await store.retainInterruptedSave(makeEntry(id: "late-after-discard", createdAt: 999),
            authorityID: authority, authorityGeneration: 2)
        let afterDiscard = try await store.entriesForTesting()
        XCTAssertEqual(afterDiscard, copies, "A late captured-owner task cannot undo the explicit discard fence.")
    }

    private var storageDirectory: URL!

    override func setUp() {
        super.setUp()
        storageDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ScreenplayDraftSaveOutboxTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        if let storageDirectory {
            try? FileManager.default.removeItem(at: storageDirectory)
        }
        storageDirectory = nil
        super.tearDown()
    }

    func testFailedDrainClaimLeavesSaveAvailableForRetry() async throws {
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let entry = makeEntry(id: "retry-claim", draft: "INT. ROOM - NIGHT\n\nHer cafe\u{0301} stays open.")
        try await queue.enqueue(entry)

        let manifest = storageDirectory.appendingPathComponent("queue.json")
        let original = storageDirectory.appendingPathComponent("original-queue.json")
        let files = FileManager.default
        try files.moveItem(at: manifest, to: original)
        try files.createDirectory(at: manifest, withIntermediateDirectories: false)
        try Data([1]).write(to: manifest.appendingPathComponent("block-replacement"))

        do {
            _ = try await queue.beginNext(projectId: entry.projectId, ownerUserId: entry.ownerUserId, force: true)
            XCTFail("The manifest obstruction should prevent persisting the claim.")
        } catch {
            // The manifest still holds the original entry.
        }
        try files.removeItem(at: manifest)
        try files.moveItem(at: original, to: manifest)

        let afterFailure = await queue.snapshot(ownerUserId: entry.ownerUserId)
        XCTAssertEqual(afterFailure.pendingCount, 1)
        XCTAssertEqual(afterFailure.inflightCount, 0)
        let recovered = try await queue.beginNext(projectId: entry.projectId, ownerUserId: entry.ownerUserId, force: true)
        let claimed = try XCTUnwrap(recovered)
        XCTAssertEqual(claimed.id, entry.id)
        XCTAssertEqual(claimed.baseVersionId, entry.baseVersionId)
        XCTAssertEqual(Array(claimed.draft.utf8), Array(entry.draft.utf8))
    }

    func testQueuePersistsAndRecoversInterruptedInflightSave() async throws {
        let firstStore = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let entry = makeEntry(id: "save-1")

        try await firstStore.enqueue(entry)
        try await firstStore.markInflight(id: entry.id, now: Date(timeIntervalSince1970: 101))

        let restoredStore = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let restored = try await restoredStore.entriesForTesting()
        XCTAssertEqual(restored.count, 1)
        XCTAssertEqual(restored.first?.id, "save-1")
        XCTAssertEqual(restored.first?.status, .pending)
        XCTAssertEqual(restored.first?.lastError, "Interrupted while saving.")
    }

    func testQueueDeduplicatesSameSaveIdentifier() async throws {
        let store = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let entry = makeEntry(id: "save-once")

        try await store.enqueue(entry)
        try await store.enqueue(entry)

        let stored = try await store.entriesForTesting()
        XCTAssertEqual(stored.map(\.id), ["save-once"])
    }

    func testSnapshotCountsOnlyTheCurrentAccount() async throws {
        let store = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        try await store.enqueue(makeEntry(id: "my-save"))
        let otherOwner = replacingOwner(of: makeEntry(id: "other-save"), with: "user-2")
        try await store.enqueue(otherOwner)

        let mine = await store.snapshot(ownerUserId: "user-1")
        let theirs = await store.snapshot(ownerUserId: "user-2")
        let all = await store.snapshot()

        XCTAssertEqual(mine.pendingCount, 1)
        XCTAssertEqual(theirs.pendingCount, 1)
        XCTAssertEqual(all.pendingCount, 2)
    }

    func testCorruptManifestIsNotSilentlyReplacedByAnEmptyQueue() async throws {
        try FileManager.default.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
        let manifestURL = storageDirectory.appendingPathComponent("queue.json")
        let corruptData = Data("{not-json".utf8)
        try corruptData.write(to: manifestURL)
        let store = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)

        let firstRead = await store.snapshot(ownerUserId: "user-1")
        let secondRead = await store.snapshot(ownerUserId: "user-1")

        XCTAssertFalse(firstRead.lastError.isEmpty)
        XCTAssertFalse(secondRead.lastError.isEmpty)
        XCTAssertEqual(try Data(contentsOf: manifestURL), corruptData)
    }

    func testSuccessfulSaveRebasesCausallyFollowingDrafts() async throws {
        let store = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        try await store.enqueue(makeEntry(id: "save-1", draft: "Draft one", createdAt: 100))
        try await store.enqueue(makeEntry(id: "save-2", draft: "Draft two", createdAt: 101))
        try await store.enqueue(makeEntry(id: "save-3", draft: "Draft three", createdAt: 102))

        try await store.markSucceeded(
            id: "save-1",
            serverVersionId: "server-v2",
            now: Date(timeIntervalSince1970: 103)
        )

        let stored = try await store.entriesForTesting()
        XCTAssertEqual(stored.map(\.id), ["save-2", "save-3"])
        XCTAssertEqual(stored.map(\.baseVersionId), ["server-v2", "server-v2"])
    }

    func testLaterDraftCannotSkipOlderBackedOffSave() async throws {
        let store = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        try await store.enqueue(makeEntry(id: "save-1", draft: "Draft one", createdAt: 100))
        try await store.markRetryable(
            id: "save-1",
            error: "offline",
            now: Date(timeIntervalSince1970: 100)
        )
        try await store.enqueue(makeEntry(id: "save-2", draft: "Draft two", createdAt: 101))

        let skipped = try await store.beginNext(
            projectId: "project-1",
            ownerUserId: "user-1",
            now: Date(timeIntervalSince1970: 101),
            force: false
        )
        XCTAssertNil(skipped)

        let forced = try await store.beginNext(
            projectId: "project-1",
            ownerUserId: "user-1",
            now: Date(timeIntervalSince1970: 101),
            force: true
        )
        XCTAssertEqual(forced?.id, "save-1")
    }

    func testAnotherAccountsOlderSaveDoesNotBlockCurrentAccount() async throws {
        let store = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        var otherOwner = makeEntry(id: "other-save", draft: "Other draft", createdAt: 99)
        otherOwner = replacingOwner(of: otherOwner, with: "user-2")
        try await store.enqueue(otherOwner)
        try await store.enqueue(makeEntry(id: "my-save", createdAt: 100))

        let next = try await store.beginNext(
            projectId: "project-1",
            ownerUserId: "user-1",
            now: Date(timeIntervalSince1970: 101),
            force: true
        )

        XCTAssertEqual(next?.id, "my-save")
    }

    func testSuccessfulSaveDoesNotRebaseAnotherAccountsProject() async throws {
        let store = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        try await store.enqueue(makeEntry(id: "my-save", createdAt: 100))
        var otherOwner = makeEntry(id: "other-save", draft: "Other draft", createdAt: 101)
        otherOwner = replacingOwner(of: otherOwner, with: "user-2")
        try await store.enqueue(otherOwner)

        try await store.markSucceeded(id: "my-save", serverVersionId: "my-server-v2")

        let stored = try await store.entriesForTesting()
        XCTAssertEqual(stored.count, 1)
        XCTAssertEqual(stored.first?.id, "other-save")
        XCTAssertEqual(stored.first?.baseVersionId, "server-v1")
    }

    func testConflictCleanupRemovesTheWholeProjectChainOnlyForCurrentOwner() async throws {
        let store = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        try await store.enqueue(makeEntry(id: "save-1", draft: "Draft one", createdAt: 100))
        try await store.enqueue(makeEntry(id: "save-2", draft: "Draft two", createdAt: 101))
        var otherOwner = makeEntry(id: "save-other", draft: "Other draft", createdAt: 102)
        otherOwner = replacingOwner(of: otherOwner, with: "user-2")
        try await store.enqueue(otherOwner)

        try await store.removeAll(projectId: "project-1", ownerUserId: "user-1")

        let stored = try await store.entriesForTesting()
        XCTAssertEqual(stored.map(\.id), ["save-other"])
    }

    @MainActor
    func testExhaustedRetryIsRetainedWithoutBlockingLaterOfflineEdits() async throws {
        let store = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let owner = BackendAuthClient.currentAuthSessionState().user?.userId ?? ""
        let first = makeEntry(id: "exhausted", draft: "Early words.  \r\n", createdAt: 100, ownerUserId: owner)
        try await store.enqueue(first)
        for attempt in 1...6 {
            try await store.markRetryable(id: first.id, error: "offline", now: Date(timeIntervalSince1970: 100 + Double(attempt)))
        }
        let parked = try await store.entriesForTesting()
        XCTAssertEqual(parked.first?.status, .parked)
        let warning = await store.snapshot(ownerUserId: owner)
        XCTAssertEqual(warning.parkedCount, 1)
        let manual = makeEntry(id: "manual", draft: "A newer save.", createdAt: 200, ownerUserId: owner)
        try await store.enqueue(manual)
        let sent = try await store.markInflight(id: manual.id)
        XCTAssertTrue(sent)
        let saved = try await store.markSucceeded(id: manual.id, serverVersionId: "v2", requireUnparkedRequest: true)
        XCTAssertTrue(saved)
        var later = makeEntry(id: "later", draft: "An offline edit.\n", createdAt: 300, ownerUserId: owner)
        later.baseVersionId = "v2"
        try await store.enqueue(later)
        let reopened = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let next = try await reopened.beginNext(projectId: first.projectId, ownerUserId: first.ownerUserId)
        XCTAssertEqual(next?.id, later.id)
        let pending = try await reopened.entriesForTesting()
        XCTAssertEqual(pending.first?.status, .parked)
        XCTAssertEqual(pending.first?.lastError, parked.first?.lastError)
        XCTAssertEqual(pending.first?.supersededByVersionID, "v2")
        XCTAssertEqual(pending.first.map { Data($0.draft.utf8) }, Data(first.draft.utf8))
        XCTAssertEqual(pending.map(\.id), [first.id, later.id])
        let confirmed = try await reopened.markSucceeded(id: later.id, serverVersionId: "v3", requireUnparkedRequest: true)
        XCTAssertTrue(confirmed)
        let cold = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        let status = await cold.snapshot(ownerUserId: owner)
        XCTAssertEqual(status, .empty)
        let suite = "them.exhausted-retry.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ScreenplayStudioViewModel(localDraftRecoveryStore: .init(defaults: defaults), draftSaveOutbox: cold)
        model.selectedProjectID = first.projectId
        model.autosaveStatusText = "Autosaved"
        await model.refreshDraftSaveOutboxStatus()
        XCTAssertEqual(model.autosaveStatusText, "Autosaved")
        XCTAssertEqual(model.parkedDraftSaveCount, 0)

        // A later conflict must never show the exhausted draft or use its obsolete base.
        var current = makeEntry(id: "current", draft: "Current edit.", createdAt: 400, ownerUserId: owner)
        current.baseVersionId = "v3"
        try await cold.enqueue(current)
        let held = try await cold.retainConflict(projectId: first.projectId, ownerUserId: owner, excludingServerDraft: current.draft)
        XCTAssertNil(held)
        let authority = try await cold.conflictAuthorityEntry(projectId: first.projectId, ownerUserId: owner)
        XCTAssertEqual(authority?.id, current.id)
        XCTAssertEqual(authority?.baseVersionId, "v3")
        let retained = try await cold.entriesForTesting()
        XCTAssertEqual(retained.first, pending.first)
        let needsChoice = await cold.snapshot(ownerUserId: owner)
        XCTAssertEqual(needsChoice.parkedCount, 1)
    }

    func testRetryBackoffEventuallyParksWithoutDroppingDraft() async throws {
        let store = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        try await store.enqueue(makeEntry(id: "save-retry"))

        for retry in 1...6 {
            try await store.markRetryable(
                id: "save-retry",
                error: "offline \(retry)",
                now: Date(timeIntervalSince1970: TimeInterval(200 + retry))
            )
        }

        let stored = try await store.entriesForTesting()
        XCTAssertEqual(stored.first?.status, .parked)
        XCTAssertEqual(stored.first?.retries, 6)
        XCTAssertEqual(stored.first?.draft, "Draft one")
        XCTAssertEqual(stored.first?.lastError, "offline 6")
    }

    func testUITestResetRemovesPersistedDraftSaveQueue() async throws {
        let store = ScreenplayDraftSaveOutbox(storageDirectory: storageDirectory)
        try await store.enqueue(makeEntry(id: "stale-ui-save"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: storageDirectory.path))

        ScreenplayDraftSaveOutbox.resetStoredQueueForUITesting(at: storageDirectory)

        XCTAssertFalse(FileManager.default.fileExists(atPath: storageDirectory.path))
    }

    private func makeEntry(
        id: String,
        draft: String = "Draft one",
        createdAt: TimeInterval = 100,
        projectId: String = "project-1",
        ownerUserId: String = "user-1",
        source: String = "studio_autosave",
        notes: String = ""
    ) -> ScreenplayDraftSaveOutboxEntry {
        ScreenplayDraftSaveOutboxEntry(
            id: id,
            projectId: projectId,
            ownerUserId: ownerUserId,
            draft: draft,
            title: "Feature",
            phase: "scene_draft",
            notes: notes,
            source: source,
            studioWriteAnchors: [],
            screenplayBindings: [],
            baseVersionId: "server-v1",
            createdAt: createdAt,
            updatedAt: createdAt,
            status: .pending,
            retries: 0,
            nextAttemptAt: createdAt,
            lastError: ""
        )
    }

    private func replacingOwner(
        of entry: ScreenplayDraftSaveOutboxEntry,
        with ownerUserId: String
    ) -> ScreenplayDraftSaveOutboxEntry {
        ScreenplayDraftSaveOutboxEntry(
            id: entry.id,
            projectId: entry.projectId,
            ownerUserId: ownerUserId,
            draft: entry.draft,
            title: entry.title,
            phase: entry.phase,
            notes: entry.notes,
            source: entry.source,
            studioWriteAnchors: entry.studioWriteAnchors,
            screenplayBindings: entry.screenplayBindings,
            baseVersionId: entry.baseVersionId,
            createdAt: entry.createdAt,
            updatedAt: entry.updatedAt,
            status: entry.status,
            retries: entry.retries,
            nextAttemptAt: entry.nextAttemptAt,
            lastError: entry.lastError
        )
    }
}
