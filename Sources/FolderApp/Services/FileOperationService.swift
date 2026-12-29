import Foundation
import ImageIO
import Darwin
import ZIPFoundation

enum FileOperationKind: String, Codable, Sendable, Equatable {
    case createFolder
    case createFile
    case copy
    case move
    case trash
    case deletePermanently
    case rename
    case duplicate
    case compress
    case extract
    case rotate
}

enum FileConflictResolution: String, CaseIterable, Codable, Sendable, Equatable {
    case replace
    case keepBoth
    case skip
    case cancel
}

enum FileOperationOutcome: String, Codable, Sendable, Equatable {
    case succeeded
    case skipped
    case failed
    case cancelled
}

struct FileOperationPreview: Sendable {
    let kind: FileOperationKind
    let sources: [URL]
    let destinationDirectory: URL?
    let conflicts: [URL]
    let isDestructive: Bool

    var itemCount: Int { sources.count }
}

struct FileOperationProgress: Sendable {
    let completed: Int
    let total: Int
    let currentItem: URL?
    /// Set by operations that know how much data they handle, such as
    /// compression. One 7 GB video then counts for what it is, instead of
    /// as one item among thousands of small files.
    var completedBytes: Int64 = 0
    var totalBytes: Int64 = 0

    var measuresBytes: Bool { totalBytes > 0 }

    /// Progress in the unit the operation measures: bytes when known,
    /// otherwise items.
    var completedUnits: Double { measuresBytes ? Double(completedBytes) : Double(completed) }

    var fractionCompleted: Double {
        if measuresBytes { return min(1, Double(completedBytes) / Double(totalBytes)) }
        guard total > 0 else { return 1 }
        return Double(completed) / Double(total)
    }
}

struct FileOperationItemResult: Identifiable, Sendable {
    let id = UUID()
    let source: URL
    let destination: URL?
    let outcome: FileOperationOutcome
    let message: String?
    let replacedItemInTrash: URL?
}

struct FileOperationReport: Sendable {
    let kind: FileOperationKind
    let results: [FileOperationItemResult]

    var succeeded: [FileOperationItemResult] { results.filter { $0.outcome == .succeeded } }
    var failed: [FileOperationItemResult] { results.filter { $0.outcome == .failed } }
    var skipped: [FileOperationItemResult] { results.filter { $0.outcome == .skipped } }
    var cancelled: [FileOperationItemResult] { results.filter { $0.outcome == .cancelled } }
    var wasCancelled: Bool { !cancelled.isEmpty }
    var allSucceeded: Bool { !results.isEmpty && succeeded.count == results.count }
}

struct FileRelocation: Sendable {
    let source: URL
    let destination: URL
}

/// A prepared transfer can run independently from every other selected item.
/// Planning happens inside `FileOperationService` first so conflict decisions
/// remain deterministic, while the actual disk I/O can proceed in parallel.
private struct PreparedTransfer: Sendable {
    let index: Int
    let source: URL
    let destination: URL
    let kind: FileOperationKind
    let replacesExistingItem: Bool
}

private struct ArchiveEntry: Sendable {
    let fileURL: URL
    let path: String
    /// Size of a regular file; folders and links count as zero.
    let byteCount: Int64
}

enum FileOperationError: LocalizedError, Sendable {
    case noItems
    case destinationRequired
    case invalidName
    case unsupportedImageFormat(String)
    case unableToDecodeImage
    case unableToEncodeImage
    case unableToValidateOutput
    case unableToPreserveImageMetadata
    case compressionFailed(String)
    case unsupportedArchive(String)
    case extractionFailed(String)

    var errorDescription: String? {
        switch self {
        case .noItems: return "No files were selected."
        case .destinationRequired: return "This operation needs a destination folder."
        case .invalidName: return "The new name is empty or contains a path separator."
        case .unsupportedImageFormat(let ext):
            return "Rotation is not supported for .\(ext) files. A potentially destructive conversion was not attempted."
        case .unableToDecodeImage: return "The image could not be decoded."
        case .unableToEncodeImage: return "The rotated image could not be encoded."
        case .unableToValidateOutput: return "The temporary output failed validation; the original was not changed."
        case .unableToPreserveImageMetadata: return "The image metadata could not be preserved exactly; no rotated copy was created."
        case .compressionFailed(let reason): return "The archive could not be created: \(reason)"
        case .unsupportedArchive(let ext):
            return "Only ZIP archives can be unzipped; .\(ext) is not supported."
        case .extractionFailed(let reason): return "The archive could not be unzipped: \(reason)"
        }
    }
}

