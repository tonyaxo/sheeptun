import Foundation
import OSLog

private let log = Logger(subsystem: "sheeptun", category: "ModelInstaller")

nonisolated enum ModelPreparationStage: Equatable, Sendable {
    /// Reading the model from disk; the network is not involved.
    case loading
    case downloading(percent: Int)
}

/// Gets the speech model onto the disk and into memory, keeping at most one copy of it.
///
/// FluidAudio can do this itself, but it answers any failed write or load by deleting the model
/// and starting the download over, without looking at the free space. On a full disk that repeats
/// on every launch. Here the space is checked before each download, and one launch downloads the
/// model at most once.
struct ModelInstaller<Model> {
    /// Holds this model and nothing else: it is deleted as a whole.
    let directory: URL
    /// Size of the complete download.
    let modelBytes: Int64
    /// Kept free on top of the download: Core ML writes its own compiled copy on first load.
    var headroomBytes: Int64 = 500_000_000
    var freeBytes: () -> Int64? = { systemFreeBytes() }
    let filesPresent: () -> Bool
    /// Must continue an interrupted download. Reports the completed fraction, 0...1.
    let download: (@escaping @Sendable (Double) -> Void) async throws -> Void
    let load: () async throws -> Model

    func prepare(onStage: @escaping @MainActor (ModelPreparationStage) -> Void) async throws -> Model {
        var downloaded = false
        while true {
            if !isComplete {
                try await install(onStage: onStage)
                downloaded = true
            }
            onStage(.loading)
            do {
                return try await load()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                log.error("Model failed to load, deleting it: \(error)")
                // Throws when nothing was deleted, which also keeps this loop finite.
                try FileManager.default.removeItem(at: directory)
                // Files fetched a moment ago would only fail the same way again.
                if downloaded { throw error }
            }
        }
    }

    // MARK: - Download

    private func install(onStage: @escaping @MainActor (ModelPreparationStage) -> Void) async throws {
        let required = max(0, modelBytes - bytesOnDisk) + headroomBytes
        if let available = freeBytes(), available < required {
            log.error("Not downloading the model: \(required) bytes needed, \(available) available")
            throw SpeechRecognitionError.insufficientDiskSpace(required: required, available: available)
        }

        onStage(.downloading(percent: 0))
        // Progress arrives with every network packet; only whole percents are worth a UI update.
        let lastPercent = OSAllocatedUnfairLock(initialState: 0)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data().write(to: unfinishedMarker)
            try await download { fraction in
                let percent = min(Int(fraction * 100), 100)
                let advanced = lastPercent.withLock { last in
                    guard percent > last else { return false }
                    last = percent
                    return true
                }
                guard advanced else { return }
                Task { @MainActor in onStage(.downloading(percent: percent)) }
            }
            for file in stagingFiles { try FileManager.default.removeItem(at: file) }
            guard filesPresent() else {
                throw SpeechRecognitionError.modelPreparationFailed("the download is incomplete")
            }
            try FileManager.default.removeItem(at: unfinishedMarker)
        } catch where ranOutOfSpace(error) {
            log.error("Disk filled up during the model download, deleting the partial files: \(error)")
            try? FileManager.default.removeItem(at: directory)
            throw SpeechRecognitionError.diskFilledDuringDownload(required: modelBytes + headroomBytes)
        }
        // Any other failure keeps the partial files, so the next attempt continues from them.
    }

    // MARK: - Files

    /// Present while a download is unfinished. Without it, a download cut off between two files
    /// looks like an installed model.
    private var unfinishedMarker: URL {
        directory.appendingPathComponent(".download-unfinished")
    }

    private var isComplete: Bool {
        filesPresent()
            && !FileManager.default.fileExists(atPath: unfinishedMarker.path)
            && stagingFiles.isEmpty
    }

    /// What FluidAudio keeps next to a file while downloading it.
    private var stagingFiles: [URL] {
        files.filter { ["partial", "etag"].contains($0.pathExtension) }
    }

    private var bytesOnDisk: Int64 {
        files.reduce(0) { total, file in
            total + Int64((try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
    }

    private var files: [URL] {
        let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.fileSizeKey])
        return enumerator?.compactMap { $0 as? URL } ?? []
    }

    // MARK: - Disk space

    private func ranOutOfSpace(_ error: Error) -> Bool {
        var current: NSError? = error as NSError
        while let nsError = current {
            if nsError.domain == NSCocoaErrorDomain, nsError.code == NSFileWriteOutOfSpaceError { return true }
            if nsError.domain == NSPOSIXErrorDomain, nsError.code == Int(ENOSPC) { return true }
            current = nsError.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        // On a full disk a file that could not be created is reported as "no such file".
        return (freeBytes() ?? .max) < 10_000_000
    }
}

/// Free space on the volume holding the app's container, counting what macOS can purge.
private func systemFreeBytes() -> Int64? {
    let values = try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(
        forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
    if let bytes = values?.volumeAvailableCapacityForImportantUsage, bytes > 0 { return bytes }
    return values?.volumeAvailableCapacity.map(Int64.init)
}
