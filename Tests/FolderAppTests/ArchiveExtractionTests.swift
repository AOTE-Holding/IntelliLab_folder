import Foundation
import Testing
@testable import FolderApp

private func makeRoot() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("ExtractTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func hiddenLeftovers(in folder: URL) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix(".folder-") }
}

/// Compress with Folder itself, then unzip: what goes in must come out.
@Test func unzippingAFolderArchiveRestoresTheFolderBesideTheArchive() async throws {
    let root = try makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let folder = root.appendingPathComponent("Report", isDirectory: true)
    try FileManager.default.createDirectory(at: folder.appendingPathComponent("Sub"), withIntermediateDirectories: true)
    try Data("alpha".utf8).write(to: folder.appendingPathComponent("a.txt"))
    try Data("beta".utf8).write(to: folder.appendingPathComponent("Sub/b.txt"))

    let service = FileOperationService()
    let compressed = await service.compress([folder])
    let archive = try #require(compressed.succeeded.first?.destination)
    try FileManager.default.removeItem(at: folder)

    let report = await service.extract([archive])

    #expect(report.kind == .extract)
    #expect(report.allSucceeded)
    #expect(report.succeeded.first?.destination?.lastPathComponent == "Report")
    #expect(try String(contentsOf: folder.appendingPathComponent("a.txt"), encoding: .utf8) == "alpha")
    #expect(try String(contentsOf: folder.appendingPathComponent("Sub/b.txt"), encoding: .utf8) == "beta")
    #expect(FileManager.default.fileExists(atPath: archive.path), "The archive itself stays")
    #expect(try hiddenLeftovers(in: root).isEmpty)
}

@Test func anArchiveWithSeveralItemsIsWrappedInAFolderNamedAfterIt() async throws {
    let root = try makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let one = root.appendingPathComponent("one.txt")
    let two = root.appendingPathComponent("two.txt")
    try Data("1".utf8).write(to: one)
    try Data("2".utf8).write(to: two)

    let service = FileOperationService()
    let archive = try #require(await service.compress([one, two]).succeeded.first?.destination)
    #expect(archive.lastPathComponent == "Archive.zip")

    let report = await service.extract([archive])

    let destination = try #require(report.succeeded.first?.destination)
    #expect(destination.lastPathComponent == "Archive")
    let contents = try FileManager.default.contentsOfDirectory(atPath: destination.path).sorted()
    #expect(contents == ["one.txt", "two.txt"])
}

@Test func unzippingNeverReplacesAnExistingItem() async throws {
    let root = try makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("notes.txt")
    try Data("original".utf8).write(to: file)

    let service = FileOperationService()
    let archive = try #require(await service.compress([file]).succeeded.first?.destination)
    try Data("changed since".utf8).write(to: file)

    let report = await service.extract([archive])

    #expect(report.succeeded.first?.destination?.lastPathComponent == "notes (2).txt")
    #expect(try String(contentsOf: file, encoding: .utf8) == "changed since")
    #expect(try String(contentsOf: root.appendingPathComponent("notes (2).txt"), encoding: .utf8) == "original")
}

@Test func aDamagedArchiveFailsAndLeavesNothingBehind() async throws {
    let root = try makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let archive = root.appendingPathComponent("broken.zip")
    try Data("this is not a zip archive".utf8).write(to: archive)

    let report = await FileOperationService().extract([archive])

    #expect(report.failed.count == 1)
    #expect(report.failed.first?.message?.isEmpty == false)
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["broken.zip"])
}

@Test func onlyZipArchivesAreUnzipped() async throws {
    let root = try makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let other = root.appendingPathComponent("photo.png")
    try Data("png".utf8).write(to: other)

    let report = await FileOperationService().extract([other])

    #expect(report.failed.count == 1)
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["photo.png"])
}

@Test func oneBadArchiveDoesNotStopTheOthers() async throws {
    let root = try makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("good.txt")
    try Data("good".utf8).write(to: file)
    let service = FileOperationService()
    let good = try #require(await service.compress([file]).succeeded.first?.destination)
    try FileManager.default.removeItem(at: file)
    let bad = root.appendingPathComponent("bad.zip")
    try Data("nope".utf8).write(to: bad)

    let report = await service.extract([bad, good])

    #expect(report.failed.map(\.source) == [bad])
    #expect(report.succeeded.map(\.source) == [good])
    #expect(FileManager.default.fileExists(atPath: file.path))
}
