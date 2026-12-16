import Foundation
import XCTest
@testable import them

@MainActor
final class ScreenplayOfflineProjectLibraryTests: XCTestCase {
    private let title = "Hold for Applause"

    private func owner(userID: String = "writer", host: String = "private.example") throws -> BackendVerifiedCredentialOwner {
        BackendVerifiedCredentialOwner(userID: userID, backendOrigin: try XCTUnwrap(URL(string: "https://" + host)),
                                       sessionEpoch: 3, sessionIntentGeneration: 2)
    }

    private func project(_ id: String) throws -> BackendScreenplayProjectSummary {
        try JSONDecoder().decode(BackendScreenplayProjectSummary.self, from:
            JSONSerialization.data(withJSONObject: ["id": id, "title": title]))
    }

    private func version(_ project: String, _ id: String, _ words: String) throws -> BackendScreenplayVersion {
        try JSONDecoder().decode(BackendScreenplayVersion.self, from:
            JSONSerialization.data(withJSONObject: ["projectId": project, "id": id, "draft": words]))
    }

    func testOfflineRelaunchDisplaysQueuedUndoOnItsNamedProjectOnly() async throws {
        let suite = "T1780-library-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        let writer = try owner()
        let store = ScreenplayLocalDraftRecoveryStore(defaults: defaults)
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: directory)
        let library = ScreenplayOfflineProjectLibrary(recovery: store, outbox: queue)
        let original = "INT. STUDIO\r\n\r\nSID\r\nThey carpool.\r\n===\r\n  A cafe\u{301}.  \r\n"
        let cut = original.replacingOccurrences(of: "SID\r\nThey carpool.\r\n", with: "")
        let primary = try project("original")
        let other = try project("other")
        library.rememberConfirmed(primary, owner: writer, version: try version(primary.id, "v1", original))
        library.rememberConfirmed(other, owner: writer, version: try version(other.id, "different-base", "Different story.\n"))
        // Reject a version accidentally nested in the wrong project's detail response.
        library.rememberConfirmed(other, owner: writer, version: try version(primary.id, "foreign-base", original))
        // Deliberately give a legacy snapshot with the same IDs a later timestamp.
        store.save(ownerUserId: writer.userID, projectId: primary.id, draft: "Unknown origin", baseVersionId: "legacy",
                   dirty: true, savedAt: Date().timeIntervalSince1970 + 100)
        let start = Date().timeIntervalSince1970 + 1
        for (offset, text) in [cut, original].enumerated() {
            let time = start + Double(offset)
            let entry = ScreenplayDraftSaveOutboxEntry(id: "request-\(offset)", projectId: primary.id, ownerUserId: writer.userID,
                draft: text, title: title, phase: "draft", notes: "", source: "studio_autosave", studioWriteAnchors: [],
                screenplayBindings: [], baseVersionId: "v1", createdAt: time, updatedAt: time, status: .pending, retries: 0,
                nextAttemptAt: 0, lastError: "", offlineScopeKey: writer.offlineStorageKey)
            try await queue.enqueue(entry)
        }

        let reopened = ScreenplayOfflineProjectLibrary(recovery: .init(defaults: defaults), outbox: .init(storageDirectory: directory))
        let pages = try await reopened.pages(owner: writer)
        XCTAssertEqual(Set(pages.map(\.id)), [primary.id, other.id])
        let shown = try XCTUnwrap(pages.first { $0.id == primary.id })
        XCTAssertEqual(shown.card.id, primary.id)
        XCTAssertEqual(shown.card.title, title)
        XCTAssertEqual(shown.base, "v1")
        XCTAssertEqual(Data(shown.draft.utf8), Data(original.utf8))
        XCTAssertTrue(shown.dirty)
        XCTAssertEqual(shown.queueEntry?.id, "request-1")
        let second = try XCTUnwrap(pages.first { $0.id == other.id })
        XCTAssertEqual(second.base, "different-base")
        XCTAssertEqual(second.draft, "Different story.\n")
        XCTAssertFalse(second.dirty)
        let foreignUser = try await reopened.pages(owner: owner(userID: "another"))
        let foreignServer = try await reopened.pages(owner: owner(host: "other.example"))
        XCTAssertTrue(foreignUser.isEmpty)
        XCTAssertTrue(foreignServer.isEmpty)

        let recovery = store.scoped(to: writer.offlineStorageKey)
        // An interrupted keystroke follows the queued Undo, even after a clock correction.
        let latest = original + "Newer action.  \r\n"
        recovery.save(ownerUserId: writer.userID, projectId: primary.id, draft: latest, baseVersionId: "v1",
                      dirty: true, savedAt: start - 300, nativeEdit: true)
        let offline = try await reopened.pages(owner: writer)
        let newest = try XCTUnwrap(offline.first { $0.id == primary.id })
        XCTAssertEqual(Data(newest.draft.utf8), Data(latest.utf8))
        XCTAssertNil(newest.queueEntry)

