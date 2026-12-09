import XCTest
import Combine
@testable import them

@MainActor
final class StudioVoiceTaskScopeTests: XCTestCase {
    func testVoiceProjectContextChangesWhenWriterLeavesAndReturnsToTheSameProject() {
        let bridge = ScreenplayLiveDraftBridge.shared
        let previous = bridge.preferredProjectID
        defer { bridge.preferredProjectID = previous }
        let owner = ScreenplayStudioAuthContext(userID: "writer", sessionIntentGeneration: 5)

        func context() -> StudioVoiceProjectContext {
            .init(owner: owner, projectID: bridge.preferredProjectID, selectionID: bridge.voiceProjectSelection.id)
        }

        bridge.preferredProjectID = "voice-project-a"
        let requestContext = context()
        bridge.preferredProjectID = "voice-project-a"
        XCTAssertEqual(context(), requestContext)

        bridge.preferredProjectID = "voice-project-b"
        XCTAssertNotEqual(context(), requestContext)
        bridge.preferredProjectID = "voice-project-a"
        XCTAssertEqual(context().projectID, requestContext.projectID)
        XCTAssertNotEqual(context(), requestContext)
    }

    func testNewProjectSelectionInvalidatesVoiceWhileItsDraftIsStillLoading() {
        var selection = StudioVoiceProjectSelection()
        selection.select("project-a")
        let speakingSelectionID = selection.id
        XCTAssertTrue(selection.canUse("project-a"))

        selection.select("project-b")
        XCTAssertNotEqual(selection.id, speakingSelectionID)
        XCTAssertFalse(selection.canUse("project-a"))
        XCTAssertTrue(selection.canUse("project-b"))

        selection.select("project-a")
        XCTAssertNotEqual(selection.id, speakingSelectionID)
    }

    func testLeavingOneProjectEndsItsPlaybackSubscriptionAndPreservesItsPendingRequest() throws {
        let bridge = ScreenplayLiveDraftBridge.shared
        let previous = bridge.voiceProjectSelection
        defer { bridge.voiceProjectSelection = previous }
        let scope = StudioVoiceTaskScope()
        let pending = try XCTUnwrap(scope.beginDirectIfIdle())

        bridge.selectVoiceProject("playback-a")
        var stopsA = 0
        let a = bridge.playbackExit(for: "playback-a").sink { stopsA += 1 }
        defer { a.cancel() }
        bridge.selectVoiceProject("playback-a")
        XCTAssertEqual(stopsA, 0)

        bridge.selectVoiceProject("playback-b")
        XCTAssertEqual(stopsA, 1, "Retire A immediately, before a later network response or layout pass.")
        XCTAssertTrue(scope.isCurrent(pending), "A's completed scene still needs its original request to enter recovery.")
        var stopsB = 0
        let b = bridge.playbackExit(for: "playback-b").sink { stopsB += 1 }
        defer { b.cancel() }
        bridge.selectVoiceProject("playback-b")
        XCTAssertEqual(stopsB, 0)
        bridge.selectVoiceProject("playback-a")
        XCTAssertEqual(stopsA, 1)
        XCTAssertEqual(stopsB, 1)
    }

