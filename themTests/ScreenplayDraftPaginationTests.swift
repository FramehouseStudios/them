import XCTest
@testable import them

@MainActor
final class ScreenplayDraftPaginationTests: XCTestCase {
    func testBreaksBoundTheRangeAndRestartTheLineBudget() throws {
        let lines = ["===", "", "First.", "Third.", "Fourth.", "====", "===", "Last.", "", "==="]
        for separator in ["\n", "\r\n", "\r"] {
            let layout = ScreenplayDraftPagination(draft: lines.joined(separator: separator), density: 2)
            let pages = try XCTUnwrap(layout.explicitPages)
            XCTAssertEqual(layout.estimatedCount, 3)
            XCTAssertEqual(pages.map(\.startLine), [3, 5, 8])
            XCTAssertEqual(pages.map(\.endLine), [4, 5, 8])
            XCTAssertEqual(pages.map(\.lineCount), [2, 1, 1])
        }
    }

    func testAuthoredPageAnchorIndexesTheNativeSourceForMixedLineEndings() throws {
        let draft = "🎬 First.\r\n\r===\r\rNow the room goes up.\n"
        let pages = try XCTUnwrap(ScreenplayDraftPagination(draft: draft, density: 55).explicitPages)
        let target = try XCTUnwrap(pages.last)
        let range = ScreenplaySourceLine.range(target.startLine, in: draft)
        let original = draft as NSString
        XCTAssertEqual(original.substring(with: range), "Now the room goes up.")
        XCTAssertEqual(ScreenplaySourceLine.number(for: range.location, in: draft), target.startLine)
        let firstBreak = original.range(of: "\r\n")
        XCTAssertEqual(ScreenplaySourceLine.number(for: firstBreak.location + 1, in: draft), 1)
        XCTAssertEqual(ScreenplaySourceLine.number(for: NSMaxRange(firstBreak), in: draft), 2)
    }

    func testOnlyStandaloneMarkersOverrideRemotePagination() {
        var cache = ScreenplayDraftPagination.Cache()
        let literal = "One.\n===.\n === \n==\nTwo."
        XCTAssertNil(cache.layout(for: literal, density: 3).explicitPages)
        XCTAssertEqual(cache.layout(for: literal, density: 3).estimatedCount, 2)
        XCTAssertEqual(cache.layout(for: "===\n\n====", density: 55).explicitPages, [])
        let marked = "One.\nTwo.\n===\nThree."
        XCTAssertEqual(cache.layout(for: marked, density: 2).estimatedCount, 2)
        XCTAssertEqual(cache.layout(for: marked, density: 1).estimatedCount, 3)
        XCTAssertNil(cache.layout(for: "One.", density: 1).explicitPages)
        XCTAssertEqual(cache.layout(for: " \n", density: 55).estimatedCount, 0)
    }
}
