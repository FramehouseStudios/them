import Foundation
import XCTest
@testable import them

final class ScreenplayDraftSaveOutboxScopeTests: XCTestCase {
    private let project = "same-project"
    private let owner = "same-writer"

    private func entry(_ id: String, _ origin: String?, draft: String = "Café.\r\n",
                       time: TimeInterval = 1, source: String = "studio_autosave") -> ScreenplayDraftSaveOutboxEntry {
        ScreenplayDraftSaveOutboxEntry(id: id, projectId: project, ownerUserId: owner, draft: draft,
            title: "Script", phase: "scene_draft", notes: "", source: source,
            studioWriteAnchors: [], screenplayBindings: [], baseVersionId: "same-version",
            createdAt: time, updatedAt: time, status: .pending, retries: 0, nextAttemptAt: 0,
            lastError: "", offlineScopeKey: origin)
    }

    func testSameIDsAndBytesCannotDrainRetireOrRebaseAnotherBackend() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: directory)
        for item in [entry("a", "A"), entry("b", "B"), entry("legacy", nil),
                     entry("a2", "A", draft: "Next A", time: 2), entry("b2", "B", draft: "Next B", time: 2)] {
            try await queue.enqueue(item)
        }
        let bStatus = await queue.snapshot(ownerUserId: owner, offlineScopeKey: "B")
        let legacyStatus = await queue.snapshot(ownerUserId: owner)
        let diagnostic = await queue.snapshot()
        XCTAssertEqual(bStatus.pendingCount, 2)
        XCTAssertEqual(legacyStatus.pendingCount, 1)
        XCTAssertEqual(diagnostic.pendingCount, 5)
        let first = try await queue.beginNext(projectId: project, ownerUserId: owner, offlineScopeKey: "B")
        XCTAssertEqual(first?.id, "b")
        let legacy = try await queue.beginNext(projectId: project, ownerUserId: owner)
        XCTAssertEqual(legacy?.id, "legacy")
        let foreign = try await queue.markSucceeded(id: "a", serverVersionId: "wrong", offlineScopeKey: "B")
        XCTAssertFalse(foreign)
        let foreignReceipt = try await queue.isAwaitingReceipt(projectId: project, ownerUserId: owner, versionId: "restored",
            clientRequestId: "a", draft: "Café.\r\n", offlineScopeKey: "B")
        XCTAssertFalse(foreignReceipt)
        _ = try await queue.markSucceeded(id: "b", serverVersionId: "new-B", supersedesEarlierSaves: true, offlineScopeKey: "B")
        let rows = try await queue.entriesForTesting()
        XCTAssertEqual(Set(rows.map(\.id)), ["a", "a2", "b2", "legacy"])
        XCTAssertEqual(rows.first { $0.id == "b2" }?.baseVersionId, "new-B")
        XCTAssertTrue(rows.filter { $0.id != "b2" }.allSatisfy { $0.baseVersionId == "same-version" })
    }

    func testColdReplayUsesOnlyTheChosenOriginAndRecognizesItsLostReceipt() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: directory)
        for origin in ["A", "B"] {
            try await queue.enqueue(entry("original-" + origin, origin))
            _ = try await queue.retainConflict(projectId: project, ownerUserId: owner, offlineScopeKey: origin)
        }
        try await queue.enqueue(entry("choice-B", "B", time: 2, source: "studio_conflict_resolve"))
        let noChoice = try await queue.beginNext(projectId: project, ownerUserId: owner, force: true, offlineScopeKey: "A")
        XCTAssertNil(noChoice)

        // The writer selects the same words already present in a passive retry.
        let words = "Keep these words.  \r\n"
        try await queue.enqueue(entry("passive-A", "A", draft: words, time: 3))
        try await queue.enqueue(entry("choice-A", "A", draft: words, time: 4, source: "studio_conflict_resolve"))
        let fresh = ScreenplayDraftSaveOutbox(storageDirectory: directory)
        let hydration = try await fresh.hydrationEntries(projectId: project, ownerUserId: owner, offlineScopeKey: "A")
        XCTAssertEqual(hydration.pending?.id, "choice-A")
        XCTAssertEqual(hydration.authority?.id, "choice-A")
        let choice = try await fresh.beginNext(projectId: project, ownerUserId: owner, force: true, offlineScopeKey: "A")
        XCTAssertEqual(choice?.id, "choice-A")
        let retry = try await fresh.isAwaitingReceipt(projectId: project, ownerUserId: owner,
            versionId: "new-version", clientRequestId: "choice-A", draft: words, offlineScopeKey: "A")
        let wrong = try await fresh.isAwaitingReceipt(projectId: project, ownerUserId: owner,
            versionId: "new-version", clientRequestId: "choice-A", draft: words, offlineScopeKey: "B")
        XCTAssertTrue(retry)
        XCTAssertFalse(wrong)
        let untouched = try await fresh.conflictAuthorityEntry(projectId: project, ownerUserId: owner, offlineScopeKey: "B")
        XCTAssertEqual(untouched?.id, "choice-B")
        XCTAssertEqual(untouched?.status, .pending)
    }

    func testPassiveReceiptCannotRetireUndoAheadOfItsOwnInflightCut() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: directory)
        let cut = entry("cut", "A", draft: "Short version")
        let undo = entry("undo", "A", draft: "Original version.\n", time: 2)
        try await queue.enqueue(cut)
        try await queue.enqueue(undo)
        try await queue.enqueue(entry("other", "B", draft: undo.draft, time: 2))
        _ = try await queue.markInflight(id: cut.id, offlineScopeKey: "A")

        let wrongScope = try await queue.markSatisfiedAutosave(id: undo.id, projectId: project, ownerUserId: owner,
            confirmedDraft: undo.draft, confirmedVersion: undo.baseVersionId, offlineScopeKey: "B")
        let stale = try await queue.markSatisfiedAutosave(id: undo.id, projectId: project, ownerUserId: owner,
            confirmedDraft: undo.draft, confirmedVersion: undo.baseVersionId, offlineScopeKey: "A")
        let other = try await queue.markSatisfiedAutosave(id: "other", projectId: project, ownerUserId: owner,
            confirmedDraft: undo.draft, confirmedVersion: undo.baseVersionId, offlineScopeKey: "B")
        XCTAssertFalse(wrongScope)
        XCTAssertFalse(stale)
        XCTAssertTrue(other)
        _ = try await queue.markSucceeded(id: cut.id, serverVersionId: "cut-accepted", offlineScopeKey: "A")
        let restored = try await ScreenplayDraftSaveOutbox(storageDirectory: directory).beginNext(
            projectId: project, ownerUserId: owner, offlineScopeKey: "A")
        XCTAssertEqual(restored?.id, undo.id)
        XCTAssertEqual(restored?.baseVersionId, "cut-accepted")
        XCTAssertEqual(restored.map { Data($0.draft.utf8) }, Data(undo.draft.utf8))
    }

    func testConflictDiscardAndInterruptedSaveRespectCapturedOrigin() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: directory)
        let authority = UUID()
        try await queue.enqueue(entry("a", "A"))
        try await queue.enqueue(entry("b", "B"))
        _ = try await queue.retainConflict(projectId: project, ownerUserId: owner, offlineScopeKey: "A")
        let wrongConflict = try await queue.pendingEntry(projectId: project, ownerUserId: owner, offlineScopeKey: "B")
        let correctConflict = try await queue.pendingEntry(projectId: project, ownerUserId: owner, offlineScopeKey: "A")
        XCTAssertEqual(wrongConflict?.status, .pending)
        XCTAssertEqual(correctConflict?.id, "a")
        let bCanSend = try await queue.markInflight(id: "b", offlineScopeKey: "B")
        XCTAssertTrue(bCanSend)
        try await queue.markParked(id: "b", error: "foreign", offlineScopeKey: "A")
        try await queue.discardConflicts(projectId: project, ownerUserId: owner, through: .now,
            authorityID: authority, authorityGeneration: 3, offlineScopeKey: "B")
        try await queue.removeAll(projectId: project, ownerUserId: owner)
        try await queue.remove(id: "a", offlineScopeKey: "B")
        var rows = try await queue.entriesForTesting()
        XCTAssertEqual(rows.first { $0.id == "a" }?.status, .parked)
        XCTAssertEqual(rows.first { $0.id == "b" }?.status, .inflight)
        try await queue.retainInterruptedSave(entry("held-A", "A"), authorityID: authority, authorityGeneration: 2)
        rows = try await queue.entriesForTesting()
        XCTAssertEqual(rows.first { $0.id == "held-A" }?.offlineScopeKey, "A")
        do {
            try await queue.retainInterruptedSave(entry("b", "A"), authorityID: authority, authorityGeneration: 4)
            XCTFail("The same request ID cannot be reused across origins.")
        } catch BackendMemoryAPIError.server(let status, _) { XCTAssertEqual(status, 409) }
    }

    func testInterruptedKeepMineResumesAndRetiresOnlyItsOwnOriginAfterRelaunch() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: directory)
        for origin in ["A", "B"] {
            try await queue.enqueue(entry("parked-\(origin)", origin))
            _ = try await queue.retainConflict(projectId: project, ownerUserId: owner, offlineScopeKey: origin)
        }
        // B has the same writer, project and words, and an earlier choice in the same store.
        let words = "  Cafe\u{301}.\r\n"
        try await queue.enqueue(entry("keep-B", "B", draft: words, time: 2, source: "studio_conflict_resolve"))
        var choice = entry("keep-A", "A", draft: words, time: 3, source: "studio_conflict_resolve")
        choice.baseVersionId = "competing-A"
        choice.status = .inflight
        try await queue.enqueue(choice)

        let reopened = ScreenplayDraftSaveOutbox(storageDirectory: directory)
        // The server may have committed Keep Mine just before the response was lost.
        let matches = try await reopened.isAwaitingReceipt(projectId: project, ownerUserId: owner,
            versionId: "saved-A", clientRequestId: choice.id, draft: words, offlineScopeKey: "A")
        XCTAssertTrue(matches)
        for (origin, request, version, draft) in [
            ("B", choice.id, "saved-A", words),
            ("A", "keep-B", "saved-A", words),
            ("A", choice.id, choice.baseVersionId, words),
            ("A", choice.id, "saved-A", "  Café.\r\n") // Same spelling, different UTF-8.
        ] {
            let mismatch = try await reopened.isAwaitingReceipt(projectId: project, ownerUserId: owner,
                versionId: version, clientRequestId: request, draft: draft, offlineScopeKey: origin)
            XCTAssertFalse(mismatch, "Unexpected receipt for \(origin) / \(request) / \(version)")
        }
        let next = try await reopened.beginNext(projectId: project, ownerUserId: owner, offlineScopeKey: "A")
        let resumed = try XCTUnwrap(next)
        XCTAssertEqual(resumed.id, choice.id)
        XCTAssertEqual(resumed.status, .inflight)
        XCTAssertEqual(resumed.baseVersionId, choice.baseVersionId)
        XCTAssertEqual(Data(resumed.draft.utf8), Data(words.utf8))
        let foreign = try await reopened.markSucceeded(id: choice.id, serverVersionId: "wrong-B",
            supersedesEarlierSaves: true, offlineScopeKey: "B")
        XCTAssertFalse(foreign)
        let accepted = try await reopened.markSucceeded(id: choice.id, serverVersionId: "saved-A",
            supersedesEarlierSaves: true, offlineScopeKey: "A")
        XCTAssertTrue(accepted)
        let remaining = try await ScreenplayDraftSaveOutbox(storageDirectory: directory).entriesForTesting()
        XCTAssertEqual(remaining.map(\.id), ["parked-B", "keep-B"])
        XCTAssertEqual(remaining.map(\.status), [.parked, .pending])
    }

    func testMatchingAutosaveCannotAbsorbKeepMineOrDispatchAsTheChoice() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: directory)
        try await queue.enqueue(entry("original", "A", draft: "Before the conflict."))
        _ = try await queue.retainConflict(projectId: project, ownerUserId: owner, offlineScopeKey: "A")
        let autosave = entry("ordinary", "A", time: 2)
        let choice = entry("choice", "A", time: 3, source: "studio_conflict_resolve")
        try await queue.enqueue(autosave)
        try await queue.enqueue(choice)

        let admitted = try await queue.markInflight(id: autosave.id, resolvingConflict: true, offlineScopeKey: "A")
        XCTAssertFalse(admitted, "The flag alone cannot turn an autosave into the writer's choice.")
        let next = try await queue.beginNext(projectId: project, ownerUserId: owner, offlineScopeKey: "A")
        XCTAssertEqual(next?.id, choice.id)
        XCTAssertEqual(next?.source, choice.source)
        XCTAssertEqual(next?.status, .inflight)
    }

    func testDowngradeSeesOnlyLegacyRowsAndCannotRelabelOriginBoundWords() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: directory)
        let legacyFile = directory.appendingPathComponent("queue.json")
        let source = "  CAFE\u{301}.\r\n"
        try await queue.enqueue(entry("legacy", nil))
        let legacyBytes = try Data(contentsOf: legacyFile)
        try await queue.enqueue(entry("bound", "A", draft: source))
        _ = try await queue.markInflight(id: "bound", offlineScopeKey: "A")
        XCTAssertEqual(try Data(contentsOf: legacyFile), legacyBytes)
        // An older release drains every row it knows about and rewrites its queue.
        try Data("[]".utf8).write(to: legacyFile, options: .atomic)
        let reopened = ScreenplayDraftSaveOutbox(storageDirectory: directory)
        let legacy = try await reopened.beginNext(projectId: project, ownerUserId: owner, force: true)
        let foreign = try await reopened.beginNext(projectId: project, ownerUserId: owner, force: true, offlineScopeKey: "B")
        let activeOnB = try await reopened.hasActiveEntries(projectId: project, ownerUserId: owner, offlineScopeKey: "B")
        XCTAssertNil(legacy)
        XCTAssertNil(foreign)
        XCTAssertFalse(activeOnB)
        let saved = try await reopened.pendingEntry(projectId: project, ownerUserId: owner, offlineScopeKey: "A")
        XCTAssertEqual(saved?.status, .pending)
        XCTAssertEqual(saved.map { Data($0.draft.utf8) }, Data(source.utf8))
        XCTAssertEqual(saved?.offlineScopeKey, "A")
    }

    func testOfflineUndoRetainsOrderWithinItsOriginAcrossRelaunch() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: directory)
        let saved = "Action.  \r\n"
        let cut = "Action.\r\n"
        let undo = entry("undo", "A", draft: saved, time: 3)
        for item in [entry("first", "A", draft: saved, time: 1), entry("cut", "A", draft: cut, time: 2),
                     entry("other", "B", draft: saved, time: 2), undo] {
            try await queue.enqueue(item)
        }
        let premature = try await queue.markSucceeded(id: "undo", serverVersionId: "same-version",
            supersedesEarlierSaves: true, expectedEntry: undo, offlineScopeKey: "A")
        XCTAssertFalse(premature)
        let reopened = ScreenplayDraftSaveOutbox(storageDirectory: directory)
        let denied = try await reopened.offlineEntries(owner: "", scopeKey: "A")
        let unbound = try await reopened.offlineEntries(owner: owner, scopeKey: "")
        let wrongOwner = try await reopened.offlineEntries(owner: "other-account", scopeKey: "A")
        XCTAssertTrue(denied.isEmpty && unbound.isEmpty && wrongOwner.isEmpty)
        let originalChain = try await reopened.offlineEntries(owner: owner, scopeKey: "A")
        XCTAssertEqual(originalChain.map(\.id), ["first", "cut", "undo"])
        for (id, base, draft, version) in [("first", "same-version", saved, "v2"),
                                            ("cut", "v2", cut, "v3"), ("undo", "v3", saved, "v4")] {
            let next = try await reopened.beginNext(projectId: project, ownerUserId: owner, offlineScopeKey: "A")
            XCTAssertEqual(next?.id, id)
            XCTAssertEqual(next?.baseVersionId, base)
            XCTAssertEqual(next.map { Data($0.draft.utf8) }, Data(draft.utf8))
            let completed = try await reopened.markSucceeded(id: id, serverVersionId: version, offlineScopeKey: "A")
            XCTAssertTrue(completed)
        }
        let other = try await reopened.beginNext(projectId: project, ownerUserId: owner, offlineScopeKey: "B")
        XCTAssertEqual(other?.baseVersionId, "same-version")
        XCTAssertEqual(other?.id, "other")
    }

    func testRecoveryAndConflictCopiesKeepOwnerOriginAndLegacySeparate() throws {
        let suite = "THEM-T1778-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let legacy = ScreenplayLocalDraftRecoveryStore(defaults: defaults)
        let a = legacy.scoped(to: "A")
        let b = legacy.scoped(to: "B")
        for (store, words) in [(legacy, "Legacy.  \r\n"), (a, "A.  \r\n"), (b, "B.  \r\n")] {
            store.save(ownerUserId: owner, projectId: project, draft: words, baseVersionId: "v1", dirty: true)
            store.savePreservedConflict(ownerUserId: owner, projectId: project, draft: words, baseVersionId: "v0")
        }
        a.save(ownerUserId: "", projectId: project, draft: "Ignored", baseVersionId: "v1", dirty: true)
        legacy.scoped(to: "").save(ownerUserId: owner, projectId: project, draft: "Ignored", baseVersionId: "v1", dirty: true)
        XCTAssertTrue(a.payloads(ownerUserId: "").isEmpty)
        XCTAssertTrue(a.payloads(ownerUserId: "other-account").isEmpty)
        XCTAssertTrue(legacy.scoped(to: "").payloads(ownerUserId: owner).isEmpty)
        a.clearOrdinaryDraft(ownerUserId: owner, projectId: project)
        XCTAssertNil(a.dirtyOrdinarySnapshot(ownerUserId: owner, projectId: project))
        XCTAssertEqual(a.firstPreservedConflict(ownerUserId: owner, projectId: project)?.draft, "A.  \r\n")
        a.clear(ownerUserId: owner, projectId: project)
        let reopened = ScreenplayLocalDraftRecoveryStore(defaults: defaults)
        for (store, words) in [(reopened, "Legacy.  \r\n"), (reopened.scoped(to: "B"), "B.  \r\n")] {
            let ordinary = try XCTUnwrap(store.dirtyOrdinarySnapshot(ownerUserId: owner, projectId: project))
            let conflict = try XCTUnwrap(store.firstPreservedConflict(ownerUserId: owner, projectId: project))
            XCTAssertEqual(Data(ordinary.draft.utf8), Data(words.utf8))
            XCTAssertEqual(Data(conflict.draft.utf8), Data(words.utf8))
        }
    }

    func testOriginMismatchDuringLoadLeavesBothManifestsUntouched() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: directory)
        try await queue.enqueue(entry("legacy", nil))
        try await queue.enqueue(entry("bound", "A"))
        let legacyURL = directory.appendingPathComponent("queue.json")
        let boundURL = directory.appendingPathComponent("origin-bound-queue-v1.json")
        let legacy = try Data(contentsOf: legacyURL)
        for invalid in [entry("unexpected-legacy", nil), entry("blank", " "), entry("legacy", "A")] {
            let malformed = try JSONEncoder().encode([invalid])
            try malformed.write(to: boundURL, options: .atomic)
            let fresh = ScreenplayDraftSaveOutbox(storageDirectory: directory)
            do {
                _ = try await fresh.beginNext(projectId: project, ownerUserId: owner, offlineScopeKey: "A")
                XCTFail("An ambiguous manifest must not produce a sendable draft.")
            } catch BackendMemoryAPIError.server(let status, _) { XCTAssertEqual(status, 409) }
            XCTAssertEqual(try Data(contentsOf: legacyURL), legacy)
            XCTAssertEqual(try Data(contentsOf: boundURL), malformed)
        }
    }
}