    func testDelayedContinuationRetiresOnlyItsOwnStaleProjectAndPlayback() async throws {
        let scope = StudioVoiceTaskScope()
        var project = StudioVoiceProjectSelection()
        project.select("a")
        let originalSelection = project.id
        let entered = VoiceTaskContinuationGate()
        let release = VoiceTaskContinuationGate()
        var delivered = false
        var retired = 0
        let first = scope.start { id in
            await entered.open()
            await release.wait()
            delivered = scope.permitsDelivery(id, phase: .request, ownerIsCurrent: true,
                projectIsCurrent: project.id == originalSelection && project.canUse("a")) { retired += 1 }
        }
        let work = try XCTUnwrap(scope.task)
        await entered.wait()
        project.select("b")
        await release.open()
        await work.value
        XCTAssertFalse(delivered)
        XCTAssertEqual(retired, 1)
        XCTAssertFalse(scope.permitsDelivery(first, phase: .request, ownerIsCurrent: true, projectIsCurrent: true))
        XCTAssertTrue(scope.permitsDelivery(first, phase: .playback, ownerIsCurrent: true, projectIsCurrent: true))

        let replacement = try XCTUnwrap(scope.beginDirectIfIdle())
        for phase in [StudioVoiceTaskScope.DeliveryPhase.request, .playback] {
            XCTAssertFalse(scope.permitsDelivery(first, phase: phase, ownerIsCurrent: true, projectIsCurrent: false) { retired += 1 })
            XCTAssertFalse(scope.permitsDelivery(replacement, phase: phase, ownerIsCurrent: false, projectIsCurrent: false) { retired += 1 })
        }
        XCTAssertEqual(retired, 1, "A superseded writer or turn cannot stop another invocation's audio.")
        XCTAssertTrue(scope.finish(replacement))
        XCTAssertTrue(scope.permitsDelivery(replacement, phase: .playback, ownerIsCurrent: true, projectIsCurrent: true))
        _ = scope.cancel()
        XCTAssertFalse(scope.permitsDelivery(replacement, phase: .playback, ownerIsCurrent: true, projectIsCurrent: true))
    }

    func testFirstClipEndingEarlyKeepsMicClosedUntilRemainderIsReady() {
        var handoff = StudioVoiceStreamHandoff()
        let remainder = URL(fileURLWithPath: "/tmp/voice-remainder.mp3")

        XCTAssertEqual(handoff.nextAction(), .wait)
        handoff.responseReady(remainder: remainder)
        XCTAssertEqual(handoff.nextAction(), .play(remainder))
        XCTAssertEqual(handoff.nextAction(), .alreadyHandled)
    }

    func testSingleClipCompletionRearmsExactlyOnceAfterResponseIsReady() {
        var handoff = StudioVoiceStreamHandoff()

        handoff.responseReady(remainder: nil)
        XCTAssertEqual(handoff.nextAction(), .finish)
        handoff.responseReady(remainder: nil)
        XCTAssertEqual(handoff.nextAction(), .alreadyHandled)
    }

    func testEarlyReturningOperationAutomaticallyReleasesItsSlot() async throws {
        let scope = StudioVoiceTaskScope()
        let id = scope.start { invocationID in
            XCTAssertTrue(scope.isCurrent(invocationID))
            return
        }
        let task = try XCTUnwrap(scope.task)
        XCTAssertTrue(scope.isCurrent(id))
        await task.value
        XCTAssertFalse(scope.isCurrent(id))
        XCTAssertNil(scope.task)
        let direct = try XCTUnwrap(scope.beginDirectIfIdle())
        XCTAssertTrue(scope.finish(direct))
    }

    func testReplacedPredecessorFinishesAfterSuccessorWithoutClearingIt() async throws {
        let scope = StudioVoiceTaskScope()
        let firstStarted = VoiceTaskContinuationGate()
        let releaseFirst = VoiceTaskContinuationGate()
        let secondStarted = VoiceTaskContinuationGate()
        let releaseSecond = VoiceTaskContinuationGate()
        let first = scope.start { _ in
            await firstStarted.open()
            await releaseFirst.wait()
        }
        let firstTask = try XCTUnwrap(scope.task)
        await firstStarted.wait()
        let second = scope.start { _ in
            await secondStarted.open()
            await releaseSecond.wait()
        }
        let secondTask = try XCTUnwrap(scope.task)
        await secondStarted.wait()
        XCTAssertNotEqual(first, second)
        XCTAssertTrue(firstTask.isCancelled)
        XCTAssertFalse(scope.isCurrent(first))
        await releaseFirst.open()
        await firstTask.value
        XCTAssertTrue(scope.isCurrent(second), "The predecessor's automatic finish must retain its successor.")
        XCTAssertNotNil(scope.task)
        XCTAssertFalse(scope.finish(first))
        await releaseSecond.open()
        await secondTask.value
        XCTAssertNil(scope.task)
        XCTAssertFalse(scope.isCurrent(second))
    }