/// The only component allowed to mutate user files. It is an actor so file I/O
/// never inherits MainActor isolation from SwiftUI view models.
actor FileOperationService {
    static let shared = FileOperationService()

    typealias ProgressHandler = @Sendable (FileOperationProgress) async -> Void

    private let fileManager: FileManager

    init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
    }

    func previewTransfer(
        _ sources: [URL],
        to destinationDirectory: URL,
        kind: FileOperationKind
    ) -> FileOperationPreview {
        let conflicts = sources.filter {
            fileManager.fileExists(atPath: destinationDirectory.appendingPathComponent($0.lastPathComponent).path)
        }
        return FileOperationPreview(
            kind: kind,
            sources: sources,
            destinationDirectory: destinationDirectory,
            conflicts: conflicts,
            isDestructive: kind == .move
        )
    }

    func recommendedDropOperation(from source: URL, to destinationDirectory: URL) -> FileOperationKind {
        let sourceVolume = try? source.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier
        let destinationVolume = try? destinationDirectory.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier
        guard let sourceVolume, let destinationVolume else { return .copy }
        return String(describing: sourceVolume) == String(describing: destinationVolume) ? .move : .copy
    }

    func transfer(
        _ sources: [URL],
        to destinationDirectory: URL,
        kind: FileOperationKind,
        conflictResolution: FileConflictResolution,
        progress: ProgressHandler? = nil
    ) async -> FileOperationReport {
        precondition(kind == .copy || kind == .move)
        guard !sources.isEmpty else { return FileOperationReport(kind: kind, results: []) }

        var prepared: [PreparedTransfer] = []
        var orderedResults = Array<FileOperationItemResult?>(repeating: nil, count: sources.count)
        var reservedDestinations = Set<String>()

        for (index, source) in sources.enumerated() {
            if Task.isCancelled || conflictResolution == .cancel {
                for remaining in index..<sources.count {
                    orderedResults[remaining] = result(source: sources[remaining], outcome: .cancelled, message: "Operation cancelled.")
                }
                break
            }

            var destination = destinationDirectory.appendingPathComponent(source.lastPathComponent)
            if source.standardizedFileURL == destination.standardizedFileURL {
                guard kind == .copy else {
                    orderedResults[index] = result(source: source, destination: destination, outcome: .skipped, message: "The item is already in this folder.")
                    continue
                }
                destination = uniqueURL(for: destination, reserving: reservedDestinations)
            }

            let destinationIsTaken = fileManager.fileExists(atPath: destination.path)
                || reservedDestinations.contains(destination.standardizedFileURL.path)
            if destinationIsTaken {
                switch conflictResolution {
                case .keepBoth:
                    destination = uniqueURL(for: destination, reserving: reservedDestinations)
                case .skip:
                    orderedResults[index] = result(source: source, destination: destination, outcome: .skipped, message: "An item with this name already exists.")
                    continue
                case .cancel:
                    orderedResults[index] = result(source: source, destination: destination, outcome: .cancelled, message: "Operation cancelled.")
                    continue
                case .replace:
                    break
                }
            }

            reservedDestinations.insert(destination.standardizedFileURL.path)
            prepared.append(PreparedTransfer(
                index: index,
                source: source,
                destination: destination,
                kind: kind,
                replacesExistingItem: destinationIsTaken && conflictResolution == .replace
            ))
        }

        var completed = orderedResults.compactMap { $0 }.count
        await progress?(FileOperationProgress(completed: completed, total: sources.count, currentItem: prepared.first?.source))

        await withTaskGroup(of: (Int, FileOperationItemResult).self) { group in
            for transfer in prepared {
                group.addTask {
                    (transfer.index, Self.performPreparedTransfer(transfer))
                }
            }

            for await (index, itemResult) in group {
                orderedResults[index] = itemResult
                completed += 1
                await progress?(FileOperationProgress(
                    completed: completed,
                    total: sources.count,
                    currentItem: completed == sources.count ? nil : itemResult.source
                ))
            }
        }

        let results = orderedResults.enumerated().map { index, itemResult in
            itemResult ?? result(source: sources[index], outcome: .cancelled, message: "Operation cancelled.")
        }
        return FileOperationReport(kind: kind, results: results)
    }

    func moveToTrash(
        _ sources: [URL],
        progress: ProgressHandler? = nil
    ) async -> FileOperationReport {
        let results = await performParallel(sources, progress: progress) { _, source in
            Self.trashItem(source)
        }
        return FileOperationReport(kind: .trash, results: results)
    }

    func deletePermanently(
        _ sources: [URL],
        progress: ProgressHandler? = nil
    ) async -> FileOperationReport {
        let results = await performParallel(sources, progress: progress) { _, source in
            Self.deleteItem(source)
        }
        return FileOperationReport(kind: .deletePermanently, results: results)
    }

    func relocateExactly(_ items: [FileRelocation], kind: FileOperationKind) async -> FileOperationReport {
        precondition(kind == .copy || kind == .move)
        var results: [FileOperationItemResult] = []
        for item in items {
            if Task.isCancelled {
                results.append(result(source: item.source, destination: item.destination, outcome: .cancelled, message: "Operation cancelled."))
                continue
            }
            guard !fileManager.fileExists(atPath: item.destination.path) else {
                results.append(result(source: item.source, destination: item.destination, outcome: .failed, message: "The original location is occupied."))
                continue
            }
            do {
                if kind == .move {
                    try fileManager.moveItem(at: item.source, to: item.destination)
                } else {
                    try fileManager.copyItem(at: item.source, to: item.destination)
                }
                results.append(result(source: item.source, destination: item.destination, outcome: .succeeded))
            } catch {
                results.append(result(source: item.source, destination: item.destination, outcome: .failed, message: error.localizedDescription))
            }
        }
        return FileOperationReport(kind: kind, results: results)
    }

    func rename(_ source: URL, to newName: String) async -> FileOperationReport {
        let cleanName = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty, !cleanName.contains("/") else {
            return FileOperationReport(kind: .rename, results: [result(source: source, outcome: .failed, message: FileOperationError.invalidName.localizedDescription)])
        }
        let destination = source.deletingLastPathComponent().appendingPathComponent(cleanName)
        guard !fileManager.fileExists(atPath: destination.path) else {
            return FileOperationReport(kind: .rename, results: [result(source: source, destination: destination, outcome: .failed, message: "An item with this name already exists.")])
        }
        do {
            try fileManager.moveItem(at: source, to: destination)
            return FileOperationReport(kind: .rename, results: [result(source: source, destination: destination, outcome: .succeeded)])
        } catch {
            return FileOperationReport(kind: .rename, results: [result(source: source, destination: destination, outcome: .failed, message: error.localizedDescription)])
        }
    }

    func createFolder(in parent: URL, named requestedName: String) async -> FileOperationReport {
        let cleanName = requestedName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty, !cleanName.contains("/") else {
            return FileOperationReport(kind: .createFolder, results: [result(source: parent, outcome: .failed, message: FileOperationError.invalidName.localizedDescription)])
        }
        var destination = parent.appendingPathComponent(cleanName, isDirectory: true)
        if fileManager.fileExists(atPath: destination.path) {
            var counter = 2
            repeat {
                destination = parent.appendingPathComponent("\(cleanName) (\(counter))", isDirectory: true)
                counter += 1
            } while fileManager.fileExists(atPath: destination.path)
        }
        do {
            try fileManager.createDirectory(at: destination, withIntermediateDirectories: false)
            return FileOperationReport(kind: .createFolder, results: [result(source: parent, destination: destination, outcome: .succeeded)])
        } catch {
            return FileOperationReport(kind: .createFolder, results: [result(source: parent, destination: destination, outcome: .failed, message: error.localizedDescription)])
        }
    }

    nonisolated static func isValidNewFileName(_ requestedName: String) -> Bool {
        let name = requestedName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.contains("/"), !name.contains("\0"),
              let dot = name.lastIndex(of: ".") else { return false }
        return dot != name.startIndex && name.index(after: dot) != name.endIndex
    }

    func createFile(in parent: URL, named requestedName: String) async -> FileOperationReport {
        let name = requestedName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidNewFileName(name) else {
            return FileOperationReport(kind: .createFile, results: [
                result(source: parent, outcome: .failed, message: "Enter a filename with an extension, such as notes.md.")
            ])
        }

        let destination = parent.appendingPathComponent(name, isDirectory: false)
        do {
            try Data().write(to: destination, options: .withoutOverwriting)
            return FileOperationReport(kind: .createFile, results: [
                result(source: parent, destination: destination, outcome: .succeeded)
            ])
        } catch {
            return FileOperationReport(kind: .createFile, results: [
                result(source: parent, destination: destination, outcome: .failed, message: error.localizedDescription)
            ])
        }
    }

    func duplicate(_ sources: [URL], progress: ProgressHandler? = nil) async -> FileOperationReport {
        var reservedDestinations = Set<String>()
        let destinations = sources.map { source -> URL in
            let destination = uniqueDuplicateURL(for: source, reserving: reservedDestinations)
            reservedDestinations.insert(destination.standardizedFileURL.path)
            return destination
        }
        let results = await performParallel(sources, progress: progress) { index, source in
            Self.duplicateItem(source, to: destinations[index])
        }
        return FileOperationReport(kind: .duplicate, results: results)
    }

    func compress(
        _ sources: [URL],
        progress: ProgressHandler? = nil
    ) async -> FileOperationReport {
        guard let first = sources.first else {
            return FileOperationReport(kind: .compress, results: [])
        }

        let directory = first.deletingLastPathComponent()
        let baseName = sources.count == 1 ? first.deletingPathExtension().lastPathComponent : "Archive"
        let destination = uniqueURL(for: directory.appendingPathComponent("\(baseName).zip"))
        let temporaryURL = directory.appendingPathComponent(".folder-archive-\(UUID().uuidString).zip")

        do {
            let entries = try archiveEntries(for: sources)
            try Task.checkCancellation()
            let archive = try Archive(url: temporaryURL, accessMode: .create)
            let totalBytes = Self.totalBytes(of: entries)
            var doneBytes: Int64 = 0
            for (index, entry) in entries.enumerated() {
                try Task.checkCancellation()
                let report = FileOperationProgress(
                    completed: index,
                    total: entries.count,
                    currentItem: entry.fileURL,
                    completedBytes: doneBytes,
                    totalBytes: totalBytes
                )
                await progress?(report)
                let entryProgress = Progress(totalUnitCount: 1)
                // A large video takes minutes on its own. Report how far into
                // the file the archive is, so the bar and time estimate move.
                let reporter = entry.byteCount >= Self.byteProgressThreshold
                    ? Self.reportBytes(of: entryProgress, after: report, progress: progress)
                    : nil
                do {
                    try await withTaskCancellationHandler {
                        try archive.addEntry(
                            with: entry.path,
                            fileURL: entry.fileURL,
                            compressionMethod: .deflate,
                            progress: entryProgress
                        )
                    } onCancel: {
                        entryProgress.cancel()
                    }
                } catch {
                    reporter?.cancel()
                    await reporter?.value
                    throw error
                }
                reporter?.cancel()
                await reporter?.value
                doneBytes += entry.byteCount
            }
            try Self.validateArchive(at: temporaryURL, expectedPaths: Set(entries.map(\.path)))
            try Task.checkCancellation()
            try fileManager.moveItem(at: temporaryURL, to: destination)
            await progress?(FileOperationProgress(
                completed: entries.count,
                total: entries.count,
                currentItem: nil,
                completedBytes: totalBytes,
                totalBytes: totalBytes
            ))
            return FileOperationReport(kind: .compress, results: sources.map {
                result(source: $0, destination: destination, outcome: .succeeded)
            })
        } catch {
            try? fileManager.removeItem(at: temporaryURL)
            let cancelled = error is CancellationError || Task.isCancelled
            return FileOperationReport(kind: .compress, results: sources.map {
                result(source: $0, destination: destination, outcome: cancelled ? .cancelled : .failed, message: cancelled ? "Operation cancelled." : error.localizedDescription)
            })
        }
    }

    /// Saves image data from the clipboard as a new file in `parent`. An
    /// existing file is never replaced: a taken name gets a counter, like
    /// every other new item Folder creates.
    func createImageFile(in parent: URL, named requestedName: String, data: Data) async -> FileOperationReport {
        let destination = uniqueURL(for: parent.appendingPathComponent(requestedName, isDirectory: false))
        do {
            try data.write(to: destination, options: .withoutOverwriting)
            return FileOperationReport(kind: .createFile, results: [
                result(source: parent, destination: destination, outcome: .succeeded)
            ])
        } catch {
            return FileOperationReport(kind: .createFile, results: [
                result(source: parent, destination: destination, outcome: .failed, message: error.localizedDescription)
            ])
        }
    }

    nonisolated static let extractableExtensions: Set<String> = ["zip"]

    /// Unzips each archive next to itself, the way Finder does: an archive
    /// with a single top-level item puts that item beside the archive, an
    /// archive with several items gets a folder named after it. A taken name
    /// gets a counter; nothing existing is replaced.
    ///
    /// Each archive is unpacked into a hidden folder first and only moved into
    /// place when it is complete, so a failed or cancelled run leaves nothing
    /// half-unpacked behind. The unpacking itself is done by `ditto`, the same
    /// system tool Finder uses: it restores macOS metadata stored in
    /// `__MACOSX` and refuses entries that would land outside the target.
    func extract(
        _ archives: [URL],
        progress: ProgressHandler? = nil
    ) async -> FileOperationReport {
        var results: [FileOperationItemResult] = []
        // One archive usually holds everything, so counting archives would
        // leave the bar at 0% until the end. Count unpacked bytes instead.
        let archiveBytes = archives.map(Self.unpackedByteCount(of:))
        let totalBytes = archiveBytes.reduce(0, +)
        var doneBytes: Int64 = 0
        await progress?(FileOperationProgress(
            completed: 0, total: archives.count, currentItem: archives.first, totalBytes: totalBytes
        ))

        for (index, archive) in archives.enumerated() {
            if Task.isCancelled {
                results.append(contentsOf: archives[index...].map {
                    result(source: $0, outcome: .cancelled, message: "Operation cancelled.")
                })
                break
            }
            let report = FileOperationProgress(
                completed: index,
                total: archives.count,
                currentItem: archive,
                completedBytes: doneBytes,
                totalBytes: totalBytes
            )
            do {
                let destination = try await extractArchive(
                    archive,
                    expectedBytes: archiveBytes[index],
                    after: report,
                    progress: progress
                )
                results.append(result(source: archive, destination: destination, outcome: .succeeded))
            } catch {
                let cancelled = error is CancellationError || Task.isCancelled
                results.append(result(
                    source: archive,
                    outcome: cancelled ? .cancelled : .failed,
                    message: cancelled ? "Operation cancelled." : error.localizedDescription
                ))
            }
            doneBytes += archiveBytes[index]
            await progress?(FileOperationProgress(
                completed: results.count,
                total: archives.count,
                currentItem: archives.indices.contains(index + 1) ? archives[index + 1] : nil,
                completedBytes: doneBytes,
                totalBytes: totalBytes
            ))
        }
        return FileOperationReport(kind: .extract, results: results)
    }

    /// The size of all files in an archive once unpacked, read from its
    /// table of contents. macOS metadata in `__MACOSX` is not unpacked as
    /// files, so it does not count. 0 when the archive cannot be read; the
    /// progress then falls back to counting archives.
    nonisolated static func unpackedByteCount(of archive: URL) -> Int64 {
        let zip: Archive
        do { zip = try Archive(url: archive, accessMode: .read) } catch { return 0 }
        var bytes: Int64 = 0
        for entry in zip where entry.type == .file && !entry.path.hasPrefix("__MACOSX/") {
            bytes += Int64(clamping: entry.uncompressedSize)
        }
        return bytes
    }

    /// Bytes already written into `folder`. Counts files that are still
    /// being written with their current length.
    nonisolated static func writtenByteCount(in folder: URL) -> Int64 {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
        guard let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys) else {
            return 0
        }
        var bytes: Int64 = 0
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            bytes += Int64(values.fileSize ?? 0)
        }
        return bytes
    }

    /// Reports how much of the archive is unpacked while `ditto` runs, by
    /// measuring the hidden folder it writes into. Measuring a folder with
    /// many files takes time, so the pause between measurements grows with
    /// it and the measuring never competes with the unpacking.
    nonisolated private static func reportUnpackedBytes(
        in staging: URL,
        expectedBytes: Int64,
        after report: FileOperationProgress,
        progress: ProgressHandler?
    ) -> Task<Void, Never>? {
        guard let progress, expectedBytes > 0 else { return nil }
        return Task.detached {
            var pause = Duration.milliseconds(500)
            while !Task.isCancelled {
                try? await Task.sleep(for: pause)
                guard !Task.isCancelled else { return }
                let started = ContinuousClock.now
                let written = min(expectedBytes, writtenByteCount(in: staging))
                pause = max(.milliseconds(500), (ContinuousClock.now - started) * 4)
                guard !Task.isCancelled else { return }
                await progress(FileOperationProgress(
                    completed: report.completed,
                    total: report.total,
                    currentItem: report.currentItem,
                    completedBytes: report.completedBytes + written,
                    totalBytes: report.totalBytes
                ))
            }
        }
    }

    private func extractArchive(
        _ archive: URL,
        expectedBytes: Int64,
        after report: FileOperationProgress,
        progress: ProgressHandler?
    ) async throws -> URL {
        let ext = archive.pathExtension.lowercased()
        guard Self.extractableExtensions.contains(ext) else {
            throw FileOperationError.unsupportedArchive(ext.isEmpty ? "unknown" : ext)
        }

        let directory = archive.deletingLastPathComponent()
        let staging = directory.appendingPathComponent(".folder-extract-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: staging, withIntermediateDirectories: false)
        // After a successful move the staging folder no longer exists and
        // this removal does nothing.
        defer { try? fileManager.removeItem(at: staging) }

        let reporter = Self.reportUnpackedBytes(
            in: staging, expectedBytes: expectedBytes, after: report, progress: progress
        )
        do {
            try await DittoProcess.run(["-x", "-k", "--sequesterRsrc", archive.path, staging.path])
        } catch {
            reporter?.cancel()
            await reporter?.value
            throw error
        }
        reporter?.cancel()
        await reporter?.value
        try Task.checkCancellation()

        let topLevel = try fileManager.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil)
        if topLevel.count == 1, let onlyItem = topLevel.first {
            let destination = uniqueURL(for: directory.appendingPathComponent(onlyItem.lastPathComponent))
            try fileManager.moveItem(at: onlyItem, to: destination)
            return destination
        }

        let folderName = archive.deletingPathExtension().lastPathComponent
        let destination = uniqueURL(for: directory.appendingPathComponent(folderName, isDirectory: true))
        try fileManager.moveItem(at: staging, to: destination)
        return destination
    }

    /// Rotate each eligible image independently. A failed image leaves the
    /// other selected files available for processing.
    func rotate(
        _ sources: [URL],
        quarterTurns: Int,
        progress: ProgressHandler? = nil
    ) async -> FileOperationReport {
        var results: [FileOperationItemResult] = []
        results.reserveCapacity(sources.count)
        await progress?(FileOperationProgress(completed: 0, total: sources.count, currentItem: sources.first))

        for (index, source) in sources.enumerated() {
            if Task.isCancelled {
                results.append(contentsOf: sources[index...].map {
                    result(source: $0, outcome: .cancelled, message: "Operation cancelled.")
                })
                break
            }

            if !SafeImageRotator.supportedExtensions.contains(source.pathExtension.lowercased()) {
                results.append(result(
                    source: source,
                    outcome: .skipped,
                    message: "This file type cannot be rotated without changing its format."
                ))
            } else {
                do {
                    let destination = try SafeImageRotator.rotateInPlace(
                        at: source,
                        quarterTurns: quarterTurns,
                        fileManager: fileManager
                    )
                    results.append(result(source: source, destination: destination, outcome: .succeeded))
                } catch {
                    results.append(result(source: source, outcome: .failed, message: error.localizedDescription))
                }
            }
            await progress?(FileOperationProgress(
                completed: results.count,
                total: sources.count,
                currentItem: sources.indices.contains(index + 1) ? sources[index + 1] : nil
            ))
        }
        return FileOperationReport(kind: .rotate, results: results)
    }

    private func uniqueURL(for url: URL) -> URL {
        guard fileManager.fileExists(atPath: url.path) else { return url }
        let directory = url.deletingLastPathComponent()
        let stem = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        var counter = 2
        while true {
            let name = ext.isEmpty ? "\(stem) (\(counter))" : "\(stem) (\(counter)).\(ext)"
            let candidate = directory.appendingPathComponent(name)
            if !fileManager.fileExists(atPath: candidate.path) { return candidate }
            counter += 1
        }
    }

    private func uniqueURL(for url: URL, reserving reservedPaths: Set<String>) -> URL {
        guard fileManager.fileExists(atPath: url.path) || reservedPaths.contains(url.standardizedFileURL.path) else {
            return url
        }
        let directory = url.deletingLastPathComponent()
        let stem = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        var counter = 2
        while true {
            let name = ext.isEmpty ? "\(stem) (\(counter))" : "\(stem) (\(counter)).\(ext)"
            let candidate = directory.appendingPathComponent(name)
            if !fileManager.fileExists(atPath: candidate.path), !reservedPaths.contains(candidate.standardizedFileURL.path) {
                return candidate
            }
            counter += 1
        }
    }

    nonisolated private static func performPreparedTransfer(_ transfer: PreparedTransfer) -> FileOperationItemResult {
        guard !Task.isCancelled else {
            return FileOperationItemResult(
                source: transfer.source,
                destination: transfer.destination,
                outcome: .cancelled,
                message: "Operation cancelled.",
                replacedItemInTrash: nil
            )
        }

        let manager = FileManager.default
        var replacedTrashURL: URL?
        if transfer.replacesExistingItem {
            do {
                var trashURL: NSURL?
                try manager.trashItem(at: transfer.destination, resultingItemURL: &trashURL)
                replacedTrashURL = trashURL as URL?
            } catch {
                return FileOperationItemResult(
                    source: transfer.source,
                    destination: transfer.destination,
                    outcome: .failed,
                    message: "Could not preserve the existing item: \(error.localizedDescription)",
                    replacedItemInTrash: nil
                )
            }
        }

        do {
            if transfer.kind == .move {
                try manager.moveItem(at: transfer.source, to: transfer.destination)
            } else {
                try manager.copyItem(at: transfer.source, to: transfer.destination)
            }
            return FileOperationItemResult(
                source: transfer.source,
                destination: transfer.destination,
                outcome: .succeeded,
                message: nil,
                replacedItemInTrash: replacedTrashURL
            )
        } catch {
            let originalError = error
            if let replacedTrashURL {
                do {
                    try manager.moveItem(at: replacedTrashURL, to: transfer.destination)
                } catch {
                    return FileOperationItemResult(
                        source: transfer.source,
                        destination: transfer.destination,
                        outcome: .failed,
                        message: "\(originalError.localizedDescription) The replaced item also could not be restored: \(error.localizedDescription)",
                        replacedItemInTrash: nil
                    )
                }
            }
            return FileOperationItemResult(
                source: transfer.source,
                destination: transfer.destination,
                outcome: .failed,
                message: originalError.localizedDescription,
                replacedItemInTrash: nil
            )
        }
    }

    private func performParallel(
        _ sources: [URL],
        progress: ProgressHandler?,
        operation: @Sendable @escaping (Int, URL) -> FileOperationItemResult
    ) async -> [FileOperationItemResult] {
        guard !sources.isEmpty else { return [] }
        await progress?(FileOperationProgress(completed: 0, total: sources.count, currentItem: sources.first))

        var orderedResults = Array<FileOperationItemResult?>(repeating: nil, count: sources.count)
        var completed = 0
        await withTaskGroup(of: (Int, FileOperationItemResult).self) { group in
            for (index, source) in sources.enumerated() {
                group.addTask {
                    guard !Task.isCancelled else {
                        return (index, FileOperationItemResult(
                            source: source,
                            destination: nil,
                            outcome: .cancelled,
                            message: "Operation cancelled.",
                            replacedItemInTrash: nil
                        ))
                    }
                    return (index, operation(index, source))
                }
            }

            for await (index, itemResult) in group {
                orderedResults[index] = itemResult
                completed += 1
                await progress?(FileOperationProgress(
                    completed: completed,
                    total: sources.count,
                    currentItem: completed == sources.count ? nil : itemResult.source
                ))
            }
        }
        return orderedResults.enumerated().map { index, result in
            result ?? self.result(source: sources[index], outcome: .cancelled, message: "Operation cancelled.")
        }
    }

    nonisolated private static func trashItem(_ source: URL) -> FileOperationItemResult {
        do {
            var trashURL: NSURL?
            try FileManager.default.trashItem(at: source, resultingItemURL: &trashURL)
            return FileOperationItemResult(source: source, destination: trashURL as URL?, outcome: .succeeded, message: nil, replacedItemInTrash: nil)
        } catch {
            return FileOperationItemResult(source: source, destination: nil, outcome: .failed, message: error.localizedDescription, replacedItemInTrash: nil)
        }
    }

    nonisolated private static func deleteItem(_ source: URL) -> FileOperationItemResult {
        do {
            try FileManager.default.removeItem(at: source)
            return FileOperationItemResult(source: source, destination: nil, outcome: .succeeded, message: nil, replacedItemInTrash: nil)
        } catch {
            return FileOperationItemResult(source: source, destination: nil, outcome: .failed, message: error.localizedDescription, replacedItemInTrash: nil)
        }
    }

    nonisolated private static func duplicateItem(_ source: URL, to destination: URL) -> FileOperationItemResult {
        do {
            try FileManager.default.copyItem(at: source, to: destination)
            return FileOperationItemResult(source: source, destination: destination, outcome: .succeeded, message: nil, replacedItemInTrash: nil)
        } catch {
            return FileOperationItemResult(source: source, destination: destination, outcome: .failed, message: error.localizedDescription, replacedItemInTrash: nil)
        }
    }

    private func uniqueDuplicateURL(for source: URL, reserving reservedPaths: Set<String> = []) -> URL {
        let directory = source.deletingLastPathComponent()
        let stem = source.deletingPathExtension().lastPathComponent
        let ext = source.pathExtension
        var counter = 1
        while true {
            let suffix = counter == 1 ? " copy" : " copy \(counter)"
            let name = ext.isEmpty ? "\(stem)\(suffix)" : "\(stem)\(suffix).\(ext)"
            let candidate = directory.appendingPathComponent(name)
            if !fileManager.fileExists(atPath: candidate.path), !reservedPaths.contains(candidate.standardizedFileURL.path) {
                return candidate
            }
            counter += 1
        }
    }

    /// Files from this size on report progress while they are being added.
    nonisolated static let byteProgressThreshold: Int64 = 8 * 1_024 * 1_024

    nonisolated private static func totalBytes(of entries: [ArchiveEntry]) -> Int64 {
        entries.reduce(Int64(0)) { $0 + $1.byteCount }
    }

    /// Reports the bytes of one file already in the archive, four times a
    /// second, until cancelled. The caller cancels and awaits it before the
    /// next file, so reports never arrive out of order.
    nonisolated private static func reportBytes(
        of entryProgress: Progress,
        after report: FileOperationProgress,
        progress: ProgressHandler?
    ) -> Task<Void, Never>? {
        guard let progress else { return nil }
        let box = SendableProgress(progress: entryProgress)
        return Task.detached {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
                let fileBytes = box.progress.totalUnitCount > 1 ? box.progress.completedUnitCount : 0
                await progress(FileOperationProgress(
                    completed: report.completed,
                    total: report.total,
                    currentItem: report.currentItem,
                    completedBytes: min(report.totalBytes, report.completedBytes + fileBytes),
                    totalBytes: report.totalBytes
                ))
            }
        }
    }

    private func archiveEntries(for sources: [URL]) throws -> [ArchiveEntry] {
        var entries: [ArchiveEntry] = []
        var usedRootNames: Set<String> = []

        for source in sources {
            try Task.checkCancellation()
            let rootName = uniqueArchiveRootName(for: source.lastPathComponent, usedNames: &usedRootNames)
            try appendArchiveEntries(from: source, path: rootName, to: &entries)
        }
        return entries
    }

    private func appendArchiveEntries(
        from fileURL: URL,
        path: String,
        to entries: inout [ArchiveEntry]
    ) throws {
        try Task.checkCancellation()
        let values = try fileURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey])
        let byteCount = values.isRegularFile == true ? Int64(values.fileSize ?? 0) : 0
        entries.append(ArchiveEntry(fileURL: fileURL, path: path, byteCount: byteCount))

        guard values.isDirectory == true, values.isSymbolicLink != true else { return }
        let children = try fileManager.contentsOfDirectory(
            at: fileURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey],
            options: []
        ).sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        for child in children {
            try appendArchiveEntries(
                from: child,
                path: "\(path)/\(child.lastPathComponent)",
                to: &entries
            )
        }
    }

    private func uniqueArchiveRootName(for requestedName: String, usedNames: inout Set<String>) -> String {
        guard usedNames.contains(requestedName) else {
            usedNames.insert(requestedName)
            return requestedName
        }

        let nameURL = URL(fileURLWithPath: requestedName)
        let stem = nameURL.deletingPathExtension().lastPathComponent
        let ext = nameURL.pathExtension
        var counter = 2
        while true {
            let candidate = ext.isEmpty ? "\(stem) (\(counter))" : "\(stem) (\(counter)).\(ext)"
            if !usedNames.contains(candidate) {
                usedNames.insert(candidate)
                return candidate
            }
            counter += 1
        }
    }

    nonisolated private static func validateArchive(at url: URL, expectedPaths: Set<String>) throws {
        let archive = try Archive(url: url, accessMode: .read)
        let actualPaths = Set(archive.map { $0.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) })
        let normalizedExpected = Set(expectedPaths.map {
            $0.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        })
        guard actualPaths == normalizedExpected else {
            throw FileOperationError.compressionFailed("The finished archive did not contain every selected item.")
        }
    }

    private func result(
        source: URL,
        destination: URL? = nil,
        outcome: FileOperationOutcome,
        message: String? = nil,
        replacedItemInTrash: URL? = nil
    ) -> FileOperationItemResult {
        FileOperationItemResult(
            source: source,
            destination: destination,
            outcome: outcome,
            message: message,
            replacedItemInTrash: replacedItemInTrash
        )
    }
}

