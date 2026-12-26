import Combine
import Foundation
import Testing
@testable import sheeptun

/// Stands in for FluidAudio: "downloads" one file into a temporary folder.
@MainActor
private final class FakeModel {
    nonisolated static let modelBytes: Int64 = 100_000_000
    static let headroomBytes: Int64 = 50_000_000

    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("model-installer-\(UUID().uuidString)", isDirectory: true)
    var freeBytes: Int64 = 1_000_000_000
    var downloadError: Error?
    var loadErrors: [Error] = []
    private(set) var downloadCount = 0
    private var allStages: [ModelPreparationStage] = []

    /// Without the percents: they are delivered asynchronously, so their order is not fixed.
    var stages: [ModelPreparationStage] {
        allStages.filter { $0 == .loading || $0 == .downloading(percent: 0) }
    }
    var weights: URL { directory.appendingPathComponent("weight.bin") }
    var partialWeights: URL { weights.appendingPathExtension("partial") }
    var folderExists: Bool { FileManager.default.fileExists(atPath: directory.path) }

    /// A sparse file: it has the size but takes no disk space.
    func write(_ url: URL, bytes: Int64 = FakeModel.modelBytes) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data().write(to: url)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(bytes))
        try handle.close()
    }

    func prepare() async throws -> String {
        try await ModelInstaller(
            directory: directory,
            modelBytes: Self.modelBytes,
            headroomBytes: Self.headroomBytes,
            freeBytes: { self.freeBytes },
            filesPresent: { FileManager.default.fileExists(atPath: self.weights.path) },
            download: { onFraction in
                self.downloadCount += 1
                if let error = self.downloadError {
                    try self.write(self.partialWeights, bytes: 60_000_000)
                    throw error
                }
                try? FileManager.default.removeItem(at: self.partialWeights)
                try self.write(self.weights)
                onFraction(1)
            },
            load: {
                if !self.loadErrors.isEmpty { throw self.loadErrors.removeFirst() }
                return "model"
            }
        ).prepare { self.allStages.append($0) }
    }

    func cleanUp() { try? FileManager.default.removeItem(at: directory) }
}

private let corrupted = CocoaError(.fileReadCorruptFile)

@Suite("ModelInstaller")
@MainActor
struct ModelInstallerTests {
    private let fake = FakeModel()

    @Test("a model on disk is loaded without a download, however little space is left")
    func installedModelIsNotDownloaded() async throws {
        defer { fake.cleanUp() }
        try fake.write(fake.weights)
        fake.freeBytes = 0

        #expect(try await fake.prepare() == "model")
        #expect(fake.downloadCount == 0)
        #expect(fake.stages == [.loading])
    }

    @Test("a missing model is downloaded once and reused by the next launch")
    func missingModelIsDownloadedOnce() async throws {
        defer { fake.cleanUp() }

        #expect(try await fake.prepare() == "model")
        #expect(try await fake.prepare() == "model")
        #expect(fake.downloadCount == 1)
        #expect(fake.stages == [.downloading(percent: 0), .loading, .loading])
    }

    @Test("too little space is reported before anything is downloaded")
    func notEnoughSpace() async throws {
        defer { fake.cleanUp() }
        fake.freeBytes = 149_000_000

        let error = await #expect(throws: SpeechRecognitionError.self) { try await fake.prepare() }
        guard case .insufficientDiskSpace(150_000_000, 149_000_000) = error else {
            Issue.record("Unexpected error: \(String(describing: error))")
            return
        }
        #expect(fake.downloadCount == 0)
        #expect(!fake.folderExists)
    }

    @Test("a disk that fills up mid-download is reported and the partial files are deleted")
    func diskFillsUp() async throws {
        defer { fake.cleanUp() }
        // The shape FileHandle throws on a full disk.
        fake.downloadError = NSError(
            domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError,
            userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))])

        let error = await #expect(throws: SpeechRecognitionError.self) { try await fake.prepare() }
        guard case .diskFilledDuringDownload = error else {
            Issue.record("Unexpected error: \(String(describing: error))")
            return
        }
        #expect(fake.downloadCount == 1)
        #expect(!fake.folderExists)
    }

    @Test("a dropped connection keeps the partial files, and they count towards the space needed")
    func droppedConnectionResumes() async throws {
        defer { fake.cleanUp() }
        fake.downloadError = URLError(.networkConnectionLost)
        await #expect(throws: URLError.self) { try await fake.prepare() }
        #expect(FileManager.default.fileExists(atPath: fake.partialWeights.path))

        // 60 of 100 MB are there already, so 90 MB free is enough to finish.
        fake.downloadError = nil
        fake.freeBytes = 90_000_000
        #expect(try await fake.prepare() == "model")
        #expect(fake.downloadCount == 2)
    }

    @Test("a download cut off between two files is not mistaken for an installed model")
    func unfinishedDownloadIsNotInstalled() async throws {
        defer { fake.cleanUp() }
        try fake.write(fake.weights)
        try fake.write(fake.directory.appendingPathComponent(".download-unfinished"), bytes: 0)

        #expect(try await fake.prepare() == "model")
        #expect(fake.downloadCount == 1)
    }

    @Test("a damaged model is deleted and downloaded again")
    func damagedModelIsReplaced() async throws {
        defer { fake.cleanUp() }
        try fake.write(fake.weights)
        fake.loadErrors = [corrupted]

        #expect(try await fake.prepare() == "model")
        #expect(fake.downloadCount == 1)
    }

    @Test("a damaged model is deleted even when there is no space for a new one")
    func damagedModelIsDeletedWithoutSpace() async throws {
        defer { fake.cleanUp() }
        try fake.write(fake.weights)
        fake.loadErrors = [corrupted]
        fake.freeBytes = 1_000_000

        await #expect(throws: SpeechRecognitionError.self) { try await fake.prepare() }
        #expect(fake.downloadCount == 0)
        #expect(!fake.folderExists)
    }

    @Test("a model that never loads is downloaded once, not in a loop")
    func brokenModelIsNotDownloadedInALoop() async throws {
        defer { fake.cleanUp() }
        fake.loadErrors = [corrupted, corrupted]

        await #expect(throws: CocoaError.self) { try await fake.prepare() }
        #expect(fake.downloadCount == 1)
        #expect(!fake.folderExists)
    }
}

@Suite("Model state")
@MainActor
struct ModelStateTests {
    @Test("a failure keeps its reason, and Retry recovers")
    func failureThenRetry() async {
        let engine = MockSpeechEngine()
        let reason = SpeechRecognitionError.insufficientDiskSpace(required: 983_000_000, available: 200_000_000)
        engine.prepareError = reason
        let session = makeSession(engine: engine, skipWarmup: false)

        await session.start()
        #expect(session.modelState == .failed(reason.localizedDescription))
        #expect(reason.localizedDescription.contains("983 MB needed, 200 MB free"))

        engine.prepareError = nil
        await session.retryModelPreparation()
        #expect(session.modelState == .ready)
    }

    @Test("progress moves forward only and cannot reopen a finished download")
    func progress() async {
        let engine = MockSpeechEngine()
        let session = makeSession(engine: engine, skipWarmup: false)
        var shown: [ModelState] = []
        let subscription = session.$modelState.dropFirst().sink { shown.append($0) }
        defer { subscription.cancel() }

        engine.prepareStages = [
            .downloading(percent: 0), .downloading(percent: 40), .downloading(percent: 30),
            .loading, .downloading(percent: 100)
        ]
        await session.start()

        #expect(shown == [
            .loading, .downloading(percent: 0), .downloading(percent: 40), .loading, .ready
        ])
    }
}
