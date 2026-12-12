import XCTest
@testable import them

@MainActor
final class ScreenplayStudioRecoveredPinHistoryTests: XCTestCase {
    private typealias Exchange = ScreenplayStudioScreen.StudioAskNoteExchange

    func testRecoveredPinsWithMatchingPreviewsRetainDistinctIdentityAndPageBytes() throws {
        let prefix = String(repeating: "A", count: 100)
        let firstText = "  " + prefix + "\r\n🎬 e\u{301}\t"
        let secondText = "  " + prefix + "\r\n🎬 \u{e9}\t"
        let entries = [makeExchange(firstText), makeExchange(secondText), makeExchange(firstText)]
        let keys = try entries.map { try XCTUnwrap($0.recoveredPageBlockHistoryKey) }
        XCTAssertEqual(Set(keys).count, 3)

        let stored = try JSONEncoder().encode(entries)
        let reloaded = try JSONDecoder().decode([Exchange].self, from: stored)
        XCTAssertEqual(reloaded.map(\.id), entries.map(\.id))
        XCTAssertEqual(reloaded.map(\.recoveredPageBlockHistoryKey), entries.map(\.recoveredPageBlockHistoryKey))
        let bodies = try reloaded.map { Data(try XCTUnwrap($0.developmentText).utf8) }
        XCTAssertEqual(bodies, [firstText, secondText, firstText].map { Data($0.utf8) })
    }

    func testOrdinaryVoicePinUsesExistingHistoryIdentity() {
        let entry = makeExchange("A line to keep.", prompt: "Keep this note.")
        XCTAssertNil(entry.recoveredPageBlockHistoryKey)
    }

    private func makeExchange(_ text: String, prompt: String? = nil) -> Exchange {
        Exchange(
            id: UUID(),
            backendThreadID: nil,
            backendTurn: nil,
            requestID: nil,
            prompt: prompt ?? Exchange.recoveredBlockPrompt,
            target: .voicePin,
            source: .typed,
            noteTitle: Exchange.recoveredBlockTitle,
            noteBody: "Identical preview",
            developmentText: text,
            writeID: nil,
            replacedWriteID: nil,
            anchorLine: 12,
            anchorEndLine: 13,
            anchorSceneLabel: "Same scene",
            anchorExcerpt: nil,
            insertedText: nil,
            timestamp: Date(timeIntervalSince1970: 1)
        )
    }
}
