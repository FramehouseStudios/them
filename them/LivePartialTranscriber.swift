import Foundation
import AVFoundation
import Speech

// Recognition state lives on the private serial queue. UI callbacks run on MainActor.
nonisolated final class LivePartialTranscriber: @unchecked Sendable {
    typealias PermissionReply = @Sendable (SFSpeechRecognizerAuthorizationStatus) -> Void
    private let queue: DispatchQueue
    private let authorizationStatus: @Sendable () -> SFSpeechRecognizerAuthorizationStatus
    private let requestAuthorization: @Sendable (@escaping PermissionReply) -> Void
    private let makeRecognizer: @Sendable (Locale) -> SFSpeechRecognizer?
    private let cadenceSeconds: TimeInterval = 0.14
    private let minCharsToEmit = 3

    // A permission request belongs to the app. Only the latest listening session may consume its answer.
    private var authorizationRequestPending = false
    private var pendingLocale: Locale?
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var lastEmitAt: Date = .distantPast
    private var lastEmittedText = ""

    @MainActor var onPartial: ((String) -> Void)?

    init(
        queue: DispatchQueue = DispatchQueue(label: "io.them.them.partial-transcriber"),
        authorizationStatus: @escaping @Sendable () -> SFSpeechRecognizerAuthorizationStatus = { SFSpeechRecognizer.authorizationStatus() },
        requestAuthorization: @escaping @Sendable (@escaping PermissionReply) -> Void = { SFSpeechRecognizer.requestAuthorization($0) },
        makeRecognizer: @escaping @Sendable (Locale) -> SFSpeechRecognizer? = { SFSpeechRecognizer(locale: $0) ?? SFSpeechRecognizer() }
    ) {
        self.queue = queue
        self.authorizationStatus = authorizationStatus
        self.requestAuthorization = requestAuthorization
        self.makeRecognizer = makeRecognizer
    }

    func start(localeIdentifier: String? = nil) {
        queue.async { [weak self] in
            guard let self, self.task == nil else { return }
            self.pendingLocale = Locale(identifier: localeIdentifier ?? Locale.preferredLanguages.first ?? "en-US")
            switch self.authorizationStatus() {
            case .authorized:
                self.startPendingRecognition()
            case .notDetermined:
                guard !self.authorizationRequestPending else { return }
                self.authorizationRequestPending = true
                self.requestAuthorization { [weak self] status in
                    guard let self else { return }
                    self.queue.async {
                        self.authorizationRequestPending = false
                        if status == .authorized {
                            self.startPendingRecognition()
                        } else {
                            self.pendingLocale = nil
                        }
                    }
                }
            default:
                self.pendingLocale = nil
            }
        }
    }

    private func startPendingRecognition() {
        guard let locale = pendingLocale else { return }
        pendingLocale = nil
        guard task == nil, let recognizer = makeRecognizer(locale), recognizer.isAvailable else { return }
        lastEmitAt = .distantPast
        lastEmittedText = ""

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        // Partial captions stay on device. Full-utterance recording is independent.
        if #available(iOS 16.0, macOS 13.0, *) {
            request.requiresOnDeviceRecognition = true
        }

        self.recognizer = recognizer
        self.request = request
        self.task = recognizer.recognitionTask(with: request) { [weak self, weak request] result, error in
            guard let self, let request else { return }
            self.queue.async {
                // Cancellation can deliver a final callback after a new request starts.
                guard self.request === request else { return }
                if let text = result?.bestTranscription.formattedString {
                    self.emitIfNeeded(text)
                }
                if result?.isFinal == true || error != nil {
                    self.request?.endAudio()
                    self.task?.cancel()
                    self.request = nil
                    self.task = nil
                }
            }
        }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        queue.async { [weak self] in
            guard let self else { return }
            self.request?.append(buffer)
        }
    }

    func stop(resetText: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            self.pendingLocale = nil
            self.request?.endAudio()
            self.task?.cancel()
            self.request = nil
            self.task = nil
            if resetText {
                self.lastEmitAt = .distantPast
                self.lastEmittedText = ""
                DispatchQueue.main.async { [weak self] in
                    self?.onPartial?("")
                }
            }
        }
    }

    private func emitIfNeeded(_ rawText: String) {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count >= minCharsToEmit else { return }
        guard text != lastEmittedText else { return }
        let now = Date()
        if now.timeIntervalSince(lastEmitAt) < cadenceSeconds {
            return
        }
        lastEmitAt = now
        lastEmittedText = text
        DispatchQueue.main.async { [weak self] in
            self?.onPartial?(text)
        }
    }
}
