import CryptoKit
import Foundation

extension BackendVerifiedCredentialOwner {
    /// Session epochs guard in-flight reads. The same writer can reopen durable work after token rotation.
    nonisolated var offlineStorageKey: String {
        let identity = backendOrigin.absoluteString + "\u{0}" + userID
        return Data(SHA256.hash(data: Data(identity.utf8))).base64EncodedString()
    }
}

/// Only authenticated project details admit a title. The draft stays in the existing recovery store and outbox.
@MainActor
struct ScreenplayOfflineProjectLibrary {
    struct Page {
        let card: BackendScreenplayProjectSummary
        let draft: String
        let base: String
        let modified: TimeInterval
        let dirty: Bool
        let queueEntry: ScreenplayDraftSaveOutboxEntry?
        var id: String { card.id }
        var title: String { card.title }
        var queued: Bool { queueEntry.map { $0.status != .parked } ?? false }
    }

    let recovery: ScreenplayLocalDraftRecoveryStore
    let outbox: ScreenplayDraftSaveOutbox

    private func titlesKey(_ owner: BackendVerifiedCredentialOwner) -> String {
        recovery.key + ".verifiedProjects." + owner.offlineStorageKey
    }

    private func titles(_ owner: BackendVerifiedCredentialOwner) -> [String: String] {
        recovery.defaults.dictionary(forKey: titlesKey(owner)) as? [String: String] ?? [:]
    }

    func isAdmitted(_ id: String, owner: BackendVerifiedCredentialOwner) -> Bool {
        titles(owner)[id] != nil
    }

    func admit(_ project: BackendScreenplayProjectSummary, owner: BackendVerifiedCredentialOwner) {
        guard !project.id.isEmpty, !project.title.isEmpty else { return }
        var known = titles(owner)
        guard known[project.id] != project.title else { return }
        known[project.id] = project.title
        recovery.defaults.set(known, forKey: titlesKey(owner))
    }

    func rememberConfirmed(_ project: BackendScreenplayProjectSummary, owner: BackendVerifiedCredentialOwner,
                           version: BackendScreenplayVersion?) {
        admit(project, owner: owner)
        guard let version, !version.id.isEmpty, version.projectId == nil || version.projectId == project.id,
              let text = version.draft else { return }
        let store = recovery.scoped(to: owner.offlineStorageKey)
        let previous = store.payloads(ownerUserId: owner.userID)[project.id]
        guard previous?["dirty"] as? Bool != true else { return }
        if previous?["baseVersionId"] as? String == version.id, let saved = previous?["draft"] as? String,
           ScreenplayDraftSaveCompletionPolicy.hasSameBytes(saved, text) { return }
        store.save(ownerUserId: owner.userID, projectId: project.id, draft: text,
                   baseVersionId: version.id, dirty: false)
    }

    @discardableResult
    func recordDenial(_ error: Error, owner: BackendVerifiedCredentialOwner, id: String? = nil) -> Bool {
        guard case let BackendMemoryAPIError.server(status, _) = error,
              [401, 403, 404].contains(status) else { return false }
        if status != 401, let id {
            var known = titles(owner)
            known.removeValue(forKey: id)
            recovery.defaults.set(known, forKey: titlesKey(owner))
        } else {
            recovery.defaults.removeObject(forKey: titlesKey(owner))
        }
        return true
    }

    static func isDisconnected(_ error: Error) -> Bool {
        let native = error as NSError
        guard native.domain == NSURLErrorDomain else { return false }
        return [.notConnectedToInternet, .networkConnectionLost, .cannotConnectToHost, .cannotFindHost,
                .dnsLookupFailed, .timedOut, .dataNotAllowed, .internationalRoamingOff]
            .contains(URLError.Code(rawValue: native.code))
    }

    /// An edit in the current editor is newer than the disk snapshot read
    /// during opening. Stamp it after observing the manifest's revision floor.
    func preservingOpeningEdit(_ draft: String?, on page: Page, owner: BackendVerifiedCredentialOwner) -> Page {
        guard let draft, isAdmitted(page.id, owner: owner) else { return page }
        let scoped = recovery.scoped(to: owner.offlineStorageKey)
        scoped.save(ownerUserId: owner.userID, projectId: page.id, draft: draft, baseVersionId: page.base,
                    dirty: true, nativeEdit: true)
        let entry = page.queueEntry
        let matches = entry.map { ScreenplayDraftSaveCompletionPolicy.hasSameBytes($0.draft, draft) } ?? false
        return Page(card: page.card, draft: draft, base: page.base, modified: page.modified, dirty: true,
                    queueEntry: matches || entry?.status == .parked ? entry : nil)
    }

    func pages(owner: BackendVerifiedCredentialOwner) async throws -> [Page] {
        let scope = owner.offlineStorageKey
        let entries = try await outbox.offlineEntries(owner: owner.userID, scopeKey: scope)
        let queued = Dictionary(grouping: entries, by: \.projectId)
        let scopedRecovery = recovery.scoped(to: scope)
        scopedRecovery.observeQueuedRevision(entries.compactMap(\.localEditRevision).max(), ownerUserId: owner.userID)
        let ordinary = scopedRecovery.payloads(ownerUserId: owner.userID)
        var pages: [Page] = []
        for (id, title) in titles(owner) {
            // Decode the same minimum fields as the server's list response. A local card has no server receipt.
            let data = try JSONEncoder().encode(["id": id, "title": title])
            let card = try JSONDecoder().decode(BackendScreenplayProjectSummary.self, from: data)
            let tail = queued[id]?.last
            let row = ordinary[id]
            if row?["offlineScopeKey"] as? String == scope, let text = row?["draft"] as? String,
               let dirty = row?["dirty"] as? Bool, let modified = row?["savedAt"] as? TimeInterval,
               tail == nil || (dirty && tail?.predatesRecovery(
                    revision: row?["localEditRevision"] as? Int, savedAt: modified) == true) {
                // An edit made before project hydration may not yet know the queued revision's base.
                let recoveryBase = row?["baseVersionId"] as? String ?? ""
                let base = recoveryBase.isEmpty ? (tail?.baseVersionId ?? "") : recoveryBase
                let sameIntent = tail.map { $0.baseVersionId == base && ScreenplayDraftSaveCompletionPolicy.hasSameBytes($0.draft, text) }
                pages.append(Page(card: card, draft: text, base: base, modified: modified, dirty: dirty,
                                  queueEntry: sameIntent == true ? tail : nil))
            } else if let tail {
                pages.append(Page(card: card, draft: tail.draft, base: tail.baseVersionId, modified: tail.createdAt,
                                  dirty: true, queueEntry: tail))
            }
        }
        return pages.sorted { $0.modified == $1.modified ? $0.id < $1.id : $0.modified > $1.modified }
    }
}
