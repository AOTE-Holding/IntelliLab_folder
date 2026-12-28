import Foundation
import Testing
@testable import FolderApp

private actor ProgressLog {
    private(set) var reports: [FileOperationProgress] = []
    func append(_ report: FileOperationProgress) { reports.append(report) }
}

/// A folder of a few huge videos used to sit at 0% with an estimate of days,
/// because one video counted as one item among thousands. Compression now
/// measures bytes, also inside a single large file.
@Test func compressingALargeFileReportsProgressInsideTheFile() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("ByteProgress-\(UUID().uuidString)")
    let folder = root.appendingPathComponent("Video", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    // Random bytes do not compress, like video, so the file takes a while.
    let bigSize = 48 * 1_024 * 1_024
    var generator = SystemRandomNumberGenerator()
    var big = Data(count: bigSize)
    big.withUnsafeMutableBytes { buffer in
        let words = buffer.bindMemory(to: UInt64.self)
        for index in words.indices { words[index] = generator.next() }
    }
    try big.write(to: folder.appendingPathComponent("clip.bin"))
    try Data("small".utf8).write(to: folder.appendingPathComponent("note.txt"))

    let log = ProgressLog()
    let report = await FileOperationService().compress([folder]) { await log.append($0) }
    let reports = await log.reports

    #expect(report.results.allSatisfy { $0.outcome == .succeeded })
    let expectedTotal = Int64(bigSize + 5)
    #expect(reports.allSatisfy { $0.totalBytes == expectedTotal })
    #expect(reports.last?.completedBytes == expectedTotal)
    #expect(reports.last?.fractionCompleted == 1)
    #expect(zip(reports, reports.dropFirst()).allSatisfy { $0.completedBytes <= $1.completedBytes },
            "Progress never runs backwards")
    #expect(reports.contains { $0.completedBytes > 0 && $0.completedBytes < Int64(bigSize) },
            "The bar moves while the large file is being added")
}

@Test func theProgressWindowNamesTheOperation() {
    #expect(fileOperationProgressTitle(for: .compress) == "Compressing")
    #expect(fileOperationProgressTitle(for: .extract) == "Unzipping")
    #expect(fileOperationProgressTitle(for: .rotate) == "Rotating Images")
    #expect(fileOperationProgressTitle(for: .copy) == "Transferring Files")
    #expect(fileOperationProgressTitle(for: nil) == "Transferring Files")
}