/// Runs `/usr/bin/ditto` and reports its error output when it fails.
/// Cancelling the calling task stops the running process.
enum DittoProcess {
    /// `Process` is not `Sendable`; the cancellation handler only needs to
    /// stop it, which `Process` allows from any thread.
    private final class Handle: @unchecked Sendable {
        let process = Process()
    }

    static func run(_ arguments: [String]) async throws {
        let handle = Handle()
        let process = handle.process
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        // A file instead of a pipe: a full pipe would block ditto while
        // Folder waits for it to finish.
        let errorLog = FileManager.default.temporaryDirectory
            .appendingPathComponent("folder-ditto-\(UUID().uuidString).log")
        FileManager.default.createFile(atPath: errorLog.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: errorLog) }
        let errorHandle = try FileHandle(forWritingTo: errorLog)
        defer { try? errorHandle.close() }
        process.standardError = errorHandle

        let status: Int32 = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                process.terminationHandler = { finished in
                    continuation.resume(returning: finished.terminationStatus)
                }
                do {
                    try process.run()
                } catch {
                    process.terminationHandler = nil
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            if handle.process.isRunning { handle.process.terminate() }
        }

        try Task.checkCancellation()
        guard status == 0 else {
            let message = (try? String(contentsOf: errorLog, encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw FileOperationError.extractionFailed(message.isEmpty ? "ditto exited with status \(status)." : message)
        }
    }
}

enum SafeImageRotator {
    static let supportedExtensions: Set<String> = [
        "jpg", "jpeg", "png", "heic", "heif", "tif", "tiff", "svg",
        "bmp", "gif", "ico", "icns", "jp2", "j2k"
    ]

