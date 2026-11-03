import Foundation
import Combine
import OSLog
import UserNotifications

private let log = Logger(subsystem: "sheeptun", category: "DictationSession")

/// FluidAudio exposes no way to tell a first download from loading models already on disk
/// ("cached locally after first download" is all its documentation promises), so this state
/// says "preparing" rather than claiming a download that may not be happening.
enum ModelState: Equatable {
    case preparing
    case ready
    case failed(String)

    var displayName: String {
        switch self {
        case .preparing: return "Preparing model…"
        case .ready: return "Model: Ready"
        case .failed: return "Model failed"
        }
    }

    var systemImage: String {
        switch self {
        case .preparing: return "arrow.trianglehead.2.clockwise"
        case .ready: return "checkmark.circle"
        case .failed: return "exclamationmark.triangle"
        }
    }
}

@MainActor
final class DictationSession: ObservableObject {
    @Published private(set) var state: DictationState = .idle
    @Published private(set) var lastTranscription: String = ""
    @Published private(set) var modelState: ModelState = .preparing
    /// Survives the return to `.idle` so the menu still explains the last failure after the
    /// error state has cleared itself.
    @Published private(set) var lastFailure: String?

    var modelReady: Bool { modelState == .ready }

    private let audioRecorder: AudioRecording
    private let speechEngine: SpeechRecognitionEngine
    private let textInserter: TextInserting
    private let settings: AppSettings
    private let transcriptionLog: TranscriptionLogging?

    private var recordingURL: URL?
    private var activeTask: Task<Void, Never>?

    /// How long preparation may take before the user is told what the app is waiting for.
    private static let slowPreparationNotice = 8
    private var explainedSlowPreparation = false

    init(
        audioRecorder: AudioRecording,
        speechEngine: SpeechRecognitionEngine,
        textInserter: TextInserting,
        settings: AppSettings,
        transcriptionLog: TranscriptionLogging? = nil,
        skipWarmup: Bool = false
    ) {
        self.audioRecorder = audioRecorder
        self.speechEngine = speechEngine
        self.textInserter = textInserter
        self.settings = settings
        self.transcriptionLog = transcriptionLog
        if skipWarmup {
            modelState = .ready
        }
    }

    /// Kicks off model preparation. Called after notification authorization is in place,
    /// otherwise the first banners are dropped before the user has been asked.
    func start() async {
        guard !modelReady else { return }
        await warmUpEngine()
    }

