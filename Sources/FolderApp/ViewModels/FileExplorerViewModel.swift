//
//  FileExplorerViewModel.swift
//  Folder
//
//  Main view model for file exploration and navigation
//

import Foundation
import Combine
import AppKit
import SwiftUI

@MainActor
class FileExplorerViewModel: ObservableObject {
    // MARK: - Published Properties
    @Published var currentPath: URL
    @Published var items: [FileSystemItem] = []
    @Published var isLoading = false
    @Published private(set) var isRefreshing = false
    @Published private(set) var lastRefreshDate: Date?
    @Published var errorMessage: String?
    /// True only when the last directory read failed because macOS denied
    /// access. Other failures (an ejected drive, offline share, etc.) must
    /// not turn into another permission prompt.
    @Published private(set) var requiresPermission = false
    @Published var viewMode: ViewMode = .default
    var selectedItemID: UUID? // Derived selection detail; selectedItems drives UI
    @Published var selectedItems: Set<UUID> = [] // Multi-selection support
    var lastSelectedItem: UUID? // Interaction anchor; does not drive rendering
    @Published var folderSizes: [URL: Int64] = [:] // Cache folder sizes
    @Published var renamingItem: UUID? // Track which item is being renamed
    @Published var renameText: String = "" // Current text in rename field
    @Published var pendingNewFileDirectory: URL?
    @Published var newFileName = ""
    private var pendingRenameURL: URL?
    private var pendingRevealSelection: (directory: URL, item: URL)?
    @Published var isProcessing = false // Background file operation in progress
    /// Wie viele Spalten das Icon-Gitter gerade wirklich hat. Wird von der
    /// Gitteransicht gemessen und gemeldet — Pfeil hoch/runter rechnet damit.
    @Published var gridColumnsPerRow: Int = 1

    // Tag filter mode (Finder-like color tag view)
    @Published var tagFilterMode: ColorTag.TagColor? = nil
    @Published var tagFilteredItems: [FileSystemItem] = []

    // Navigation history
    @Published var canGoBack = false
    @Published var canGoForward = false

    private var navigationHistory: NavigationHistory

    // Services
    private let fileSystemService = FileSystemService.shared
    private let settingsManager = SettingsManager.shared
    private let fileWatcher = FileSystemWatcher()
    private let sortPreferences: FolderSortPreferences
    private var loadGeneration = 0

    // Combine subscriptions
    private var cancellables = Set<AnyCancellable>()

    // MARK: - Initialization

    init(initialPath: URL? = nil, sortPreferences: FolderSortPreferences = FolderSortPreferences()) {
        self.sortPreferences = sortPreferences
        let startingPath: URL

        // Start at home directory or last opened folder
        if let path = initialPath {
            // Validation happens with the directory read on the worker. A
            // synchronous metadata probe here stalls window construction on
            // cloud, network and sleeping external volumes.
            startingPath = path
        } else if let path = settingsManager.settings.lastOpenedFolder {
            startingPath = path
        } else {
            startingPath = fileSystemService.homeDirectory()
        }

        self.currentPath = startingPath
        self.navigationHistory = NavigationHistory(initialURL: startingPath)
        self.viewMode.mode = settingsManager.settings.defaultViewMode == .iconGrid ? .iconGrid : .list
        self.viewMode.iconSize = settingsManager.settings.iconSize
        applySortChoice(for: startingPath)
        updateNavigationState()

        // Subscribe to file system changes
        setupFileWatcher()

        // Load initial contents
        Task {
            await loadContents()
        }
    }

    // MARK: - File System Watching

    private func setupFileWatcher() {
        fileWatcher.$didDetectChanges
            .receive(on: DispatchQueue.main)
            .sink { [weak self] didChange in
                guard let self = self, didChange else { return }

                // Auto-refresh when changes detected
                Task {
                    await self.loadContents(showLoadingIndicator: false)
                }

                // Reset the flag
                self.fileWatcher.resetChangeFlag()
            }
            .store(in: &cancellables)
    }

    // MARK: - Directory Loading

