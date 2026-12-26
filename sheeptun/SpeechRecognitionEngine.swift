import Foundation

/// Protocol isolating the speech-to-text engine so implementations can be swapped
/// (e.g. Apple Speech → FluidAudio + Parakeet TDT v3).
protocol SpeechRecognitionEngine: AnyObject, Sendable {
    /// Returns `true` when the engine is ready to transcribe.
    var isAvailable: Bool { get async }

    /// Downloads the model if it is missing and loads it, reporting which of the two is going on.
    func prepare(
        locale: Locale,
        onStage: @escaping @MainActor (ModelPreparationStage) -> Void
    ) async throws

    /// Transcribes the audio at `url` and returns the plain-text result.
    /// Pass `languageFilterCode` (BCP-47 like "ru", "en") to restrict tokens to that language's
    /// script. Pass `nil` to disable filtering — best for mixed-language speech.
    func transcribe(audioURL: URL, locale: Locale, languageFilterCode: String?) async throws -> String
}

enum SpeechRecognitionError: LocalizedError {
    case engineUnavailable
    case modelNotInstalled
    case modelPreparationFailed(String)
    case insufficientDiskSpace(required: Int64, available: Int64)
    case diskFilledDuringDownload(required: Int64)
    case transcriptionFailed(String)
    case emptyResult

    var errorDescription: String? {
        switch self {
        case .engineUnavailable: return "Speech recognition engine is not available on this device."
        case .modelNotInstalled: return "Speech recognition model is not installed."
        case .modelPreparationFailed(let reason): return "Could not prepare the speech model: \(reason)"
        case .insufficientDiskSpace(let required, let available):
            return "Not enough disk space for the speech model: \(Self.size(required)) needed, \(Self.size(available)) free."
        case .diskFilledDuringDownload(let required):
            return "The disk filled up while downloading the speech model: \(Self.size(required)) of free space needed."
        case .transcriptionFailed(let reason): return "Transcription failed: \(reason)"
        case .emptyResult: return "No speech detected."
        }
    }

    /// In English like the text around it, whatever the system language is.
    private static func size(_ bytes: Int64) -> String {
        bytes.formatted(.byteCount(style: .file).locale(Locale(identifier: "en_US")))
    }
}
