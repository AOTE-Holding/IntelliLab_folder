import Testing
import Foundation
import ImageIO
import UniformTypeIdentifiers
@testable import FolderApp

private let screen = NSSize(width: 1_920, height: 1_080)

@Test func foldersZipFilesAndDocumentsShareOnePreviewSize() {
    let size = QuickLookManager.previewContentSize(imageSize: nil, availableSize: screen)
    #expect(size == QuickLookManager.uniformPreviewContentSize)
}

@Test func anImageThatFitsOpensAtItsOwnSize() {
    let size = QuickLookManager.previewContentSize(
        imageSize: NSSize(width: 600, height: 400),
        availableSize: screen
    )
    let chrome = QuickLookManager.imagePreviewChrome
    #expect(size == NSSize(width: 600 + chrome.width, height: 400 + chrome.height))
}

@Test func aLargeImageShrinksToTheScreenAndKeepsItsProportions() {
    let size = QuickLookManager.previewContentSize(
        imageSize: NSSize(width: 4_000, height: 2_000),
        availableSize: screen
    )
    let chrome = QuickLookManager.imagePreviewChrome
    #expect(size.width <= screen.width * 0.9)
    #expect(size.height <= screen.height * 0.9)
    #expect(abs((size.width - chrome.width) / (size.height - chrome.height) - 2) < 0.01)
}

@Test func aTinyImageGetsAReadableMinimum() {
    let size = QuickLookManager.previewContentSize(
        imageSize: NSSize(width: 16, height: 16),
        availableSize: screen
    )
    #expect(size == QuickLookManager.smallestImagePreviewContentSize)
}

@Test func anImageIsMeasuredInPixelsLikeQuickLookShowsIt() throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("PreviewSize-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let url = directory.appendingPathComponent("shot.png")
    try writePNG(to: url, pixelWidth: 800, pixelHeight: 600, dpi: 144)
    #expect(QuickLookManager.imagePixelSize(at: url) == NSSize(width: 800, height: 600))

    let zip = directory.appendingPathComponent("archive.zip")
    try Data("PK".utf8).write(to: zip)
    #expect(QuickLookManager.imagePixelSize(at: zip) == nil)
}

private func writePNG(to url: URL, pixelWidth: Int, pixelHeight: Int, dpi: Double) throws {
    let context = try #require(CGContext(
        data: nil,
        width: pixelWidth,
        height: pixelHeight,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    let image = try #require(context.makeImage())
    let destination = try #require(CGImageDestinationCreateWithURL(
        url as CFURL, UTType.png.identifier as CFString, 1, nil
    ))
    let properties = [kCGImagePropertyDPIWidth: dpi, kCGImagePropertyDPIHeight: dpi] as CFDictionary
    CGImageDestinationAddImage(destination, image, properties)
    #expect(CGImageDestinationFinalize(destination))
}