    static func rotateInPlace(at source: URL, quarterTurns: Int, fileManager: FileManager = .default) throws -> URL {
        let ext = source.pathExtension.lowercased()
        guard supportedExtensions.contains(ext) else {
            throw FileOperationError.unsupportedImageFormat(ext.isEmpty ? "unknown" : ext)
        }
        if ext == "svg" {
            return try SVGImageRotator.rotateInPlace(at: source, quarterTurns: quarterTurns, fileManager: fileManager)
        }
        if ReencodedImageRotator.supportedExtensions.contains(ext) {
            return try ReencodedImageRotator.rotateInPlace(at: source, quarterTurns: quarterTurns, fileManager: fileManager)
        }
        guard let input = CGImageSourceCreateWithURL(source as CFURL, nil),
              let sourceType = CGImageSourceGetType(input),
              CGImageSourceGetCount(input) > 0 else {
            throw FileOperationError.unableToDecodeImage
        }

        let normalizedTurns = ((quarterTurns % 4) + 4) % 4
        guard normalizedTurns != 0 else { throw FileOperationError.unableToEncodeImage }

        let sourceProperties = (CGImageSourceCopyPropertiesAtIndex(input, 0, nil) as? [CFString: Any]) ?? [:]
        let sourceOrientationRaw = (sourceProperties[kCGImagePropertyOrientation] as? NSNumber)?.uint32Value
            ?? CGImagePropertyOrientation.up.rawValue
        let destinationOrientation = rotatedOrientation(
            CGImagePropertyOrientation(rawValue: sourceOrientationRaw) ?? .up,
            clockwiseQuarterTurns: normalizedTurns
        )

        let temporaryURL = source.deletingLastPathComponent()
            .appendingPathComponent(".folder-rotation-\(UUID().uuidString).\(ext)")
        defer { try? fileManager.removeItem(at: temporaryURL) }

        guard let output = CGImageDestinationCreateWithURL(
            temporaryURL as CFURL,
            sourceType,
            CGImageSourceGetCount(input),
            nil
        ) else {
            throw FileOperationError.unableToEncodeImage
        }

        var copyOptions: [CFString: Any] = [
            kCGImageDestinationOrientation: destinationOrientation.rawValue,
            kCGImageDestinationMergeMetadata: true
        ]
        if #available(macOS 14.0, *) {
            copyOptions[kCGImageDestinationPreserveGainMap] = true
        }