    func testDirectReservationCannotTakeBusySlotOrFinishNewerTask() async throws {
        let scope = StudioVoiceTaskScope()
        let direct = try XCTUnwrap(scope.beginDirectIfIdle())
        XCTAssertNil(scope.task)
        XCTAssertTrue(scope.isCurrent(direct))
        XCTAssertNil(scope.beginDirectIfIdle(), "A direct reservation is busy even without a task handle.")
        let release = VoiceTaskContinuationGate()
        let replacement = scope.start { _ in await release.wait() }
        let replacementTask = try XCTUnwrap(scope.task)
        XCTAssertFalse(scope.finish(direct), "A stale direct caller cannot retire a newer task.")
        XCTAssertTrue(scope.isCurrent(replacement))
        XCTAssertNil(scope.beginDirectIfIdle(), "Direct callers must not take a task-owned slot.")
        await release.open()
        await replacementTask.value
        XCTAssertNil(scope.task)
        XCTAssertFalse(scope.isCurrent(replacement))
    }

    func testCancelInvalidatesHandleAndLateCompletionCannotClearReplacement() async throws {
        let scope = StudioVoiceTaskScope()
        XCTAssertFalse(scope.cancel())
        let started = VoiceTaskContinuationGate()
        let releaseOld = VoiceTaskContinuationGate()
        let releaseNew = VoiceTaskContinuationGate()
        let old = scope.start { _ in
            await started.open()
            await releaseOld.wait()
        }
        let oldTask = try XCTUnwrap(scope.task)
        await started.wait()
        XCTAssertFalse(oldTask.isCancelled)
        XCTAssertTrue(scope.cancel())
        XCTAssertTrue(oldTask.isCancelled)
        XCTAssertNil(scope.task)
        XCTAssertFalse(scope.isCurrent(old))
        XCTAssertFalse(scope.cancel(), "Cancellation of an idle scope is idempotent.")
        let replacement = scope.start { _ in await releaseNew.wait() }
        let replacementTask = try XCTUnwrap(scope.task)
        await releaseOld.open()
        await oldTask.value
        XCTAssertTrue(scope.isCurrent(replacement))
        XCTAssertNotNil(scope.task)
        XCTAssertFalse(scope.finish(old))
        XCTAssertTrue(scope.cancel())
        XCTAssertTrue(replacementTask.isCancelled)
        await releaseNew.open()
        await replacementTask.value
        XCTAssertNil(scope.task)
        XCTAssertFalse(scope.isCurrent(replacement))
    }

    func testCancelBeforeQueuedOperationStartsPreventsStaleWork() async throws {
        let scope = StudioVoiceTaskScope()
        var operationRan = false
        let id = scope.start { _ in operationRan = true }
        let task = try XCTUnwrap(scope.task)
        XCTAssertTrue(scope.cancel())
        await task.value
        XCTAssertTrue(task.isCancelled)
        XCTAssertFalse(operationRan)
        XCTAssertFalse(scope.isCurrent(id))
        XCTAssertNil(scope.task)
    }

    func testCancelRetiresDirectReservationAndStaleFinishPreservesNewDirectOwner() async throws {
        let scope = StudioVoiceTaskScope()
        let first = try XCTUnwrap(scope.beginDirectIfIdle())
        XCTAssertTrue(scope.cancel())
        XCTAssertFalse(scope.isCurrent(first))
        let second = try XCTUnwrap(scope.beginDirectIfIdle())
        XCTAssertNotEqual(first, second)
        XCTAssertFalse(scope.finish(first))
        XCTAssertTrue(scope.isCurrent(second))
        XCTAssertTrue(scope.finish(second))
        XCTAssertFalse(scope.finish(second))
        XCTAssertNil(scope.task)
    }
}

private actor VoiceTaskContinuationGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        guard !isOpen else { return }
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}