    func loadContents(showLoadingIndicator: Bool = true) async {
        loadGeneration += 1
        let generation = loadGeneration
        let requestedPath = currentPath
        if showLoadingIndicator {
            scheduleLoadingIndicator()
        }
        errorMessage = nil
        requiresPermission = false

        do {
            // Resolve any stored security-scoped bookmark for the current
            // folder and start/stop access around the directory read.
            let access = PermissionCenter.shared.beginAccess(to: requestedPath)
            defer { access?.stop() }
            let readablePath = access?.url ?? requestedPath
            let showHidden = settingsManager.settings.showHiddenFiles
            let ignoreDSStoreFiles = settingsManager.settings.ignoreDSStoreFiles
            let service = fileSystemService
            let contents = try await Task.detached(priority: .userInitiated) {
                try Task.checkCancellation()
                return try service.contentsOfDirectory(
                    at: readablePath,
                    showHidden: showHidden,
                    ignoreDSStoreFiles: ignoreDSStoreFiles
                )
            }.value
            guard generation == loadGeneration, requestedPath == currentPath else { return }

            // Capture previously selected paths BEFORE replacing items
            // (UUIDs change on every reload, so path is the only stable identity)
            let previouslySelectedPaths = Set(
                self.items
                    .filter { selectedItems.contains($0.id) }
                    .map { $0.path }
            )

            // Also capture the last-selected item's path for shift+click range selection
            let previousLastSelectedPath: URL? = {
                guard let lastID = lastSelectedItem else { return nil }
                return self.items.first(where: { $0.id == lastID })?.path
            }()

            // Preserve identity for unchanged paths. FileSystemItem's normal
            // initializer creates a UUID, which made every watcher refresh
            // look like a completely new directory to SwiftUI.
            let existingIDs = Dictionary(
                uniqueKeysWithValues: self.items.map { ($0.path.standardizedFileURL, $0.id) }
            )
            let identityStableContents = contents.map { item in
                guard let stableID = existingIDs[item.path.standardizedFileURL] else { return item }
                return item.preservingIdentity(stableID)
            }

            // Sort based on current view mode and publish only a real change.
            let sortedContents = sortItems(identityStableContents)
            if self.items != sortedContents {
                self.items = sortedContents
            }
            if let pendingRenameURL,
               let newFolder = self.items.first(where: { $0.path.standardizedFileURL == pendingRenameURL }) {
                self.pendingRenameURL = nil
                startRenaming(newFolder)
            }
            self.hideLoadingIndicator()
            self.requiresPermission = false

            // Save as last opened folder
            if settingsManager.settings.lastOpenedFolder != currentPath {
                settingsManager.settings.lastOpenedFolder = currentPath
            }

            // Restore selection by matching on path
            if !previouslySelectedPaths.isEmpty {
                let restoredIDs = Set(
                    self.items
                        .filter { previouslySelectedPaths.contains($0.path) }
                        .map { $0.id }
                )
                selectedItems = restoredIDs
                selectedItemID = restoredIDs.first

                // Restore lastSelectedItem for shift+click range selection
                if let lastPath = previousLastSelectedPath {
                    lastSelectedItem = self.items.first(where: { $0.path == lastPath })?.id
                }
            }

            // A "Show in Folder" request can race an older directory load.
            // Apply its selection in whichever load actually publishes the
            // requested directory, after the real item IDs are available.
            if let reveal = pendingRevealSelection,
               reveal.directory.standardizedFileURL == requestedPath.standardizedFileURL {
                pendingRevealSelection = nil
                if let item = self.items.first(where: {
                    $0.path.standardizedFileURL == reveal.item.standardizedFileURL
                }) {
                    selectOnly(item)
                }
            }

            // Start watching the current directory for changes
            fileWatcher.startWatching(url: requestedPath)
            QuickLookManager.shared.prewarmPreviewCache(for: self.items, in: requestedPath)
        } catch {
            guard generation == loadGeneration else { return }
            if pendingRevealSelection?.directory.standardizedFileURL == requestedPath.standardizedFileURL {
                pendingRevealSelection = nil
            }
            self.errorMessage = "Failed to load directory: \(error.localizedDescription)"
            self.requiresPermission = Self.isPermissionDenied(error)
            self.items = []
            self.hideLoadingIndicator()

            // Stop watching on error
            fileWatcher.stopWatching()
        }
    }