        var copyError: Unmanaged<CFError>?
        guard CGImageDestinationCopyImageSource(
            output,
            input,
            copyOptions as CFDictionary,
            &copyError
        ) else {
            throw FileOperationError.unableToEncodeImage
        }

        let metadataFlags = copyfile_flags_t(COPYFILE_METADATA | COPYFILE_NOFOLLOW_SRC | COPYFILE_NOFOLLOW_DST)
        _ = source.path.withCString { sourcePath in
            temporaryURL.path.withCString { destinationPath in
                copyfile(sourcePath, destinationPath, nil, metadataFlags)
            }
        }

        guard let validation = CGImageSourceCreateWithURL(temporaryURL as CFURL, nil),
              CGImageSourceGetCount(validation) == CGImageSourceGetCount(input),
              CGImageSourceCreateImageAtIndex(validation, 0, nil) != nil,
              let validationProperties = CGImageSourceCopyPropertiesAtIndex(validation, 0, nil) as? [CFString: Any] else {
            throw FileOperationError.unableToValidateOutput
        }
        let writtenOrientation = (validationProperties[kCGImagePropertyOrientation] as? NSNumber)?.uint32Value
        guard writtenOrientation == destinationOrientation.rawValue else {
            throw FileOperationError.unableToValidateOutput
        }

