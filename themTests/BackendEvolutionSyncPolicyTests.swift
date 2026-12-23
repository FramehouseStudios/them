import XCTest
@testable import them

final class BackendEvolutionSyncPolicyTests: XCTestCase {
    @MainActor
    func testTurnFeedsThrottleOnlyFullReadsAndNeverOverlap() {
        let history = TurnFeedRefresh()
        let memories = TurnFeedRefresh()
        let now = Date()
        XCTAssertTrue(history.begin(force: false, isDeltaFetch: false, now: now))
        XCTAssertFalse(history.begin(force: true, isDeltaFetch: true, now: now))
        XCTAssertTrue(memories.begin(force: false, isDeltaFetch: false, now: now))
        history.finish(now: now)
        XCTAssertFalse(history.begin(force: false, isDeltaFetch: false, now: now.addingTimeInterval(0.99)))
        XCTAssertTrue(history.begin(force: false, isDeltaFetch: false, now: now.addingTimeInterval(1)))
        history.finish(now: now)
        XCTAssertTrue(history.begin(force: false, isDeltaFetch: true, now: now))
        memories.finish(now: now)
        XCTAssertTrue(memories.begin(force: true, isDeltaFetch: false, now: now))
    }

    func testAutoSyncRequiresBackendBackedSessionAndNonTestRuntime() {
        XCTAssertTrue(
            BackendEvolutionSyncPolicy.shouldAutoSync(
                sessionId: "session-1",
                cachedSessionAvailable: false,
                isRunningTests: false
            )
        )
        XCTAssertTrue(
            BackendEvolutionSyncPolicy.shouldAutoSync(
                sessionId: "",
                cachedSessionAvailable: true,
                isRunningTests: false
            )
        )
        XCTAssertFalse(
            BackendEvolutionSyncPolicy.shouldAutoSync(
                sessionId: "",
                cachedSessionAvailable: false,
                isRunningTests: false
            )
        )
        XCTAssertFalse(
            BackendEvolutionSyncPolicy.shouldAutoSync(
                sessionId: "session-1",
                cachedSessionAvailable: true,
                isRunningTests: true
            )
        )
    }
}