    nonisolated static func isPermissionDenied(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain,
           nsError.code == NSFileReadNoPermissionError {
            return true
        }
        if nsError.domain == NSPOSIXErrorDomain {
            return nsError.code == Int(EACCES) || nsError.code == Int(EPERM)
        }
        return false
    }

    /// Folder sizes are intentionally opt-in. Recursively sizing every visible
    /// directory made opening Home, cloud folders and removable drives stall.
    func calculateFolderSize(for folder: FileSystemItem) {
        guard folder.type == .folder, folderSizes[folder.path] == nil else { return }
        let path = folder.path
        Task { [weak self] in
            do {
                let size = try await self?.fileSystemService.calculateFolderSize(at: path)
                guard let self, let size else { return }
                self.folderSizes[path] = size
            } catch is CancellationError {
                return
            } catch {
                self?.errorMessage = "Could not calculate the size of \(folder.name): \(error.localizedDescription)"
            }
        }
    }

    // MARK: - Navigation

    func navigate(to url: URL) {
        guard url.standardizedFileURL != currentPath.standardizedFileURL else { return }

        // Exit tag filter mode when navigating to any folder
        if tagFilterMode != nil {
            exitTagFilterMode()
        }

        navigationHistory.navigate(to: url)

        // Update navigation state
        updateNavigationState()

        prepareForNavigation(to: url)

        Task {
            await loadContents(showLoadingIndicator: false)
        }
    }

    /// Opens the affected item's directory inside this browser and selects the
    /// item once its contents have loaded. Failed operations point to the
    /// original item; successful rows point to the created destination.
    func showInFolder(_ result: FileOperationItemResult, operation: FileOperationKind) async {
        let target = (result.outcome == .succeeded ? result.destination : nil)?
            .standardizedFileURL ?? result.source.standardizedFileURL
        let opensSourceDirectory = (operation == .createFolder || operation == .createFile)
            && result.outcome != .succeeded
        let directory = Self.nearestExistingDirectory(
            startingAt: opensSourceDirectory ? target : target.deletingLastPathComponent()
        )

        if tagFilterMode != nil {
            exitTagFilterMode()
        }
        if directory.standardizedFileURL != currentPath.standardizedFileURL {
            navigationHistory.navigate(to: directory)
            updateNavigationState()
            prepareForNavigation(to: directory)
        } else {
            clearSelection()
        }

        pendingRevealSelection = opensSourceDirectory ? nil : (directory, target)
        await loadContents(showLoadingIndicator: false)
    }

    private static func nearestExistingDirectory(startingAt url: URL) -> URL {
        let manager = FileManager.default
        var candidate = url.standardizedFileURL
        while true {
            var isDirectory: ObjCBool = false
            if manager.fileExists(atPath: candidate.path, isDirectory: &isDirectory),
               isDirectory.boolValue {
                return candidate
            }
            let parent = candidate.deletingLastPathComponent()
            if parent == candidate { return candidate }
            candidate = parent
        }
    }

    func navigateToParent() {
        guard let parent = fileSystemService.parentDirectory(of: currentPath) else {
            return
        }
        navigate(to: parent)
    }

    func navigateBack() {
        guard let destination = navigationHistory.goBack() else { return }
        prepareForNavigation(to: destination)

        Task {
            await loadContents(showLoadingIndicator: false)
        }

        updateNavigationState()
    }

    func navigateForward() {
        guard let destination = navigationHistory.goForward() else { return }
        prepareForNavigation(to: destination)

        Task {
            await loadContents(showLoadingIndicator: false)
        }

        updateNavigationState()
    }

    /// A mounted volume can disappear while Folder is displaying a folder on
    /// it. Go back to the last location outside that volume instead of leaving
    /// a stale, non-existent directory as the current view.
    func navigateAwayFromUnmountedVolume(_ volumeRoot: URL) {
        let normalizedRoot = volumeRoot.standardizedFileURL.path
        let current = currentPath.standardizedFileURL.path
        let rootPrefix = normalizedRoot.hasSuffix("/") ? normalizedRoot : normalizedRoot + "/"

        guard current == normalizedRoot || current.hasPrefix(rootPrefix) else { return }

        let fallback = navigationHistory.lastLocationOutsideVolume(volumeRoot)
            ?? fileSystemService.homeDirectory()
        navigate(to: fallback)
    }