        // `rename` replaces the original atomically because both URLs are
        // siblings on the same volume. A failed validation or replacement
        // therefore always leaves the original image intact.
        let replacementResult = temporaryURL.path.withCString { temporaryPath in
            source.path.withCString { sourcePath in
                rename(temporaryPath, sourcePath)
            }
        }
        guard replacementResult == 0 else {
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(errno),
                userInfo: [NSLocalizedDescriptionKey: "The rotated image could not replace the original file."]
            )
        }
        return source
    }

    /// Compose a visual clockwise rotation with the existing EXIF transform,
    /// including all mirrored orientations. The encoded pixels stay untouched.
    static func rotatedOrientation(
        _ orientation: CGImagePropertyOrientation,
        clockwiseQuarterTurns: Int
    ) -> CGImagePropertyOrientation {
        let clockwise: [CGImagePropertyOrientation: CGImagePropertyOrientation] = [
            .up: .right,
            .upMirrored: .rightMirrored,
            .down: .left,
            .downMirrored: .leftMirrored,
            .leftMirrored: .upMirrored,
            .right: .down,
            .rightMirrored: .downMirrored,
            .left: .up
        ]
        var result = orientation
        let turns = ((clockwiseQuarterTurns % 4) + 4) % 4
        for _ in 0..<turns {
            result = clockwise[result] ?? .up
        }
        return result
    }

}

/// `Progress` is thread-safe; the box only lets it cross into the reporter.
private struct SendableProgress: @unchecked Sendable {
    let progress: Progress
}
