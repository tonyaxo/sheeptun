import FluidAudio
import Foundation
import OSLog

private let log = Logger(subsystem: "sheeptun", category: "FluidAudioParakeetEngine")

final class FluidAudioParakeetEngine: SpeechRecognitionEngine, @unchecked Sendable {
    private var asrManager: AsrManager?
    private let installer: ModelInstaller<AsrModels>

    init() {
        // While offline, FluidAudio reports a failed load instead of deleting the model and
        // downloading it again on its own; `ModelInstaller` decides that. Only the download
        // below goes online.
        ModelHub.offlineMode = true

        let directory = AsrModels.defaultCacheDirectory(for: .v3)
        installer = ModelInstaller(
            directory: directory,
            modelBytes: 483_000_000,
            filesPresent: { AsrModels.modelsExist(at: directory, version: .v3) },
            download: { onFraction in
                ModelHub.offlineMode = false
                defer { ModelHub.offlineMode = true }
                try await ModelHub.download(
                    .parakeetV3,
                    to: directory.deletingLastPathComponent(),
                    progressHandler: { progress in
                        guard case .downloading = progress.phase else { return }
                        // FluidAudio reserves the second half of the range for loading.
                        onFraction(progress.fractionCompleted * 2)
                    }
                )
            },
            load: { try await AsrModels.load(from: directory, version: .v3) }
        )
    }

    var isAvailable: Bool {
        get async { asrManager != nil }
    }

    func prepare(
        locale: Locale,
        onStage: @escaping @MainActor (ModelPreparationStage) -> Void
    ) async throws {
        guard asrManager == nil else {
            log.info("Model already loaded, skipping prepare")
            return
        }
        log.info("Preparing Parakeet TDT v3...")
        do {
            let models = try await installer.prepare(onStage: onStage)
            asrManager = AsrManager(config: .default, models: models)
            log.info("Parakeet TDT v3 ready")
        } catch let error as SpeechRecognitionError {
            throw error
        } catch {
            log.error("Failed to prepare Parakeet TDT v3: \(error)")
            throw SpeechRecognitionError.modelPreparationFailed(error.localizedDescription)
        }
    }

    func transcribe(audioURL: URL, locale: Locale, languageFilterCode: String?) async throws -> String {
        if asrManager == nil {
            try await prepare(locale: locale, onStage: { _ in })
        }
        guard let asrManager else {
            throw SpeechRecognitionError.modelNotInstalled
        }

        let language = languageFilterCode.flatMap { Language(rawValue: $0) }
        log.info("Running Parakeet TDT v3 transcription: \(audioURL.lastPathComponent), filter: \(language?.rawValue ?? "none")")
        let result: ASRResult
        do {
            var decoderState = TdtDecoderState.make(decoderLayers: 2)
            result = try await asrManager.transcribe(audioURL, decoderState: &decoderState, language: language)
        } catch {
            log.error("Transcription failed: \(error)")
            throw SpeechRecognitionError.transcriptionFailed(error.localizedDescription)
        }

        let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        log.info("Transcription result: \"\(text)\"")
        guard !text.isEmpty else {
            throw SpeechRecognitionError.emptyResult
        }
        return text
    }
}