        // Edits before hydration inherit the scoped base, but only matching bytes reuse the queued Undo.
        for (offset, text) in [cut, original].enumerated() {
            recovery.save(ownerUserId: writer.userID, projectId: primary.id, draft: text, baseVersionId: "",
                          dirty: true, savedAt: start + 2 + Double(offset))
            let refreshed = try await reopened.pages(owner: writer)
            let page = try XCTUnwrap(refreshed.first { $0.id == primary.id })
            XCTAssertEqual(page.base, "v1")
            XCTAssertEqual(Data(page.draft.utf8), Data(text.utf8))
            XCTAssertEqual(page.queueEntry?.id, offset == 0 ? nil : "request-1")
        }
    }

    func testInterruptedRecoveryDoesNotSupersedeLaterQueuedUndo() async throws {
        let suite = "T1805-edit-order-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        let writer = try owner()
        let primary = try project("primary")
        let store = ScreenplayLocalDraftRecoveryStore(defaults: defaults)
        let recovery = store.scoped(to: writer.offlineStorageKey)
        let queue = ScreenplayDraftSaveOutbox(storageDirectory: directory)
        let library = ScreenplayOfflineProjectLibrary(recovery: store, outbox: queue)
        library.admit(primary, owner: writer)
        var interrupted: [String: Any] = [:]
        for (index, text) in ["Cut", "Original\n"].enumerated() {
            recovery.save(ownerUserId: writer.userID, projectId: primary.id, draft: text, baseVersionId: "v1",
                          dirty: true, savedAt: 600, nativeEdit: true)
            if index == 0 { interrupted = try XCTUnwrap(defaults.persistentDomain(forName: suite)) }
            let snapshot = try XCTUnwrap(recovery.dirtyOrdinarySnapshot(ownerUserId: writer.userID, projectId: primary.id))
            let entry = ScreenplayDraftSaveOutboxEntry(id: "edit-\(index)", projectId: primary.id, ownerUserId: writer.userID,
                draft: text, title: title, phase: "draft", notes: "", source: "studio_autosave", studioWriteAnchors: [],
                screenplayBindings: [], baseVersionId: "v1", createdAt: 300, updatedAt: 300, status: .pending, retries: 0,
                nextAttemptAt: 0, lastError: "", offlineScopeKey: writer.offlineStorageKey, localEditRevision: snapshot.localEditRevision)
            try await queue.enqueue(entry)
        }
        // Disk queue survived, but preferences stopped at the first edit.
        defaults.setPersistentDomain(interrupted, forName: suite)
        let reopened = ScreenplayOfflineProjectLibrary(recovery: store, outbox: .init(storageDirectory: directory))
        let original = try await reopened.pages(owner: writer)
        XCTAssertEqual(original.first?.draft, "Original\n")
        XCTAssertEqual(original.first?.queueEntry?.id, "edit-1")
        recovery.save(ownerUserId: writer.userID, projectId: primary.id, draft: "New action", baseVersionId: "v1",
                      dirty: true, savedAt: 200, nativeEdit: true)
        let edited = try await reopened.pages(owner: writer)
        XCTAssertEqual(edited.first?.draft, "New action")
        XCTAssertNil(edited.first?.queueEntry)

        // Reverse the order. Before the queue loads, a genuine new
        // keystroke can have the same counter as the interrupted Undo.
        defaults.setPersistentDomain(interrupted, forName: suite)
        let typed = "Typed before opening.  \r\n"
        recovery.save(ownerUserId: writer.userID, projectId: primary.id, draft: typed, baseVersionId: "",
                      dirty: true, savedAt: 200, nativeEdit: true)
        let pages = try await reopened.pages(owner: writer)
        let page = try XCTUnwrap(pages.first)
        XCTAssertEqual(page.draft, "Original\n")
        let kept = reopened.preservingOpeningEdit(typed, on: page, owner: writer)
        XCTAssertEqual(Data(kept.draft.utf8), Data(typed.utf8))
        XCTAssertNil(kept.queueEntry)
        let relaunched = try await library.pages(owner: writer)
        XCTAssertEqual(relaunched.first?.base, "v1")
        XCTAssertEqual(relaunched.first?.draft, typed)
    }

    func testServerDenialRevokesOnlyTheAppropriateOfflineAdmissionAndKeepsWords() async throws {
        let suite = "T1780-denial-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        let writer = try owner()
        let store = ScreenplayLocalDraftRecoveryStore(defaults: defaults)
        let library = ScreenplayOfflineProjectLibrary(recovery: store, outbox: .init(storageDirectory: directory))
        let primary = try project("first")
        let other = try project("second")
        let exact = "  A late edit.\r\n"
        library.admit(primary, owner: writer)
        library.admit(other, owner: writer)
        let recovery = store.scoped(to: writer.offlineStorageKey)
        recovery.save(ownerUserId: writer.userID, projectId: primary.id, draft: exact, baseVersionId: "v1", dirty: true)
        library.rememberConfirmed(primary, owner: writer, version: try version(primary.id, "v2", "Stale fetch"))
        let before = try await library.pages(owner: writer)
        XCTAssertEqual(before.first.map { Data($0.draft.utf8) }, Data(exact.utf8))
        XCTAssertEqual(before.first?.base, "v1")
        XCTAssertTrue(ScreenplayOfflineProjectLibrary.isDisconnected(URLError(.notConnectedToInternet)))
        XCTAssertFalse(library.recordDenial(URLError(.notConnectedToInternet), owner: writer, id: primary.id))
        XCTAssertTrue(library.isAdmitted(primary.id, owner: writer))
        let denied = BackendMemoryAPIError.server(status: 403, message: "forbidden")
        XCTAssertFalse(ScreenplayOfflineProjectLibrary.isDisconnected(denied))
        XCTAssertTrue(library.recordDenial(denied, owner: writer, id: primary.id))
        XCTAssertFalse(library.isAdmitted(primary.id, owner: writer))
        XCTAssertTrue(library.isAdmitted(other.id, owner: writer))
        let remaining = try await library.pages(owner: writer)
        XCTAssertTrue(remaining.allSatisfy { $0.id != primary.id })
        XCTAssertEqual(recovery.dirtyOrdinarySnapshot(ownerUserId: writer.userID, projectId: primary.id)?.draft, exact)
        XCTAssertTrue(library.recordDenial(BackendMemoryAPIError.server(status: 401, message: "unauthorized"), owner: writer))
        XCTAssertFalse(library.isAdmitted(other.id, owner: writer))
    }
}