    private func warmUpEngine() async {
        modelState = .preparing
        log.info("Preparing Parakeet TDT v3 for locale \(self.settings.locale.identifier)…")

        // Loading models already on disk takes seconds; a first download takes minutes. Rather
        // than announce a download on every launch, stay quiet and explain only once the wait
        // is long enough that the user needs to know why dictation is not working yet.
        explainedSlowPreparation = false
        let slowNotice = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.slowPreparationNotice))
            guard let self, case .preparing = self.modelState else { return }
            self.sendNotification(
                id: "model-preparing",
                title: "sheeptun: Preparing the speech model",
                body: "The first run downloads about 400 MB; later launches only load it from disk. Dictation works as soon as this finishes."
            )
            self.explainedSlowPreparation = true
        }

        let started = Date()
        do {
            try await speechEngine.prepare(locale: settings.locale)
            slowNotice.cancel()
            modelState = .ready
            log.info("Speech engine ready in \(Date().timeIntervalSince(started), format: .fixed(precision: 1))s")
            // Only worth a banner if the user was told to wait in the first place.
            if explainedSlowPreparation {
                sendNotification(
                    id: "model-ready",
                    title: "sheeptun: Model ready",
                    body: "Hold Right Option to start dictating."
                )
            }
        } catch {
            slowNotice.cancel()
            modelState = .failed(error.localizedDescription)
            log.error("Model preparation failed: \(error)")
            sendNotification(
                id: "model-failed",
                title: "sheeptun: Model unavailable",
                body: "Open the menu bar icon and choose Retry."
            )
        }
    }

    private func sendNotification(id: String, title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error { log.warning("Notification '\(id)' not delivered: \(error)") }
        }
    }

    func retryModelPreparation() async {
        guard case .failed = modelState else { return }
        await warmUpEngine()
    }

    func startDictation() async {
        guard state == .idle else {
            log.warning("startDictation called in non-idle state: \(self.state.displayName)")
            return
        }
        guard modelReady else {
            log.warning("startDictation called before model is ready")
            switch modelState {
            case .preparing:
                sendNotification(
                    id: "model-not-ready",
                    title: "sheeptun: Model still preparing",
                    body: "Dictation starts working as soon as the model has finished loading."
                )
            case .failed:
                sendNotification(
                    id: "model-not-ready",
                    title: "sheeptun: Model unavailable",
                    body: "Open the menu bar icon and choose Retry."
                )
            case .ready:
                break
            }
            return
        }
        log.info("Starting dictation")
        do {
            let url = try await audioRecorder.startRecording()
            recordingURL = url
            state = .recording
            log.info("Recording started → \(url.lastPathComponent)")
        } catch {
            log.error("Failed to start recording: \(error)")
            notifyRecordingFailure(error)
            transition(to: .error(error.localizedDescription))
            scheduleErrorRecovery()
        }
    }

    func stopDictation() async {
        guard state == .recording else {
            log.warning("stopDictation called in non-recording state: \(self.state.displayName)")
            return
        }
        log.info("Stopping dictation, starting processing")
        state = .processing
        activeTask?.cancel()
        activeTask = Task { await processRecording() }
    }

    func cancelDictation() async {
        log.info("Cancelling dictation")
        activeTask?.cancel()
        if audioRecorder.isRecording {
            _ = try? await audioRecorder.stopRecording()
        }
        cleanupTempFile()
        transition(to: .idle)
    }

    private func processRecording() async {
        defer { cleanupTempFile() }
        do {
            let url = try await audioRecorder.stopRecording()
            log.info("Audio file ready: \(url.lastPathComponent)")

            if Task.isCancelled { transition(to: .idle); return }

            log.info("Starting transcription")
            let transcription = try await speechEngine.transcribe(
                audioURL: url,
                locale: settings.locale,
                languageFilterCode: settings.languageFilterCode
            )
            log.info("Transcription result: \"\(transcription)\"")
            // Before the cancellation check: whatever was recognized is kept, even if never inserted.
            transcriptionLog?.append(
                transcription,
                locale: settings.locale,
                languageFilterCode: settings.languageFilterCode
            )

            if Task.isCancelled { transition(to: .idle); return }

            lastTranscription = transcription
            state = .inserting

            if settings.autoInsertText {
                log.info("Inserting text")
                try await textInserter.insert(transcription)
                log.info("Text inserted")
            }

            lastFailure = nil
            transition(to: .idle)
        } catch is CancellationError {
            log.info("Processing cancelled")
            transition(to: .idle)
        } catch SpeechRecognitionError.emptyResult {
            // Releasing the hotkey without speaking is routine — record it, but no banner.
            log.info("Empty transcription — returning to idle")
            lastFailure = "No speech detected"
            transition(to: .idle)
        } catch {
            log.error("Processing error: \(error)")
            notifyProcessingFailure(error)
            transition(to: .error(error.localizedDescription))
            scheduleErrorRecovery()
        }
    }

    /// Clears a sticky error state without blocking the caller — `startDictation` is awaited
    /// from the hotkey handler and must return immediately.
    private func scheduleErrorRecovery() {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard let self, case .error = self.state else { return }
            self.transition(to: .idle)
        }
    }

    /// A failure is invisible otherwise: the menu bar icon is the only feedback, and the user
    /// is looking at another app while holding the hotkey.
    private func notifyRecordingFailure(_ error: Error) {
        report(error, title: "sheeptun: Can't record")
    }

    /// Covers transcription and insertion — and `stopRecording`, which is awaited here, so a
    /// recording problem keeps its own wording rather than posing as a transcription failure.
    private func notifyProcessingFailure(_ error: Error) {
        if error is AudioRecorderError {
            report(error, title: "sheeptun: Can't record")
        } else {
            report(error, title: "sheeptun: Transcription failed")
        }
    }

    private func report(_ error: Error, title: String) {
        let body = Self.userFacingMessage(for: error)
        lastFailure = body
        sendNotification(id: "dictation-failed", title: title, body: body)
    }

    private static func userFacingMessage(for error: Error) -> String {
        switch error {
        case AudioRecorderError.deviceBusy:
            return "Another app is using the microphone. Quit it and try again."
        case AudioRecorderError.deviceUnavailable:
            return "The microphone is unavailable. Check the input device in System Settings."
        case AudioRecorderError.permissionDenied:
            return "Microphone access is denied. Grant it in System Settings → Privacy & Security."
        case AudioRecorderError.noAudioCaptured:
            return "No audio was captured. Hold the hotkey a little longer, or check the input device in System Settings."
        case AudioRecorderError.inputDeviceChanged:
            return "The microphone changed while recording — headphones connecting will do it. Press the hotkey again."
        case AudioRecorderError.writeFailed(let reason):
            return "Could not write the recording: \(reason)"
        case TextInsertionError.accessibilityDenied:
            return "Accessibility access is required to insert text. Grant it in System Settings."
        default:
            return error.localizedDescription
        }
    }

    private func transition(to newState: DictationState) {
        log.info("State: \(self.state.displayName) → \(newState.displayName)")
        state = newState
    }

    private func cleanupTempFile() {
        if let url = recordingURL {
            try? FileManager.default.removeItem(at: url)
            recordingURL = nil
        }
    }
}
