import XCTest

#if os(iOS)
final class ScreenplayIntegrityMoveUITests: XCTestCase {
    @MainActor
    func testMoveAllKeepsBothScreenplayPassagesAndTheirSpacing() throws {
        let beginning = "INT. ROOM - NIGHT\n\nJUNE\nCan’t we use clapping from another show?\n\n"
        let between = "\n\nINT. HALL - DAY\nMAYA\nWait here.\n\n"
        let end = "\n\nINT. STREET - NIGHT\nA door opens."
        let draft = beginning + "Can you help with block one?" + "\n" + between
            + "Can you help with block two?" + "\n" + end
        let app = XCUIApplication()
        // XCTest transports launch arguments one line at a time. Encode the
        // multiline draft as a quoted defaults value so every newline survives.
        let argument = String(decoding: try JSONEncoder().encode(draft), as: UTF8.self)
        app.launchArguments = ["--ui-testing", "--ui-reset-state", "--ui-skip-onboarding",
            "--ui-open-studio", "-studio_debug_submit_transport_mode", "stub",
            "-studio_debug_manual_edit_text", argument, "-studio_debug_manual_edit_token", "73737"]
        app.launch()
        defer { app.terminate() }
        let snapshot = app.descendants(matching: .any)["studio.draft.snapshot"].firstMatch
        guard snapshot.waitForExistence(timeout: 15) else { return XCTFail("Studio did not expose the screenplay") }
        XCTAssertEqual(snapshot.label, draft)
        let review = app.buttons["studio.page.integrity.banner"]
        XCTAssertTrue(review.waitForExistence(timeout: 8))
        XCTAssertEqual(review.label, "Review 2 passages")
        let bulkMove = app.buttons["studio.draft.integrity.move-all"]
        XCTAssertFalse(bulkMove.exists && bulkMove.isHittable)
        review.tap()
        for (identifier, words) in [
            ("studio.draft.integrity.passage.6-6", "Can you help with block one?\n"),
            ("studio.draft.integrity.passage.13-13", "Can you help with block two?\n")
        ] {
            let quote = app.staticTexts[identifier]
            guard quote.waitForExistence(timeout: 4) else { return XCTFail("Missing quoted passage \(identifier)") }
            XCTAssertEqual(Array(quote.label.utf8), Array(words.utf8))
            XCTAssertTrue(quote.isHittable && app.frame.contains(quote.frame), "The quoted passage must be on screen.")
        }
        let capture = XCTAttachment(screenshot: app.screenshot())
        capture.name = "Review of both quoted screenplay passages"
        capture.lifetime = .keepAlways
        add(capture)
        let move = app.buttons["studio.draft.integrity.move-all"]
        guard move.waitForExistence(timeout: 8), move.isHittable else {
            return XCTFail("Studio did not present the two-block action")
        }
        move.tap()
        let expected = beginning + between + end
        let complete = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", expected), object: snapshot)
        XCTAssertEqual(XCTWaiter.wait(for: [complete], timeout: 6), .completed)
        XCTAssertEqual(Array(snapshot.label.utf8), Array(expected.utf8))

        app.terminate()
        app.launchArguments = ["--ui-testing", "--ui-preserve-state", "--ui-skip-onboarding",
            "--ui-open-studio", "-studio_debug_submit_transport_mode", "stub"]
        app.launch()
        let restored = app.descendants(matching: .any)["studio.restore.snapshot"].firstMatch
        guard restored.waitForExistence(timeout: 12) else { return XCTFail("Studio did not reopen") }
        let twoPins = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let payload = try? JSONSerialization.jsonObject(with: Data(restored.label.utf8)) as? [String: Any]
            return payload?["project_key"] as? String == "live-draft"
                && payload?["ask_note_history_count"] as? Int == 2
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [twoPins], timeout: 8), .completed)
    }
}
#endif