    private func updateNavigationState() {
        canGoBack = navigationHistory.canGoBack
        canGoForward = navigationHistory.canGoForward
    }

    /// Die Ladeanzeige erscheint erst, wenn das Lesen wirklich dauert.
    ///
    /// Ein Ordner ist meist in unter einer Millisekunde gelesen. Wurde die
    /// Anzeige sofort gesetzt, zeichnete SwiftUI trotzdem mindestens ein Bild
    /// „leer plus Spinner“, bevor der Inhalt kam — genau das las sich als
    /// Verzoegerung, obwohl nichts langsam war. Ein Hinweis, der nach zwanzig
    /// Millisekunden wieder verschwindet, ist kein Hinweis, sondern Flackern.
    private var loadingIndicatorTask: Task<Void, Never>?

    private func scheduleLoadingIndicator() {
        loadingIndicatorTask?.cancel()
        loadingIndicatorTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled else { return }
            self?.isLoading = true
        }
    }

    private func hideLoadingIndicator() {
        loadingIndicatorTask?.cancel()
        loadingIndicatorTask = nil
        isLoading = false
    }

    /// Makes path changes visually atomic: the old directory is removed and
    /// any in-flight load invalidated before SwiftUI can render the new path.
    private func prepareForNavigation(to url: URL) {
        loadGeneration += 1
        pendingRenameURL = nil
        pendingRevealSelection = nil
        lastRefreshDate = nil
        scheduleLoadingIndicator()
        errorMessage = nil
        requiresPermission = false
        items = []
        selectedItems.removeAll()
        selectedItemID = nil
        lastSelectedItem = nil
        applySortChoice(for: url)
        currentPath = url
    }

    // MARK: - Item Selection

    func toggleSelection(for item: FileSystemItem) {
        var transaction = Transaction()
        transaction.disablesAnimations = true

        withTransaction(transaction) {
            if selectedItems.contains(item.id) {
                selectedItems.remove(item.id)
                if selectedItemID == item.id {
                    selectedItemID = nil
                }
            } else {
                selectedItems.insert(item.id)
                selectedItemID = item.id
            }
            lastSelectedItem = item.id
        }
    }

    func selectAll() {
        var transaction = Transaction()
        transaction.disablesAnimations = true

        withTransaction(transaction) {
            selectedItems = Set(items.map { $0.id })
            selectedItemID = items.first?.id
        }
    }

    func clearSelection() {
        var transaction = Transaction()
        transaction.disablesAnimations = true

        withTransaction(transaction) {
            selectedItems.removeAll()
            selectedItemID = nil
        }
    }

    func selectOnly(_ item: FileSystemItem) {
        QuickLookManager.shared.prioritizePreview(for: item)
        if selectedItems == [item.id] {
            selectedItemID = item.id
            lastSelectedItem = item.id
            return
        }

        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            selectedItems = [item.id]
            selectedItemID = item.id
            lastSelectedItem = item.id
        }
    }

    func isSelected(_ item: FileSystemItem) -> Bool {
        return selectedItems.contains(item.id)
    }

    func selectRange(from startItem: FileSystemItem, to endItem: FileSystemItem) {
        guard let startIndex = items.firstIndex(where: { $0.id == startItem.id }),
              let endIndex = items.firstIndex(where: { $0.id == endItem.id }) else {
            return
        }

        var transaction = Transaction()
        transaction.disablesAnimations = true

        withTransaction(transaction) {
            let range = startIndex <= endIndex ? startIndex...endIndex : endIndex...startIndex
            for index in range {
                selectedItems.insert(items[index].id)
            }
            selectedItemID = endItem.id
            lastSelectedItem = endItem.id
        }
    }

    // MARK: - Item Actions

    func openItem(_ item: FileSystemItem, openInNewWindow: Bool = false) {
        if item.type == .folder {
            // Always navigate in current window
            navigate(to: item.path)
        } else {
            // Open file with default application
            NSWorkspace.shared.open(item.path)
        }
    }

    // MARK: - View Mode

    func toggleViewMode() {
        viewMode.mode = viewMode.mode == .iconGrid ? .list : .iconGrid
    }

    func setViewMode(_ mode: ViewMode.DisplayMode) {
        viewMode.mode = mode
    }

    func setSortOption(_ sortBy: ViewMode.SortOption) {
        viewMode.sortBy = sortBy
        items = sortItems(items)
        rememberSortChoice()
    }

    func toggleSortOrder() {
        viewMode.sortOrder = viewMode.sortOrder == .ascending ? .descending : .ascending
        items = sortItems(items)
        rememberSortChoice()
    }

    /// Every folder keeps its own sort choice. A folder the user never sorted
    /// opens with the default order.
    private func applySortChoice(for folder: URL) {
        let choice = sortPreferences.choice(for: folder)
        viewMode.sortBy = choice.sortBy
        viewMode.sortOrder = choice.sortOrder
    }

    private func rememberSortChoice() {
        sortPreferences.remember(
            FolderSortPreferences.Choice(sortBy: viewMode.sortBy, sortOrder: viewMode.sortOrder),
            for: currentPath
        )
    }

    // MARK: - Sorting

    private func sortItems(_ items: [FileSystemItem]) -> [FileSystemItem] {
        var sorted = items

        // Sort by selected option
        switch viewMode.sortBy {
        case .name:
            sorted.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        case .dateModified:
            sorted.sort { $0.modifiedAt < $1.modifiedAt }
        case .size:
            sorted.sort { $0.size < $1.size }
        case .type:
            sorted.sort { $0.type.rawValue < $1.type.rawValue }
        }

        // Apply sort order
        if viewMode.sortOrder == .descending {
            sorted.reverse()
        }

        return sorted
    }

    // MARK: - Refresh

    func refresh() {
        guard !isRefreshing else { return }
        let path = currentPath
        isRefreshing = true
        lastRefreshDate = nil
        Task {
            await loadContents()
            isRefreshing = false
            if currentPath == path && errorMessage == nil {
                lastRefreshDate = Date()
            }
        }
    }

    // MARK: - Keyboard Navigation

    func selectNextItem() {
        guard !items.isEmpty else { return }

        if let currentID = selectedItemID ?? lastSelectedItem,
           let currentIndex = items.firstIndex(where: { $0.id == currentID }) {
            let nextIndex = min(currentIndex + 1, items.count - 1)
            selectOnly(items[nextIndex])
        } else {
            // No selection, select first item
            selectOnly(items[0])
        }
    }

    func selectPreviousItem() {
        guard !items.isEmpty else { return }

        if let currentID = selectedItemID ?? lastSelectedItem,
           let currentIndex = items.firstIndex(where: { $0.id == currentID }) {
            let prevIndex = max(currentIndex - 1, 0)
            selectOnly(items[prevIndex])
        } else {
            // No selection, select first item
            selectOnly(items[0])
        }
    }

    // Pfeil hoch/runter bewegt sich im Gitter senkrecht: eine Zeile, gleiche
    // Spalte. Gibt es die Zeile nicht, passiert nichts.
    //
    // Vorher wurde auf den ersten beziehungsweise letzten Eintrag geklemmt.
    // Das sah aus wie ein schräger Sprung, weil dabei auch die Spalte wechselte:
    // Runter in der letzten Zeile landete auf der letzten Datei, hoch in der
    // ersten Zeile in der linken Ecke. Ans Ende zu springen ist keine
    // Abwärtsbewegung.

    func selectItemBelow(columnsPerRow: Int) {
        moveSelectionVertically(by: max(columnsPerRow, 1))
    }

    func selectItemAbove(columnsPerRow: Int) {
        moveSelectionVertically(by: -max(columnsPerRow, 1))
    }

    private func moveSelectionVertically(by offset: Int) {
        guard !items.isEmpty else { return }

        guard let currentID = selectedItemID ?? lastSelectedItem,
              let currentIndex = items.firstIndex(where: { $0.id == currentID }) else {
            // Ohne Auswahl fängt die Tastatur beim ersten Eintrag an.
            selectOnly(items[0])
            return
        }

        let target = currentIndex + offset
        guard items.indices.contains(target) else { return }
        selectOnly(items[target])
    }

    func openSelectedItem() {
        guard let firstSelected = selectedItems.first,
              let item = items.first(where: { $0.id == firstSelected }) else {
            return
        }
        openItem(item)
    }

    func navigateIntoSelectedFolder() {
        guard let firstSelected = selectedItems.first,
              let item = items.first(where: { $0.id == firstSelected }) else {
            // No selection, navigate into first folder
            if let firstFolder = items.first(where: { $0.type == .folder }) {
                navigate(to: firstFolder.path)
            }
            return
        }

        if item.type == .folder {
            navigate(to: item.path)
        }
    }

    // MARK: - File Operations

    var canCreateNewFile: Bool {
        pendingNewFileDirectory != nil && FileOperationService.isValidNewFileName(newFileName)
    }

    func requestNewFile(in directory: URL) {
        guard FileOperationPolicy.isEnabled, FileDropValidation.canWrite(to: directory) else { return }
        newFileName = ""
        pendingNewFileDirectory = directory.standardizedFileURL
    }

    func cancelNewFile() {
        pendingNewFileDirectory = nil
        newFileName = ""
    }

    func createPendingFile() {
        guard let parent = pendingNewFileDirectory, canCreateNewFile else { return }
        let name = newFileName.trimmingCharacters(in: .whitespacesAndNewlines)
        cancelNewFile()
        if currentPath.standardizedFileURL != parent {
            navigate(to: parent)
        }
        FileOperationCoordinator.shared.createFile(in: parent, named: name) { [weak self] newURL in
            guard let self, let newURL,
                  self.currentPath.standardizedFileURL == parent else { return }
            self.pendingRevealSelection = (parent, newURL.standardizedFileURL)
            Task { await self.loadContents() }
        }
    }

    /// Pastes copied files, or saves a copied image as a new file and opens
    /// its name for editing so it can be named right away.
    func paste(clipboard: ClipboardManager? = nil, operations: FileOperationCoordinator? = nil) {
        let clipboard = clipboard ?? .shared
        let operations = operations ?? .shared
        guard FileOperationPolicy.isEnabled, FileDropValidation.canWrite(to: currentPath) else { return }
        if clipboard.hasFiles() {
            operations.paste(to: currentPath)
            return
        }
        guard let png = clipboard.imagePNGData() else { return }
        let parent = currentPath.standardizedFileURL
        operations.createImageFile(in: currentPath, named: "Pasted Image.png", data: png) { [weak self] newURL in
            guard let self, let newURL,
                  self.currentPath.standardizedFileURL == parent else { return }
            self.pendingRenameURL = newURL.standardizedFileURL
            Task { await self.loadContents() }
        }
    }

    func createNewFolder(named name: String, autoRename: Bool = false) {
        guard FileOperationPolicy.isEnabled, FileDropValidation.canWrite(to: currentPath) else { return }
        let parent = currentPath.standardizedFileURL
        FileOperationCoordinator.shared.createFolder(in: currentPath, named: name) { [weak self] newURL in
            guard autoRename, let self, let newURL,
                  self.currentPath.standardizedFileURL == parent else { return }
            self.pendingRenameURL = newURL.standardizedFileURL
            Task {
                await self.loadContents()
            }
        }
    }

    func renameItem(_ item: FileSystemItem, to newName: String) {
        let parent = currentPath.standardizedFileURL
        FileOperationCoordinator.shared.rename(item.path, to: newName) { [weak self] destination in
            guard let self, let destination,
                  self.currentPath.standardizedFileURL == parent else { return }
            Task {
                await self.loadContents()
                if let renamed = self.items.first(where: { $0.path.standardizedFileURL == destination.standardizedFileURL }) {
                    self.selectOnly(renamed)
                }
            }
        }
    }

    func startRenaming(_ item: FileSystemItem) {
        guard FileOperationPolicy.isEnabled,
              FileDropValidation.canWrite(to: item.path.deletingLastPathComponent()) else { return }
        selectOnly(item)
        renamingItem = item.id
        renameText = item.name
    }

    func commitRename() {
        guard let itemId = renamingItem,
              let item = items.first(where: { $0.id == itemId }),
              renameText != item.name else {
            cancelRename()
            return
        }

        renameItem(item, to: renameText)
        cancelRename()
    }

    func cancelRename() {
        renamingItem = nil
        renameText = ""
    }

    func deleteSelectedItems() {
        let selectedItemsList = items.filter { selectedItems.contains($0.id) }

        guard !selectedItemsList.isEmpty else { return }

        FileOperationCoordinator.shared.moveToTrash(selectedItemsList.map(\.path))
    }

    // MARK: - Farb-Tags

    /// Setzt eine Farbe auf die übergebenen Einträge. `nil` nimmt sie herunter.
    ///
    /// Die eine Stelle, an der ein Tag gesetzt wird — das Kontextmenü und das
    /// Fallenlassen einer Farbe aus der Sidebar gehen beide hier durch. Zwei
    /// Wege, die dasselbe tun, laufen sonst früher oder später auseinander.
    func applyColorTag(
        _ color: ColorTag.TagColor?,
        to items: [FileSystemItem],
        onCompleted: @escaping @MainActor () -> Void = {}
    ) {
        guard !items.isEmpty else { return }

        let tag = color.map { ColorTag(color: $0, name: $0.displayName) }
        let paths = items.map(\.path)

        // Das Setzen eines Finder-Tags liest, schreibt und prüft Metadaten.
        // Bei einer Mehrfachauswahl darf diese Arbeit weder die Ereignis- noch
        // die Zeichenverarbeitung blockieren. Der SidebarManager bündelt die
        // Dateien nach Ordnern, erledigt die Plattenarbeit im Hintergrund und
        // liefert eine einzige Fehlerzusammenfassung zurück.
        Task { [weak self] in
            await SidebarManager.shared.setColorTag(for: paths, tag: tag)

            guard let self, !Task.isCancelled else { return }

            // Die Kacheln tragen die Farbe aus dem letzten Einlesen. Ein
            // einziges Nachladen nach dem gesamten Durchgang hält die Anzeige
            // konsistent, ohne sie für jede Datei erneut aufzubauen.
            self.refresh()

            // Steht die Tag-Ansicht offen, muss sie neu aufgebaut werden: eine
            // Datei, der man die Farbe genommen hat, gehört nicht mehr hinein.
            if let aktiveFarbe = self.tagFilterMode {
                self.showFilesWithTag(aktiveFarbe)

                // Der letzte Eintrag ist aus der geöffneten Tag-Ansicht
                // verschwunden. Eine leere Sonderansicht hat keinen Nutzen;
                // sie wird wie ein geschlossener Tab beendet und führt zum
                // Desktop zurück.
                if self.tagFilteredItems.isEmpty {
                    self.exitTagFilterMode()
                    let desktop = FileManager.default.urls(
                        for: .desktopDirectory,
                        in: .userDomainMask
                    ).first ?? self.currentPath

                    if self.currentPath.standardizedFileURL == desktop.standardizedFileURL {
                        self.refresh()
                    } else {
                        self.navigate(to: desktop)
                    }
                }
            }
            onCompleted()
        }
    }

    // MARK: - Tag Filter Mode

    func showFilesWithTag(_ color: ColorTag.TagColor) {
        tagFilterMode = color

        // Welche Dateien den Tag tragen, weiss Spotlight — die Tags liegen auf
        // den Dateien, nicht in einer Liste der App.
        let taggedURLs = TagIndex.shared.urls(taggedWith: color)

        // Über denselben Weg wie jeder Ordnerinhalt. Vorher wurden die Einträge
        // hier von Hand zusammengesetzt und der Farb-Tag dabei ausgelassen — in
        // der Tag-Ansicht trug damit keine Datei eine Farbe, obwohl genau die
        // Farbe sie in diese Ansicht gebracht hat. Sichtbar wurde es daran, dass
        // „Remove Tag" ausgegraut blieb: die App hielt die Datei für unmarkiert.
        //
        // Ein zweiter Weg, eine URL in einen Eintrag zu verwandeln, wird immer
        // wieder ein Feld vergessen. Deshalb gibt es nur noch den einen.
        tagFilteredItems = taggedURLs
            .compactMap { try? FileSystemItem(from: $0) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

        // Clear selection
        selectedItems.removeAll()
        selectedItemID = nil
    }

    func exitTagFilterMode() {
        tagFilterMode = nil
        tagFilteredItems = []
        selectedItems.removeAll()
        selectedItemID = nil
    }

    // MARK: - Deinitialization

    deinit {
        fileWatcher.stopWatching()
    }
}
