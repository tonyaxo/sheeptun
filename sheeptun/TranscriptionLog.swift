import Foundation
import OSLog

private let log = Logger(subsystem: "sheeptun", category: "TranscriptionLog")

protocol TranscriptionLogging {
    func append(_ text: String, locale: Locale, languageFilterCode: String?)
}

/// Append-only history of every dictation, one JSON object per line (JSON Lines):
///
///     {"timestamp":"2026-11-03T10:15:30Z","text":"привет мир","locale":"ru-RU","languageFilter":null}
///
/// Plain text, so `cat`, `grep` and `jq` read it. Never rotated or truncated.
final class TranscriptionLog: TranscriptionLogging {
    private nonisolated struct Entry: Encodable, Sendable {
        let timestamp: Date
        let text: String
        let locale: String
        let languageFilter: String?
    }

    let fileURL: URL
    private let queue = DispatchQueue(label: "sheeptun.transcription-log")
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return encoder
    }()

    static var defaultFileURL: URL {
        FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("sheeptun", isDirectory: true)
            .appendingPathComponent("transcriptions.jsonl")
    }

    init(fileURL: URL = TranscriptionLog.defaultFileURL) {
        self.fileURL = fileURL
    }

    func append(_ text: String, locale: Locale, languageFilterCode: String?) {
        let entry = Entry(
            timestamp: Date(),
            text: text,
            locale: locale.identifier,
            languageFilter: languageFilterCode
        )
        queue.async { [fileURL, encoder] in
            do {
                var line = try encoder.encode(entry)
                line.append(0x0A)
                try FileManager.default.createDirectory(
                    at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                if !FileManager.default.fileExists(atPath: fileURL.path) {
                    try line.write(to: fileURL)
                    return
                }
                let handle = try FileHandle(forWritingTo: fileURL)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: line)
            } catch {
                log.error("Could not write transcription log: \(error)")
            }
        }
    }
}
