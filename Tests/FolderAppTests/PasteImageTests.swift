import AppKit
import Foundation
import Testing
@testable import FolderApp

private func pngData() throws -> Data {
    let bitmap = try #require(NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 3, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    ))
    return try #require(bitmap.representation(using: .png, properties: [:]))
}

private func privatePasteboard() -> NSPasteboard {
    NSPasteboard(name: NSPasteboard.Name("FolderPasteTests-\(UUID().uuidString)"))
}

@MainActor
@Test func aCopiedImageCanBePastedAsAFile() throws {
    let pasteboard = privatePasteboard()
    defer { pasteboard.releaseGlobally() }
    let png = try pngData()
    pasteboard.clearContents()
    pasteboard.setData(png, forType: .png)

    let clipboard = ClipboardManager(pasteboard: pasteboard, operationService: FileOperationService())

    #expect(clipboard.hasImage())
    #expect(!clipboard.hasFiles())
    #expect(clipboard.hasClipboardContent())
    #expect(clipboard.imagePNGData() == png, "PNG data is kept unchanged")
}

@MainActor
@Test func aTIFFImageIsConvertedToPNG() throws {
    let pasteboard = privatePasteboard()
    defer { pasteboard.releaseGlobally() }
    let tiff = try #require(NSImage(data: try pngData())?.tiffRepresentation)
    pasteboard.clearContents()
    pasteboard.setData(tiff, forType: .tiff)

    let png = try #require(ClipboardManager(pasteboard: pasteboard, operationService: FileOperationService()).imagePNGData())

    #expect(png.starts(with: [0x89, 0x50, 0x4E, 0x47]))
    #expect(NSBitmapImageRep(data: png)?.pixelsWide == 4)
}

@MainActor
@Test func copiedFilesWinOverTheirIconImage() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("PasteFiles-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("doc.txt")
    try Data("x".utf8).write(to: file)

    let pasteboard = privatePasteboard()
    defer { pasteboard.releaseGlobally() }
    pasteboard.clearContents()
    pasteboard.writeObjects([file as NSURL])
    pasteboard.setData(try pngData(), forType: .png)
    let clipboard = ClipboardManager(pasteboard: pasteboard, operationService: FileOperationService())

    #expect(clipboard.hasFiles())
    #expect(!clipboard.hasImage())
    #expect(clipboard.imagePNGData() == nil)
}

@MainActor
@Test func aWebAddressIsNotPastableContent() {
    let pasteboard = privatePasteboard()
    defer { pasteboard.releaseGlobally() }
    pasteboard.clearContents()
    pasteboard.writeObjects([URL(string: "https://example.com/image.png")! as NSURL])

    let clipboard = ClipboardManager(pasteboard: pasteboard, operationService: FileOperationService())

    #expect(!clipboard.hasFiles())
    #expect(!clipboard.hasClipboardContent())
}

@Test func savingAPastedImageNeverReplacesAFile() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("PasteSave-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let existing = root.appendingPathComponent("Pasted Image.png")
    try Data("keep".utf8).write(to: existing)
    let png = try pngData()

    let report = await FileOperationService().createImageFile(in: root, named: "Pasted Image.png", data: png)

    #expect(report.allSucceeded)
    let saved = try #require(report.succeeded.first?.destination)
    #expect(saved.lastPathComponent == "Pasted Image (2).png")
    #expect(try Data(contentsOf: saved) == png)
    #expect(try Data(contentsOf: existing) == Data("keep".utf8))
}

@MainActor
@Test func pastingAnImageSavesItAndOpensItsNameForEditing() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("PasteFlow-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let pasteboard = privatePasteboard()
    defer { pasteboard.releaseGlobally() }
    pasteboard.clearContents()
    pasteboard.setData(try pngData(), forType: .png)
    let clipboard = ClipboardManager(pasteboard: pasteboard, operationService: FileOperationService())
    let coordinator = FileOperationCoordinator(service: FileOperationService(), clipboard: clipboard)
    let model = FileExplorerViewModel(initialPath: root)

    model.paste(clipboard: clipboard, operations: coordinator)

    let deadline = Date().addingTimeInterval(3)
    while model.renamingItem == nil && Date() < deadline {
        try await Task.sleep(nanoseconds: 20_000_000)
    }
    let renaming = try #require(model.items.first { $0.id == model.renamingItem })
    #expect(renaming.name == "Pasted Image.png")
    #expect(model.renameText == "Pasted Image.png")
    #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("Pasted Image.png").path))
}
