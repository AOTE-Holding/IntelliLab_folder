//
//  FileSystemService.swift
//  Folder
//
//  Service for interacting with the file system
//

import Foundation

final class FileSystemService: @unchecked Sendable {
    static let shared = FileSystemService()

    private let fileManager = FileManager.default

    private init() {}

    // MARK: - Directory Reading

    /// Read contents of a directory and return FileSystemItems
    func contentsOfDirectory(
        at url: URL,
        showHidden: Bool = false,
        ignoreDSStoreFiles: Bool = true
    ) throws -> [FileSystemItem] {
        var items: [FileSystemItem] = []

        let contents = try fileManager.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: [
                .isDirectoryKey,
                .isSymbolicLinkKey,
                .fileSizeKey,
                .contentModificationDateKey,
                .isHiddenKey,
                // Vorgeladen, damit der Farb-Tag jeder Datei aus demselben
                // Durchgang kommt statt aus einem zweiten Zugriff pro Kachel.
                .labelNumberKey,
                // Pakete werden beim Suchen nicht betreten — siehe FileSystemItem.
                .isPackageKey
            ],
            options: []
        )

        for itemURL in contents {
            if ignoreDSStoreFiles, itemURL.lastPathComponent == ".DS_Store" {
                continue
            }
            // Skip hidden files if not showing them
            if !showHidden {
                let resourceValues = try itemURL.resourceValues(forKeys: [.isHiddenKey])
                if resourceValues.isHidden == true || itemURL.lastPathComponent.hasPrefix(".") {
                    continue
                }
            }

            items.append(try FileSystemItem(from: itemURL))
        }

        return items.sorted()
    }

    // MARK: - Navigation Helpers

    /// Check if a path exists and is accessible
    func pathExists(_ url: URL) -> Bool {
        return fileManager.fileExists(atPath: url.path)
    }

    /// Get parent directory of a URL
    func parentDirectory(of url: URL) -> URL? {
        let parent = url.deletingLastPathComponent()
        return parent.path != url.path ? parent : nil
    }

    /// Get home directory
    func homeDirectory() -> URL {
        return fileManager.homeDirectoryForCurrentUser
    }

    // MARK: - Path Validation

    /// Validate and resolve a path string to URL
    func resolveURL(from pathString: String) -> URL? {
        // Expand tilde
        let expandedPath = NSString(string: pathString).expandingTildeInPath

        // Create URL
        let url = URL(fileURLWithPath: expandedPath)

        // Check if exists
        guard pathExists(url) else {
            return nil
        }

        return url
    }

    // MARK: - Folder Size Calculation

    /// Everything inside a folder, counted the way Finder's Get Info does:
    /// hidden files and package contents included, symbolic links counted
    /// but not followed. Unreadable entries are skipped rather than failing
    /// the whole measurement. Cancelling the calling task stops the walk.
    static func measureFolder(at url: URL) throws -> FolderSizeSummary {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .totalFileAllocatedSizeKey]
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: keys,
            options: [],
            errorHandler: { _, _ in true }
        ) else {
            throw CocoaError(.fileReadUnknown)
        }

        var logicalBytes: Int64 = 0
        var allocatedBytes: Int64 = 0
        var itemCount = 0
        for case let itemURL as URL in enumerator {
            if Task.isCancelled { throw CancellationError() }
            itemCount += 1
            guard let values = try? itemURL.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true else { continue }
            logicalBytes += Int64(values.fileSize ?? 0)
            allocatedBytes += Int64(values.totalFileAllocatedSize ?? 0)
        }
        return FolderSizeSummary(logicalBytes: logicalBytes, allocatedBytes: allocatedBytes, itemCount: itemCount)
    }

    /// Calculate total size of a folder recursively
    func calculateFolderSize(at url: URL) async throws -> Int64 {
        try await Task.detached(priority: .utility) { [self] in
            try calculateFolderSizeSynchronously(at: url)
        }.value
    }

    private func calculateFolderSizeSynchronously(at url: URL) throws -> Int64 {
        var totalSize: Int64 = 0

        // Get directory enumerator
        guard let enumerator = fileManager.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }

        for case let fileURL as URL in enumerator {
            // Check for cancellation
            if Task.isCancelled {
                throw CancellationError()
            }

            let resourceValues = try fileURL.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey])

            // Only add file sizes (not directories themselves)
            if resourceValues.isDirectory == false {
                totalSize += Int64(resourceValues.fileSize ?? 0)
            }
        }

        return totalSize
    }

}

struct FolderSizeSummary: Sendable, Equatable {
    let logicalBytes: Int64
    let allocatedBytes: Int64
    let itemCount: Int
}
