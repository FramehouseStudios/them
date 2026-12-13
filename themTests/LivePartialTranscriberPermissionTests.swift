import Speech
import XCTest
@testable import them

@MainActor
final class LivePartialTranscriberPermissionTests: XCTestCase {
    func testFirstGrantStartsTheListeningSessionWithoutAnotherStart() async {
        let speech = ControlledSpeechPermission()
        let transcriber = speech.makeTranscriber()

        transcriber.start(localeIdentifier: "fr-CA")
        transcriber.start(localeIdentifier: "fr-CA")
        XCTAssertEqual(speech.promptCount, 1)
        XCTAssertEqual(speech.requestedLocales, [])

        speech.resolve(.authorized)
        XCTAssertEqual(speech.requestedLocales, ["fr-CA"])
    }

    func testStopDuringPermissionPromptDoesNotStartRecognition() async {
        let speech = ControlledSpeechPermission()
        let transcriber = speech.makeTranscriber()

        transcriber.start(localeIdentifier: "en-US")
        transcriber.stop(resetText: false)
        speech.resolve(.authorized)
        XCTAssertEqual(speech.promptCount, 1)
        XCTAssertEqual(speech.requestedLocales, [])
    }

    func testStartingAgainBeforePermissionReturnsUsesOnlyTheNewLocale() async {
        let speech = ControlledSpeechPermission()
        let transcriber = speech.makeTranscriber()

        transcriber.start(localeIdentifier: "en-US")
        transcriber.stop(resetText: false)
        transcriber.start(localeIdentifier: "es-MX")
        speech.resolve(.authorized)

        XCTAssertEqual(speech.promptCount, 1)
        XCTAssertEqual(speech.requestedLocales, ["es-MX"])
    }

    func testPermissionChangedInSettingsIsReadOnTheNextStart() async {
        let speech = ControlledSpeechPermission()
        let transcriber = speech.makeTranscriber()

        transcriber.start(localeIdentifier: "en-US")
        speech.resolve(.denied)
        transcriber.start(localeIdentifier: "en-US")
        XCTAssertEqual(speech.requestedLocales, [])
        transcriber.stop(resetText: false)

        speech.changeInSettings(to: .authorized)
        transcriber.start(localeIdentifier: "de-DE")
        XCTAssertEqual(speech.promptCount, 1)
        XCTAssertEqual(speech.requestedLocales, ["de-DE"])
    }
}

nonisolated private final class ControlledSpeechPermission: @unchecked Sendable {
    private let queue = DispatchQueue(label: "them.tests.speech-permission")
    private var status = SFSpeechRecognizerAuthorizationStatus.notDetermined
    private var reply: LivePartialTranscriber.PermissionReply?
    private var prompts = 0
    private var locales = [String]()

    var promptCount: Int { queue.sync { prompts } }
    var requestedLocales: [String] { queue.sync { locales } }

    func makeTranscriber() -> LivePartialTranscriber {
        LivePartialTranscriber(
            queue: queue,
            authorizationStatus: { self.status },
            requestAuthorization: { reply in
                self.prompts += 1
                self.reply = reply
            },
            makeRecognizer: { locale in
                self.locales.append(locale.identifier)
                return nil
            }
        )
    }

    func resolve(_ status: SFSpeechRecognizerAuthorizationStatus) {
        queue.sync {
            self.status = status
            XCTAssertNotNil(reply)
            reply?(status)
            reply = nil
        }
    }

    func changeInSettings(to status: SFSpeechRecognizerAuthorizationStatus) {
        queue.sync { self.status = status }
    }
}
