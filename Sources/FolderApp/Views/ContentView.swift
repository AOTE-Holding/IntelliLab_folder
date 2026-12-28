//
//  ContentView.swift
//  Folder
//
//  Main container view
//

import SwiftUI
import AppKit
import UniformTypeIdentifiers
@preconcurrency import Quartz

/// The browser shown in a Folder window. Tabs are optional and stay disabled
/// until the user enables them in Settings.
struct ContentView: View {
    @StateObject private var viewModel: FileExplorerViewModel
    @StateObject private var searchViewModel: SearchViewModel
    @StateObject private var operationCoordinator = FileOperationCoordinator.shared
    @StateObject private var volumeManager = VolumeManager.shared
    @State private var tabManager: FolderTabManager?
    @EnvironmentObject private var settingsManager: SettingsManager

    init(initialPath: URL? = nil) {
        _viewModel = StateObject(wrappedValue: FileExplorerViewModel(initialPath: initialPath))
        _searchViewModel = StateObject(wrappedValue: SearchViewModel())
    }

    var body: some View {
        Group {
            if tabsEnabled, let tabManager {
                FolderTabContainer(tabManager: tabManager)
            } else {
                FolderBrowserView(viewModel: viewModel, searchViewModel: searchViewModel)
            }
        }
        .onAppear {
            synchronizeTabAvailability()
        }
        .onChange(of: tabsEnabled) { _ in
            synchronizeTabAvailability()
        }
        .onReceive(NotificationCenter.default.publisher(for: .openFolders)) { notification in
            guard let urls = notification.object as? [URL], let firstURL = urls.first else { return }
            if tabsEnabled {
                if tabManager == nil {
                    tabManager = FolderTabManager(initialPath: viewModel.currentPath)
                }
                tabManager?.openFolders(urls)
            } else {
                viewModel.navigate(to: firstURL)
            }
        }
        .sheet(item: $operationCoordinator.presentedReport) { presented in
            FileOperationResultView(
                report: presented.report,
                onReveal: { result in
                    let browser = (tabsEnabled ? tabManager?.selectedTab?.viewModel : nil) ?? viewModel
                    operationCoordinator.presentedReport = nil
                    Task {
                        await browser.showInFolder(result, operation: presented.report.kind)
                    }
                },
                onDone: { operationCoordinator.presentedReport = nil }
            )
        }
        .alert(
            operationCoordinator.pendingDeletion?.permanently == true ? "Delete Permanently?" : "Move to Trash?",
            isPresented: Binding(
                get: { operationCoordinator.pendingDeletion != nil },
                set: { if !$0 { operationCoordinator.cancelPendingDeletion() } }
            )
        ) {
            Button("Cancel", role: .cancel) { operationCoordinator.cancelPendingDeletion() }
            Button(
                operationCoordinator.pendingDeletion?.permanently == true ? "Delete Permanently" : "Move to Trash",
                role: .destructive
            ) {
                operationCoordinator.confirmPendingDeletion()
            }
        } message: {
            if let request = operationCoordinator.pendingDeletion {
                Text(request.permanently
                    ? "Permanently delete \(request.sources.count) selected item(s)? This cannot be undone."
                    : "Move \(request.sources.count) selected item(s) to Trash?")
            }
        }
        .alert(
            "Could Not Eject Volume",
            isPresented: Binding(
                get: { volumeManager.lastEjectError != nil },
                set: { if !$0 { volumeManager.clearEjectError() } }
            )
        ) {
            Button("OK", role: .cancel) { volumeManager.clearEjectError() }
        } message: {
            Text(volumeManager.lastEjectError ?? "")
        }
    }

    private var tabsEnabled: Bool {
        settingsManager.settings.tabsEnabled ?? false
    }

    private func synchronizeTabAvailability() {
        if tabsEnabled {
            if tabManager == nil {
                tabManager = FolderTabManager(initialPath: viewModel.currentPath)
            }
        } else if let activeTab = tabManager?.selectedTab {
            let activePath = activeTab.viewModel.currentPath
            tabManager = nil
            viewModel.navigate(to: activePath)
        }
    }
}

private struct FolderTabContainer: View {
    @ObservedObject var tabManager: FolderTabManager
    @State private var tabKeyMonitor: Any?

    var body: some View {
        Group {
            if let activeTab = tabManager.selectedTab {
                FolderBrowserView(
                    viewModel: activeTab.viewModel,
                    searchViewModel: activeTab.searchViewModel,
                    tabStrip: AnyView(FolderTabStrip(tabManager: tabManager))
                )
                .id(activeTab.id)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .createFolderTab)) { _ in
            tabManager.createTab()
        }
        .onReceive(NotificationCenter.default.publisher(for: .closeFolderTab)) { _ in
            closeSelectedTab()
        }
        .onAppear {
            installTabKeyboardHandling()
        }
        .onDisappear {
            if let tabKeyMonitor {
                NSEvent.removeMonitor(tabKeyMonitor)
                self.tabKeyMonitor = nil
            }
        }
    }

    private func closeSelectedTab() {
        if tabManager.closeSelectedTab() {
            NSApp.keyWindow?.performClose(nil)
        }
    }

    private func installTabKeyboardHandling() {
        guard tabKeyMonitor == nil else { return }
        tabKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard modifiers == .command,
                  let character = event.charactersIgnoringModifiers,
                  let number = Int(character),
                  (1...9).contains(number),
                  tabManager.selectTab(number: number) else {
                return event
            }
            return nil
        }
    }
}

private struct FolderTabStrip: View {
    @ObservedObject var tabManager: FolderTabManager

    var body: some View {
        GeometryReader { geometry in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(Array(tabManager.tabs.enumerated()), id: \.element.id) { index, tab in
                        FolderTabButton(
                            tab: tab,
                            number: index + 1,
                            isSelected: tab.id == tabManager.selectedTabID,
                            select: { tabManager.selectedTabID = tab.id }
                        )
                    }
                }
                .frame(minWidth: geometry.size.width, alignment: .center)
            }
        }
        .frame(height: 20)
    }
}

private struct FolderTabButton: View {
    @ObservedObject var tab: FolderTab
    let number: Int
    let isSelected: Bool
    let select: () -> Void

    var body: some View {
        Button(action: select) {
            Text("\(number)")
                .font(.system(size: 10, weight: isSelected ? .semibold : .regular, design: .rounded))
                .foregroundStyle(isSelected ? Color.folderAccent : Color.secondary)
                .frame(width: 18, height: 18)
                .background(isSelected ? Color.folderAccent.opacity(0.14) : Color.clear)
                .clipShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Tab \(number)")
    }
}

struct FolderBrowserView: View {
    @ObservedObject var viewModel: FileExplorerViewModel
    @ObservedObject var searchViewModel: SearchViewModel
    let tabStrip: AnyView?
    @StateObject private var clipboardManager = ClipboardManager.shared
    @StateObject private var operationCoordinator = FileOperationCoordinator.shared
    @StateObject private var sidebarManager = SidebarManager.shared
    @StateObject private var volumeManager = VolumeManager.shared
    @StateObject private var quickLookManager = QuickLookManager.shared
    @State private var keyEventMonitor: Any?
    @State private var renameDismissMonitor: Any?
    @State private var showingSearchErrors = false
    /// Sichtbarkeit und Bedienbarkeit der Sidebar für die Navigationsleiste.
    @StateObject private var sidebarPresentation = SidebarPresentationState()
    @State private var sidebarToggleRequest = 0
    @State private var appliedDefaultViewMode: AppSettings.DisplayMode?
    @State private var appliedIconSize: Int?
    @State private var appliedHiddenFiles: Bool?
    @State private var appliedIgnoreDSStoreFiles: Bool?
    @EnvironmentObject var settingsManager: SettingsManager

    init(
        viewModel: FileExplorerViewModel,
        searchViewModel: SearchViewModel,
        tabStrip: AnyView? = nil
    ) {
        self.viewModel = viewModel
        self.searchViewModel = searchViewModel
        self.tabStrip = tabStrip
    }

    var body: some View {
        Group {
            if settingsManager.settings.showSidebar {
                NativeSidebarSplitView(
                    sidebar: SidebarView(
                        sidebarManager: sidebarManager,
                        fileExplorerViewModel: viewModel
                    ),
                    detail: mainContentArea,
                    presentation: sidebarPresentation,
                    toggleRequest: sidebarToggleRequest
                )
            } else {
                mainContentArea
            }
        }
        .overlay(alignment: .bottom) {
            if operationCoordinator.isProgressPresentationVisible {
                if operationCoordinator.isProgressPresentationMinimized {
                    MinimizedFileOperationProgressView(
                        progress: operationCoordinator.progress,
                        kind: operationCoordinator.activeOperationKind,
                        onRestore: { operationCoordinator.restoreProgressPresentation() }
                    )
                    .padding(20)
                } else {
                    FileOperationProgressView(
                        progress: operationCoordinator.progress,
                        kind: operationCoordinator.activeOperationKind,
                        samples: operationCoordinator.transferProgressSamples,
                        isCancellationRequested: operationCoordinator.isCancellationRequested,
                        onCancel: { operationCoordinator.cancel() },
                        onMinimize: { operationCoordinator.minimizeProgressPresentation() },
                        startedAt: operationCoordinator.operationStartedAt ?? Date(),
                        settledDragOffset: operationCoordinator.progressPresentationOffset,
                        onMoveFinished: { operationCoordinator.moveProgressPresentation(by: $0) }
                    )
                    .frame(maxWidth: 460)
                    .padding(20)
                }
            }
        }
        // Der zugeklappte Rand liegt bewusst **nicht** unter einer SwiftUI-Ebene.
        // Ein Streifen darüber fing den Zug ab und konnte ihn nur in ein
        // Umschalten verwandeln — aufziehen wie zuziehen war damit unmöglich.
        // Den Rand bedient deshalb die Trennansicht selbst.
        .overlay {
            if viewModel.isProcessing && !operationCoordinator.isProcessing {
                VStack(spacing: 8) {
                    ProgressView()
                        .scaleEffect(0.8)
                    Text("Loading…")
                }
                .padding(16)
                .background(.ultraThinMaterial)
                .cornerRadius(12)
            }
        }
        .background(Color.folderBase)
        .preferredColorScheme(colorScheme)
        .alert(
            "Create New File",
            isPresented: Binding(
                get: { viewModel.pendingNewFileDirectory != nil },
                set: { if !$0 { viewModel.cancelNewFile() } }
            )
        ) {
            TextField("Filename.extension", text: $viewModel.newFileName)
            Button("Cancel", role: .cancel) { viewModel.cancelNewFile() }
            Button("Create") { viewModel.createPendingFile() }
                .disabled(!viewModel.canCreateNewFile)
        } message: {
            Text("Enter the full filename, including its extension (for example, notes.md).")
        }
        .alert(
            "Rename",
            isPresented: Binding(
                get: { searchViewModel.renamingResult != nil },
                set: { if !$0 { searchViewModel.cancelRename() } }
            )
        ) {
            TextField("New Name", text: $searchViewModel.renameText)
            Button("Cancel", role: .cancel) { searchViewModel.cancelRename() }
            Button("Rename") { searchViewModel.commitRename() }
        } message: {
            Text("Enter a new name for “\(searchViewModel.renamingResult?.name ?? "")”.")
        }
        // The main browser uses the transparent titlebar as usable chrome:
        // navigation is flush with the window top while the native traffic
        // lights remain available over the sidebar.
        .ignoresSafeArea(.container, edges: .top)
        .onAppear {
            setupKeyboardHandling()
            setupRenameDismissHandling()
            BrowserEditCommands.shared.activate(browser: viewModel, search: searchViewModel)
            rememberAppliedViewSettings()
        }
        .onDisappear {
            BrowserEditCommands.shared.deactivate(browser: viewModel)
            if let keyEventMonitor {
                NSEvent.removeMonitor(keyEventMonitor)
                self.keyEventMonitor = nil
            }
            if let renameDismissMonitor {
                NSEvent.removeMonitor(renameDismissMonitor)
                self.renameDismissMonitor = nil
            }
        }
        .onChange(of: quickLookManager.selectedPreviewSourceURL) { url in
            synchronizeQuickLookSelection(url)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("NavigateToPath"))) { notification in
            if let url = notification.object as? URL { viewModel.navigate(to: url) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .createNewFolder)) { _ in
            createNewFolder()
        }
        .onReceive(NotificationCenter.default.publisher(for: .fileOperationDidFinish)) { _ in
            // Every completed mutation can change the visible directory,
            // search results, tags, thumbnails or file metadata. Refreshing
            // each open browser keeps every window and tab in sync.
            viewModel.refresh()
        }
        .onReceive(volumeManager.$lastUnmountedVolumeURL.compactMap { $0 }) { volumeURL in
            viewModel.navigateAwayFromUnmountedVolume(volumeURL)
        }
        .onChange(of: viewModel.currentPath) { newPath in
            // Add to recent locations when navigating
            sidebarManager.addRecentLocation(newPath)

            // Die Suche wird beim Weggehen geparkt und beim Zurückkommen
            // wiederhergestellt — statt gelöscht. Beide Richtungen laufen über
            // diese eine Stelle, damit sie nicht auseinanderlaufen können.
            if !searchViewModel.resumeIfParked(at: newPath) {
                searchViewModel.park()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .appSettingsDidChange)) { _ in
            applyChangedViewSettings()
        }
        .alert("Search Incomplete", isPresented: $showingSearchErrors) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(searchViewModel.searchErrors.joined(separator: "\n"))
        }
        // Ein Tag, der nicht geschrieben werden konnte, war vorher nicht von
        // einem zu unterscheiden, der einfach nicht ankam. Jetzt sagt die App,
        // was schiefging.
        .alert(
            "Tag nicht gesetzt",
            isPresented: Binding(
                get: { sidebarManager.lastTagError != nil },
                set: { if !$0 { sidebarManager.lastTagError = nil } }
            )
        ) {
            Button("OK", role: .cancel) { sidebarManager.lastTagError = nil }
        } message: {
            Text(sidebarManager.lastTagError ?? "")
        }
    }

    private var colorScheme: ColorScheme? {
        switch settingsManager.settings.theme {
        case .light:
            return .light
        case .dark:
            return .dark
        case .system:
            return nil // Use system default
        }
    }

    private var mainContentArea: some View {
        VStack(spacing: 0) {
            // Navigation Bar with integrated search
            NavigationBar(
                viewModel: viewModel,
                searchViewModel: searchViewModel,
                sidebarPresentation: sidebarPresentation,
                toggleSidebar: { sidebarToggleRequest += 1 }
            )
                .padding(.horizontal, 12)
                .padding(.top, 6)

            if let tabStrip {
                tabStrip
                    .padding(.horizontal, 16)
                    .padding(.bottom, 2)
            }

            // Main Content Area
            if viewModel.isLoading {
                directoryContents
            } else if let error = viewModel.errorMessage {
                VStack(spacing: 16) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 48))
                        .foregroundColor(.orange)
                    Text(error)
                        .font(.headline)
                    Button("Try Again") {
                        viewModel.refresh()
                    }
                    if viewModel.requiresPermission {
                        Button("Give Access") {
                            if PermissionCenter.shared.requestAccess(to: viewModel.currentPath) {
                                viewModel.refresh()
                            }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .padding(28)
                .background(Color.folderSurface)
                .overlay {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(Color.folderStroke, lineWidth: 1)
                }
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if viewModel.tagFilterMode != nil {
                // Tag filter mode - showing files with a specific color tag
                Group {
                    if viewModel.viewMode.mode == .iconGrid {
                        TagFilterResultsGridView(viewModel: viewModel)
                    } else {
                        TagFilterResultsListView(viewModel: viewModel)
                    }
                }
            } else if searchViewModel.isSearchActive {
                // Search mode active
                if searchViewModel.searchQuery.isEmpty {
                    // Empty search query: show normal view
                    Group {
                        if viewModel.viewMode.mode == .iconGrid {
                            FileGridView(viewModel: viewModel, searchViewModel: searchViewModel, showDimmed: false)
                        } else {
                            FileListView(viewModel: viewModel, searchViewModel: searchViewModel, showDimmed: false)
                        }
                    }
                } else if searchViewModel.searchResults.isEmpty && !searchViewModel.isSearching {
                    FileEmptyStateView(
                        title: searchViewModel.errorMessage == nil ? "No Results" : "Search Incomplete",
                        message: searchViewModel.errorMessage == nil
                            ? "No items match “\(searchViewModel.searchQuery)”."
                            : "\(searchViewModel.searchErrors.count) location(s) could not be searched.",
                        systemImage: searchViewModel.errorMessage == nil ? "magnifyingglass" : "exclamationmark.triangle",
                        actionTitle: searchViewModel.errorMessage == nil ? "Clear Search" : "Show Details",
                        action: {
                            if searchViewModel.errorMessage == nil {
                                searchViewModel.clearSearch()
                            } else {
                                showingSearchErrors = true
                            }
                        }
                    )
                } else {
                    // Show search results
                    VStack(spacing: 0) {
                        if !searchViewModel.searchErrors.isEmpty {
                            HStack(spacing: 8) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                                Text("\(searchViewModel.searchErrors.count) location(s) could not be searched.")
                                    .font(.caption)
                                Spacer()
                                Button("Details") { showingSearchErrors = true }
                                    .buttonStyle(.borderless)
                                    .font(.caption)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Color.orange.opacity(0.1))
                            .accessibilityElement(children: .combine)
                        }

                        Group {
                            if viewModel.viewMode.mode == .iconGrid {
                                SearchResultsGridView(searchViewModel: searchViewModel, fileExplorerViewModel: viewModel)
                            } else {
                                SearchResultsListView(searchViewModel: searchViewModel, fileExplorerViewModel: viewModel)
                            }
                        }
                    }
                }
            } else {
                // Normal File Grid or List View
                if viewModel.items.isEmpty {
                    FileEmptyStateView(
                        title: "This Folder Is Empty",
                        message: "Use the sidebar or address bar to browse another location.",
                        systemImage: "folder",
                        actionTitle: "Refresh",
                        action: { viewModel.refresh() }
                    )
                    // The whole empty area answers a right-click, not just
                    // the card in its middle.
                    .contentShape(Rectangle())
                    .contextMenu {
                        FolderBackgroundContextMenu(
                            viewModel: viewModel,
                            clipboardManager: clipboardManager,
                            settingsManager: settingsManager
                        )
                    }
                } else {
                    directoryContents
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .layoutPriority(0)
    }

    @ViewBuilder
    private var directoryContents: some View {
        if viewModel.viewMode.mode == .iconGrid {
            FileGridView(viewModel: viewModel, searchViewModel: searchViewModel, showDimmed: false)
        } else {
            FileListView(viewModel: viewModel, searchViewModel: searchViewModel, showDimmed: false)
        }
    }

    private func setupKeyboardHandling() {
        guard keyEventMonitor == nil else { return }
        keyEventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            return handleKeyEvent(event) ? nil : event
        }
    }

    /// Ein Klick neben das Umbenennen-Feld beendet es, wie im Finder: der
    /// getippte Name gilt.
    ///
    /// Der Fokuszustand von SwiftUI taugt dafür nicht. Die Kacheln sind
    /// AppKit-Ansichten; nehmen sie den Tastaturfokus an sich, erfährt
    /// SwiftUI davon nichts und das Feld bliebe offen stehen. Der Klick
    /// selbst ist die verlässliche Stelle.
    private func setupRenameDismissHandling() {
        guard renameDismissMonitor == nil else { return }
        renameDismissMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { event in
            guard viewModel.renamingItem != nil,
                  event.window === (NSApp.delegate as? AppDelegate)?.mainWindowController?.window
            else { return event }

            // Der Feldeditor ist die Textansicht, die das Feld gerade bedient.
            // Ein Klick hinein setzt nur die Schreibmarke um.
            if let editor = event.window?.firstResponder as? NSTextView,
               editor.convert(editor.bounds, to: nil).contains(event.locationInWindow) {
                return event
            }

            viewModel.commitRename()
            return event
        }
    }

    private func createNewFolder() {
        guard FileOperationPolicy.isEnabled, FileDropValidation.canWrite(to: viewModel.currentPath) else { return }
        if viewModel.tagFilterMode != nil {
            viewModel.exitTagFilterMode()
        }
        if searchViewModel.isSearchActive {
            searchViewModel.deactivateSearch()
        }
        viewModel.createNewFolder(named: "Untitled Folder", autoRename: true)
    }

    /// Settings are defaults until the user changes one while Folder is open.
    /// At that point the affected browser behavior updates immediately, rather
    /// than making unrelated settings reset the current view or forcing a
    /// directory reload.
    private func rememberAppliedViewSettings() {
        let settings = settingsManager.settings
        appliedDefaultViewMode = settings.defaultViewMode
        appliedIconSize = settings.iconSize
        appliedHiddenFiles = settings.showHiddenFiles
        appliedIgnoreDSStoreFiles = settings.ignoreDSStoreFiles
    }

    private func applyChangedViewSettings() {
        let settings = settingsManager.settings

        if appliedDefaultViewMode != settings.defaultViewMode {
            viewModel.viewMode.mode = settings.defaultViewMode == .iconGrid ? .iconGrid : .list
            appliedDefaultViewMode = settings.defaultViewMode
        }

        if appliedIconSize != settings.iconSize {
            viewModel.viewMode.iconSize = settings.iconSize
            appliedIconSize = settings.iconSize
        }

        if appliedHiddenFiles != settings.showHiddenFiles {
            appliedHiddenFiles = settings.showHiddenFiles
            viewModel.refresh()
        }

        if appliedIgnoreDSStoreFiles != settings.ignoreDSStoreFiles {
            appliedIgnoreDSStoreFiles = settings.ignoreDSStoreFiles
            viewModel.refresh()
        }
    }

    private func handleKeyEvent(_ event: NSEvent) -> Bool {
        if FileInfoPanelController.shared.owns(window: event.window),
           event.modifierFlags.intersection([.command, .control, .option, .shift]) == [.command],
           event.charactersIgnoringModifiers?.lowercased() == "i" {
            return FileInfoPanelController.shared.closeIfVisible()
        }

        // Keep Finder-style browser selection and Quick Look on one shared index.
        // This check must precede the browser-window guard: while the preview
        // panel is key, its window is not the main browser window. Consuming
        // the arrow here prevents Quick Look from moving independently of the
        // browser's green selection.
        if QuickLookManager.shared.isPreviewVisible,
           QuickLookManager.navigationDirection(forKeyCode: event.keyCode) != nil,
           event.modifierFlags.intersection([.command, .control, .option]).isEmpty {
            return QuickLookManager.shared.handleNavigationKey(event.keyCode)
        }

        if event.keyCode == 49,
           QuickLookManager.shared.isPreviewVisible,
           event.window is QLPreviewPanel,
           event.modifierFlags.intersection([.command, .control, .option]).isEmpty {
            QuickLookManager.shared.closePreview()
            return true
        }

        // The Properties panel follows the arrow keys like Finder's inspector:
        // the selection moves in the browser and the panel shows the newly
        // selected item. Every other key stays with the panel, so Delete or
        // Return there never acts on the files behind it.
        if FileInfoPanelController.shared.owns(window: event.window) {
            guard (123...126).contains(event.keyCode),
                  event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
                  settingsManager.settings.keyboardShortcuts.arrowKeysEnabled else { return false }
            moveSelection(forArrowKeyCode: event.keyCode)
            showSelectionInInfoPanel()
            return true
        }

        guard event.window === (NSApp.delegate as? AppDelegate)?.mainWindowController?.window else { return false }

        // Don't intercept events when a text field is being edited (except for Cmd shortcuts)
        let isTextField = NSApp.keyWindow?.firstResponder is NSTextView ||
                         NSApp.keyWindow?.firstResponder is NSTextField

        let modifiers = event.modifierFlags
        let isCommandPressed = modifiers.contains(.command)
        let isControlPressed = modifiers.contains(.control)
        let isOptionPressed = modifiers.contains(.option)

        // Get keyboard settings
        let shortcuts = settingsManager.settings.keyboardShortcuts

        // Handle Cmd shortcuts even when text field is active
        if isCommandPressed && !isControlPressed {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "n":
                guard !isOptionPressed, !modifiers.contains(.shift) else { return false }
                createNewFolder()
                return true

            case "f":
                // Cmd+F: Activate search (if enabled)
                if shortcuts.searchEnabled {
                    searchViewModel.activateSearch()
                    return true
                }
                return false

            case "c":
                guard !isTextField, !isOptionPressed, !modifiers.contains(.shift) else { return false }
                BrowserEditCommands.shared.perform(.copy)
                return true

            case "x":
                guard !isTextField, !isOptionPressed, !modifiers.contains(.shift) else { return false }
                BrowserEditCommands.shared.perform(.cut)
                return true

            case "v":
                guard !isTextField, !isOptionPressed, !modifiers.contains(.shift) else { return false }
                BrowserEditCommands.shared.perform(.paste)
                return true

            case "z":
                guard !isTextField, !isOptionPressed else { return false }
                if modifiers.contains(.shift) {
                    BrowserEditCommands.shared.perform(.redo)
                } else {
                    BrowserEditCommands.shared.perform(.undo)
                }
                return true

            case "a":
                guard !isTextField, !isOptionPressed, !modifiers.contains(.shift) else { return false }
                BrowserEditCommands.shared.perform(.selectAll)
                return true

            case "i":
                guard !isTextField else { return false }
                if !FileInfoPanelController.shared.closeIfVisible() {
                    showGetInfo()
                }
                return true

            default:
                // Command-arrow combinations are browser navigation when
                // Command is chosen as the navigation modifier. They must
                // continue into the arrow-key handling below instead of
                // being swallowed as an unknown menu shortcut.
                break
            }
        }

        // Don't intercept other keys when text field is active
        if isTextField {
            return false
        }

        if event.keyCode == 51 || event.keyCode == 117 {
            guard let action = shortcuts.deletionAction(
                command: isCommandPressed,
                shift: modifiers.contains(.shift),
                option: isOptionPressed,
                control: isControlPressed
            ) else { return true }
            let sources: [URL]
            if searchViewModel.isSearchActive && !searchViewModel.selectedItems.isEmpty {
                sources = searchViewModel.searchResults
                    .filter { searchViewModel.selectedItems.contains($0.id) }.map(\.path)
            } else {
                sources = viewModel.items.filter { viewModel.selectedItems.contains($0.id) }.map(\.path)
            }
            guard !sources.isEmpty else { return true }
            switch action {
            case .moveToTrash: operationCoordinator.moveToTrash(sources)
            case .deletePermanently: operationCoordinator.deletePermanently(sources)
            }
            return true
        }

        // Check if navigation modifier is pressed (for folder navigation)
        let navigationModifierPressed = shortcuts.navigationEnabled && (
            (shortcuts.navigationModifier == .control && isControlPressed) ||
            (shortcuts.navigationModifier == .command && isCommandPressed) ||
            (shortcuts.navigationModifier == .option && isOptionPressed)
        )

        switch event.keyCode {
        // Arrow keys
        case 126: // Up arrow
            if navigationModifierPressed {
                viewModel.navigateToParent()
                return true
            } else if shortcuts.arrowKeysEnabled && !isControlPressed && !isCommandPressed && !isOptionPressed {
                moveSelection(forArrowKeyCode: event.keyCode)
                showSelectionInInfoPanel()
                return true
            }
            return false

        case 125: // Down arrow
            if navigationModifierPressed {
                navigateIntoSelectedFolder()
                return true
            } else if shortcuts.arrowKeysEnabled && !isControlPressed && !isCommandPressed && !isOptionPressed {
                moveSelection(forArrowKeyCode: event.keyCode)
                showSelectionInInfoPanel()
                return true
            }
            return false

        case 123: // Left arrow
            if navigationModifierPressed {
                viewModel.navigateToParent()
                return true
            } else if shortcuts.arrowKeysEnabled && !isControlPressed && !isCommandPressed && !isOptionPressed {
                moveSelection(forArrowKeyCode: event.keyCode)
                showSelectionInInfoPanel()
                return true
            }
            return false

        case 124: // Right arrow
            if navigationModifierPressed {
                navigateIntoSelectedFolder()
                return true
            } else if shortcuts.arrowKeysEnabled && !isControlPressed && !isCommandPressed && !isOptionPressed {
                moveSelection(forArrowKeyCode: event.keyCode)
                showSelectionInInfoPanel()
                return true
            }
            return false

        case 36: // Enter/Return
            if searchViewModel.isSearchActive && !searchViewModel.selectedItems.isEmpty {
                searchViewModel.openSelectedItem(using: viewModel)
            } else {
                viewModel.openSelectedItem()
            }
            return true

        case 53: // Escape
            if searchViewModel.isSearchActive {
                searchViewModel.deactivateSearch()
            } else {
                viewModel.clearSelection()
            }
            return true

        case 49: // Space bar - Quick Look
            if QuickLookManager.shared.isPreviewVisible {
                QuickLookManager.shared.closePreview()
            } else {
                showQuickLook()
            }
            return true

        default:
            return startTypeToSearch(with: event)
        }
    }

    /// Typing a name in a folder starts a search for it.
    ///
    /// Only plain characters count, with or without Shift. Space stays Quick
    /// Look, and Command, Control or Option combinations stay shortcuts.
    /// Characters typed before the search field has focus are appended, so
    /// fast typing loses nothing.
    private func startTypeToSearch(with event: NSEvent) -> Bool {
        guard settingsManager.settings.keyboardShortcuts.searchEnabled,
              viewModel.tagFilterMode == nil,
              viewModel.renamingItem == nil,
              event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
              let typed = event.characters,
              Self.isTypeToSearchText(typed) else { return false }

        if searchViewModel.isSearchActive {
            searchViewModel.searchQuery += typed
        } else {
            searchViewModel.activateSearch()
            searchViewModel.searchQuery = typed
        }
        // The search field may not exist yet, so its own change handler can
        // miss this first character. Start the search here.
        searchViewModel.search(in: viewModel.currentPath)
        return true
    }

    nonisolated static func isTypeToSearchText(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        return text.unicodeScalars.allSatisfy { scalar in
            // Arrow, function and other special keys arrive as characters
            // in the private range U+F700–U+F8FF.
            !CharacterSet.controlCharacters.contains(scalar)
                && !CharacterSet.whitespacesAndNewlines.contains(scalar)
                && !(0xF700...0xF8FF).contains(scalar.value)
        }
    }

    /// Plain arrow keys move the selection; in the grid, up and down move by
    /// one row. Search results take precedence over the folder while shown.
    private func moveSelection(forArrowKeyCode keyCode: UInt16) {
        let columns = calculateGridColumns()
        let isGrid = viewModel.viewMode.mode == .iconGrid
        if searchViewModel.isSearchActive && !searchViewModel.searchResults.isEmpty {
            switch keyCode {
            case 126: isGrid ? searchViewModel.selectItemAbove(columnsPerRow: columns) : searchViewModel.selectPreviousItem()
            case 125: isGrid ? searchViewModel.selectItemBelow(columnsPerRow: columns) : searchViewModel.selectNextItem()
            case 123: searchViewModel.selectPreviousItem()
            case 124: searchViewModel.selectNextItem()
            default: break
            }
        } else {
            switch keyCode {
            case 126: isGrid ? viewModel.selectItemAbove(columnsPerRow: columns) : viewModel.selectPreviousItem()
            case 125: isGrid ? viewModel.selectItemBelow(columnsPerRow: columns) : viewModel.selectNextItem()
            case 123: viewModel.selectPreviousItem()
            case 124: viewModel.selectNextItem()
            default: break
            }
        }
    }

    /// An open Properties panel always describes the selected item.
    private func showSelectionInInfoPanel() {
        guard FileInfoPanelController.shared.isVisible, let item = singleSelectedItem() else { return }
        FileInfoPanelController.shared.update(item: item)
    }

    private func singleSelectedItem() -> FileSystemItem? {
        let selection: [FileSystemItem]
        if searchViewModel.isSearchActive {
            selection = searchViewModel.searchResults.filter { searchViewModel.selectedItems.contains($0.id) }
        } else {
            selection = viewModel.items.filter { viewModel.selectedItems.contains($0.id) }
        }
        return selection.count == 1 ? selection.first : nil
    }

    private func showGetInfo() {
        guard let item = singleSelectedItem() else { return }
        FileInfoPanelController.shared.show(item: item)
    }

    // MARK: - Grid Navigation Helper

    /// Die Spaltenzahl, die das Gitter zuletzt gemeldet hat.
    ///
    /// Wurde früher aus `NSApp.keyWindow.frame`, der gespeicherten
    /// Sidebar-Breite und angenommenen Innenabständen nachgerechnet. Jede
    /// dieser drei Grössen konnte danebenliegen, und schon eine Spalte
    /// Abweichung liess Pfeil hoch/runter schräg springen. Siehe `GridColumns.swift`.
    private func calculateGridColumns() -> Int {
        max(viewModel.gridColumnsPerRow, 1)
    }

    private func navigateIntoSelectedFolder() {
        if searchViewModel.isSearchActive && !searchViewModel.searchQuery.isEmpty {
            let item = searchViewModel.searchResults.first(where: { searchViewModel.selectedItems.contains($0.id) })
                ?? searchViewModel.searchResults.first(where: { $0.type == .folder })
            guard item?.type == .folder, let path = item?.path else { return }
            viewModel.navigate(to: path)
        } else {
            viewModel.navigateIntoSelectedFolder()
        }
    }

    // MARK: - File Operations

    private func showQuickLook() {
        let items: [FileSystemItem]
        let selected: Set<UUID>

        if searchViewModel.isSearchActive && !searchViewModel.selectedItems.isEmpty {
            items = searchViewModel.searchResults
            selected = searchViewModel.selectedItems
        } else {
            items = viewModel.items
            selected = viewModel.selectedItems
        }

        let isSearchPreview = searchViewModel.isSearchActive && !searchViewModel.selectedItems.isEmpty
        let activeID = isSearchPreview
            ? searchViewModel.lastSelectedItem
            : (viewModel.selectedItemID ?? viewModel.lastSelectedItem)
        let startIndex = QuickLookManager.startingPreviewIndex(
            itemIDs: items.map(\.id),
            selectedIDs: selected,
            activeID: activeID
        ) ?? items.indices.first
        guard let startIndex else { return }
        // Capture this before Quick Look becomes the key window. Recalculating from
        // NSApp.keyWindow afterward measures the preview panel and produces a bogus
        // (commonly two-column) vertical navigation offset.
        let quickLookGridColumns = calculateGridColumns()
        QuickLookManager.shared.showPreview(
            for: items,
            startingAt: startIndex,
            selectionDidChange: { index in
                guard items.indices.contains(index) else { return }
                let id = items[index].id
                if isSearchPreview {
                    searchViewModel.selectedItems = [id]
                    searchViewModel.lastSelectedItem = id
                } else {
                    viewModel.selectedItems = [id]
                    viewModel.selectedItemID = id
                    viewModel.lastSelectedItem = id
                }
            },
            navigationTargetForKeyCode: { keyCode in
                let selected = isSearchPreview ? searchViewModel.selectedItems : viewModel.selectedItems
                let activeID = isSearchPreview
                    ? searchViewModel.lastSelectedItem
                    : (viewModel.selectedItemID ?? viewModel.lastSelectedItem)
                guard let current = QuickLookManager.startingPreviewIndex(
                    itemIDs: items.map(\.id),
                    selectedIDs: selected,
                    activeID: activeID
                ),
                      let target = QuickLookManager.browserTargetIndex(
                          current: current,
                          itemCount: items.count,
                          keyCode: keyCode,
                          columnsPerRow: quickLookGridColumns,
                          isGrid: viewModel.viewMode.mode == .iconGrid
                      ) else { return nil }

                return target
            }
        )
    }

    /// Quick Look can move between Folder's generated directory previews and
    /// native file previews without rebuilding the browser view. Observe its
    /// source URL so the browser's green selection always represents the item
    /// the panel is showing.
    private func synchronizeQuickLookSelection(_ url: URL?) {
        guard let url else { return }
        let normalizedURL = url.standardizedFileURL

        if searchViewModel.isSearchActive,
           let item = searchViewModel.searchResults.first(where: {
               $0.path.standardizedFileURL == normalizedURL
           }) {
            searchViewModel.selectedItems = [item.id]
            searchViewModel.lastSelectedItem = item.id
            return
        }

        guard let item = viewModel.items.first(where: {
            $0.path.standardizedFileURL == normalizedURL
        }) else { return }
        viewModel.selectedItems = [item.id]
        viewModel.selectedItemID = item.id
        viewModel.lastSelectedItem = item.id
    }

}

private enum SidebarSplitMetrics {
    static let widthKey = "com.intellilab.folder.sidebarWidth"
    static let defaultWidth: CGFloat = 200
    static let minimumWidth: CGFloat = 160
    static let maximumWidth: CGFloat = 420
    static let minimumDetailWidth: CGFloat = 400
    static let dividerWidth: CGFloat = 8
    static let magneticWidth: CGFloat = 220
    static let magneticRange: CGFloat = 16
    static let expandHysteresis: CGFloat = 40
}

@MainActor
final class SidebarPresentationState: ObservableObject {
    @Published var isCollapsed = false
    @Published var canReveal = true
}

/// AppKit owns divider tracking, so a wide SwiftUI grid is not rebuilt through
/// a SwiftUI drag gesture for every mouse movement.
struct NativeSidebarSplitView<Sidebar: View, Detail: View>: NSViewRepresentable {
    let sidebar: Sidebar
    let detail: Detail
    /// Ob die Sidebar gerade **tatsächlich** zu ist — auch wenn nur das schmale
    /// Fenster sie zugeklappt hat.
    ///
    /// So richtet die Navigationsleiste ihren Abstand nach dem sichtbaren
    /// Zustand und nicht nur nach der letzten Nutzeraktion.
    /// Die Navigationsleiste beobachtet denselben Zustand direkt. Das ist auch
    /// dann aktuell, wenn AppKit die Split-Ansicht ohne SwiftUI-Update ändert.
    let presentation: SidebarPresentationState
    /// Wird hochgezählt, wenn der Nutzer die Sidebar umschalten will.
    ///
    /// Ein Zähler liefert für jeden Klick ein neues Ereignis, auch wenn die
    /// Sidebar zuvor manuell geschlossen oder am Rand aufgezogen wurde.
    let toggleRequest: Int

    func makeCoordinator() -> Coordinator {
        Coordinator(presentation: presentation)
    }

    func makeNSView(context: Context) -> FolderNativeSplitView {
        let splitView = FolderNativeSplitView()
        splitView.isVertical = true
        splitView.dividerStyle = .thin
        splitView.delegate = context.coordinator
        let coordinator = context.coordinator
        splitView.beginSidebarReveal = { [weak coordinator] splitView in
            guard let coordinator else { return false }
            return coordinator.beginRevealDrag(in: splitView)
        }
        splitView.endSidebarReveal = { [weak coordinator] splitView in
            coordinator?.endRevealDrag(in: splitView)
        }
        splitView.windowWidthDidChange = { [weak coordinator] splitView in
            coordinator?.windowWidthDidChange(in: splitView)
        }

        let sidebarHost = NSHostingView(rootView: sidebar)
        let detailHost = NSHostingView(rootView: detail)
        if #available(macOS 13.3, *) {
            // SidebarView reserves exactly one fixed strip for the traffic
            // lights. An additional AppKit safe area doubles that gap and can
            // shift when the window height changes.
            sidebarHost.safeAreaRegions = []
            // The split view creates its own hosting hierarchy. Its detail
            // host must opt out of the titlebar safe area as well; otherwise
            // the navigation bar is pushed down despite the window itself
            // using a full-size content view.
            detailHost.safeAreaRegions = []
        }
        splitView.addSubview(sidebarHost)
        splitView.addSubview(detailHost)

        let saved = CGFloat(ConfigStore.shared.double(forKey: SidebarSplitMetrics.widthKey))
        let initialWidth = saved > 0 ? saved : SidebarSplitMetrics.defaultWidth
        coordinator.rememberSidebarWidth(initialWidth)
        splitView.setPosition(
            min(max(initialWidth, SidebarSplitMetrics.minimumWidth), SidebarSplitMetrics.maximumWidth),
            ofDividerAt: 0
        )
        return splitView
    }

    func updateNSView(_ splitView: FolderNativeSplitView, context: Context) {
        // State changes from the toolbar must reach AppKit even if SwiftUI has
        // replaced one of the generic hosting-view wrappers during an update.
        context.coordinator.publishCollapsedState()
        context.coordinator.handleToggleRequest(toggleRequest, in: splitView)
        guard splitView.subviews.count == 2,
              let sidebarHost = splitView.subviews[0] as? NSHostingView<Sidebar>,
              let detailHost = splitView.subviews[1] as? NSHostingView<Detail> else { return }
        sidebarHost.rootView = sidebar
        detailHost.rootView = detail
    }

    @MainActor
    final class Coordinator: NSObject, NSSplitViewDelegate {
        private let presentation: SidebarPresentationState
        private var pendingSave: DispatchWorkItem?
        private var sidebarIsCollapsedForWindow = false
        private var sidebarIsManuallyCollapsed = false
        private var lastExpandedWidth = SidebarSplitMetrics.defaultWidth

        func rememberSidebarWidth(_ width: CGFloat) {
            lastExpandedWidth = min(max(width, SidebarSplitMetrics.minimumWidth), SidebarSplitMetrics.maximumWidth)
        }

        /// Der Nutzer zieht die Sidebar gerade am zugeklappten Rand auf.
        ///
        /// Solange das läuft, gilt die Regel „schmaler als die halbe
        /// Mindestbreite heisst zu“ nicht. Sonst schnappte die Sidebar bei den
        /// ersten Punkten des Zugs sofort wieder zu und galt danach wieder als
        /// zugeklappt — jede weitere Bewegung lief dann ins Leere.
        private var wirdAufgezogen = false

        init(presentation: SidebarPresentationState) {
            self.presentation = presentation
        }

        private var lastToggleRequest = 0

        /// Ein Klick auf den Umschalter — als **Anforderung**, nicht als Zustand.
        ///
        /// Der Zähler erfasst auch wiederholte Klicks nach einem Randzug.
        /// Den tatsächlichen Zustand verwaltet nur die Aufteilung.
        func handleToggleRequest(_ request: Int, in splitView: NSSplitView) {
            guard request != lastToggleRequest else { return }
            lastToggleRequest = request
            // Erst im nächsten Durchlauf: Der Aufruf kommt aus `updateNSView`,
            // und das Umschalten schreibt in den SwiftUI-Zustand.
            DispatchQueue.main.async { [weak splitView] in
                guard let splitView else { return }
                self.toggleSidebar(in: splitView)
            }
        }

        func toggleSidebar(in splitView: NSSplitView) {
            if isActuallyCollapsed {
                _ = revealManuallyCollapsedSidebar(in: splitView)
            } else {
                collapseSidebar(in: splitView)
            }
        }

        /// `merkeBreite` ist falsch, wenn gerade ein abgebrochenes Aufziehen
        /// zurückgenommen wird: Die schmale Zwischenbreite von zwanzig Punkten
        /// darf die gemerkte Breite nicht ersetzen, sonst öffnet der Knopf die
        /// Sidebar danach als Spalt.
        private func collapseSidebar(in splitView: NSSplitView, merkeBreite: Bool = true) {
            if merkeBreite, let sidebar = splitView.subviews.first, sidebar.frame.width > 0 {
                lastExpandedWidth = sidebar.frame.width
            }
            sidebarIsManuallyCollapsed = true
            splitView.setPosition(0, ofDividerAt: 0)
            publishCollapsedState()
        }

        /// Meldet den tatsächlich sichtbaren Zustand nach oben.
        ///
        /// Bewusst erst im nächsten Durchlauf: Ein Teil der Aufrufe kommt aus
        /// `updateNSView`, also mitten aus dem Aufbau der Ansicht. Wer dort in
        /// den SwiftUI-Zustand schreibt, dessen Änderung wird verworfen.
        ///
        /// Die Meldung geht nur in eine Richtung: von hier zur Oberfläche.
        /// Zurück kommen ausschliesslich Anforderungen.
        func publishCollapsedState() {
            let collapsed = isActuallyCollapsed
            let canReveal = !sidebarIsCollapsedForWindow
            DispatchQueue.main.async {
                if self.presentation.isCollapsed != collapsed {
                    self.presentation.isCollapsed = collapsed
                }
                if self.presentation.canReveal != canReveal {
                    self.presentation.canReveal = canReveal
                }
            }
        }

        private var isActuallyCollapsed: Bool {
            sidebarIsCollapsedForWindow || sidebarIsManuallyCollapsed
        }

        /// Aufklappen auf die gemerkte Breite — für den Knopf in der Leiste.
        func revealManuallyCollapsedSidebar(in splitView: NSSplitView) -> Bool {
            guard isActuallyCollapsed, !sidebarIsCollapsedForWindow else { return false }
            sidebarIsManuallyCollapsed = false
            splitView.setPosition(clamped(lastExpandedWidth, in: splitView), ofDividerAt: 0)
            publishCollapsedState()
            return true
        }

        /// Der Zug am zugeklappten Rand beginnt.
        ///
        /// Hier wird **keine** Breite gesetzt: Die bestimmt allein die Maus,
        /// sonst springt die Sidebar erst auf die gemerkte Breite und fällt im
        /// nächsten Moment auf die Zeigerposition zurück.
        func beginRevealDrag(in splitView: NSSplitView) -> Bool {
            guard isActuallyCollapsed, !sidebarIsCollapsedForWindow else { return false }
            sidebarIsManuallyCollapsed = false
            // Eine zugeklappte Fläche ist ausgeblendet. Bleibt sie das, bewegt
            // der Zug eine unsichtbare Sidebar.
            splitView.subviews.first?.isHidden = false
            wirdAufgezogen = true
            publishCollapsedState()
            return true
        }

        /// Der Zug endet. Weit genug aufgezogen bleibt offen — mindestens auf
        /// der Mindestbreite, damit keine unbrauchbare Spalte stehen bleibt.
        /// Zu wenig gezogen heisst: es war keine Absicht, also wieder zu.
        func endRevealDrag(in splitView: NSSplitView) {
            guard wirdAufgezogen else { return }
            wirdAufgezogen = false
            let breite = splitView.subviews.first?.frame.width ?? 0
            if breite < SidebarSplitMetrics.minimumWidth / 2 {
                collapseSidebar(in: splitView, merkeBreite: false)
                return
            }
            let ziel = clamped(max(breite, SidebarSplitMetrics.minimumWidth), in: splitView)
            lastExpandedWidth = ziel
            splitView.setPosition(ziel, ofDividerAt: 0)
            publishCollapsedState()
        }

        /// Das Fenster kann schmaler sein als die vom SwiftUI-Inhalt
        /// vorgeschlagene Split-View-Breite. Deshalb entscheidet die sichtbare
        /// Fensterbreite, nicht allein `splitView.bounds.width`.
        private func availableWidth(in splitView: NSSplitView) -> CGFloat {
            guard let windowWidth = splitView.window?.contentView?.bounds.width else {
                return splitView.bounds.width
            }
            return min(windowWidth, splitView.bounds.width)
        }

        func windowWidthDidChange(in splitView: NSSplitView) {
            adjustForAvailableWidth(in: splitView)
        }

        func adjustForAvailableWidth(in splitView: NSSplitView) {
            guard let sidebar = splitView.subviews.first, !wirdAufgezogen else { return }
            let available = availableWidth(in: splitView)
            let needed = lastExpandedWidth + SidebarSplitMetrics.dividerWidth
                + SidebarSplitMetrics.minimumDetailWidth

            if available < needed, !sidebarIsCollapsedForWindow {
                if sidebar.frame.width >= SidebarSplitMetrics.minimumWidth {
                    lastExpandedWidth = sidebar.frame.width
                }
                sidebarIsCollapsedForWindow = true
                (splitView as? FolderNativeSplitView)?.allowsSidebarReveal = false
                splitView.setPosition(0, ofDividerAt: 0)
                publishCollapsedState()
                return
            }
            if sidebarIsCollapsedForWindow,
               available >= needed + SidebarSplitMetrics.expandHysteresis {
                sidebarIsCollapsedForWindow = false
                (splitView as? FolderNativeSplitView)?.allowsSidebarReveal = true
                if !sidebarIsManuallyCollapsed {
                    splitView.setPosition(clamped(lastExpandedWidth, in: splitView), ofDividerAt: 0)
                }
                publishCollapsedState()
            }
        }

        func clamped(_ width: CGFloat, in splitView: NSSplitView) -> CGFloat {
            let maximum = min(
                SidebarSplitMetrics.maximumWidth,
                max(SidebarSplitMetrics.minimumWidth, splitView.bounds.width - SidebarSplitMetrics.minimumDetailWidth)
            )
            return min(max(width, SidebarSplitMetrics.minimumWidth), maximum)
        }

        func splitView(
            _ splitView: NSSplitView,
            constrainMinCoordinate proposedMinimumPosition: CGFloat,
            ofSubviewAt dividerIndex: Int
        ) -> CGFloat {
            // Immer 0: sonst blockiert die Mindestbreite die Bewegung schon
            // beim Ziehen, und die Sidebar liesse sich nie zuziehen. Ob eine
            // Position gültig ist, entscheidet `constrainSplitPosition` —
            // entweder zu, oder mindestens so breit wie die Mindestbreite.
            0
        }

        func splitView(
            _ splitView: NSSplitView,
            constrainMaxCoordinate proposedMaximumPosition: CGFloat,
            ofSubviewAt dividerIndex: Int
        ) -> CGFloat {
            clamped(proposedMaximumPosition, in: splitView)
        }

        func splitView(_ splitView: NSSplitView, canCollapseSubview subview: NSView) -> Bool {
            subview == splitView.subviews.first
        }

        func splitView(
            _ splitView: NSSplitView,
            constrainSplitPosition proposedPosition: CGFloat,
            ofSubviewAt dividerIndex: Int
        ) -> CGFloat {
            // Beim Aufziehen folgt die Kante frei der Maus, auch unterhalb der
            // Mindestbreite. Ob daraus ein offener Zustand wird, entscheidet
            // erst das Loslassen.
            if wirdAufgezogen {
                let obereGrenze = clamped(SidebarSplitMetrics.maximumWidth, in: splitView)
                return min(max(proposedPosition, 0), obereGrenze)
            }

            guard !isActuallyCollapsed else { return 0 }

            // Weit genug nach links gezogen heisst zu — und zwar in denselben
            // Zustand, den der Knopf in der Leiste erzeugt. Vorher klebte die
            // Sidebar an ihrer Mindestbreite und liess sich nur ueber den Knopf
            // schliessen.
            if proposedPosition < SidebarSplitMetrics.minimumWidth / 2 {
                return 0
            }

            let constrained = clamped(proposedPosition, in: splitView)
            if abs(constrained - SidebarSplitMetrics.magneticWidth) <= SidebarSplitMetrics.magneticRange {
                return SidebarSplitMetrics.magneticWidth
            }
            return constrained
        }

        func splitView(_ splitView: NSSplitView, shouldAdjustSizeOfSubview view: NSView) -> Bool {
            view != splitView.subviews.first
        }

        func splitViewDidResizeSubviews(_ notification: Notification) {
            guard let splitView = notification.object as? NSSplitView,
                  let sidebar = splitView.subviews.first else { return }

            // Während des Aufziehens ist jede Zwischenbreite gewollt, auch null.
            // Wer hier eingreift, nimmt dem Nutzer den Zug aus der Hand.
            guard !wirdAufgezogen else { return }

            adjustForAvailableWidth(in: splitView)
            if sidebarIsCollapsedForWindow { return }
            // A native divider gesture (for example a double-click on the
            // divider) can collapse the sidebar without passing through the
            // toolbar. Reflect that state so one toolbar click restores it.
            if !sidebarIsCollapsedForWindow,
               sidebar.frame.width < 1,
               !sidebarIsManuallyCollapsed {
                sidebarIsManuallyCollapsed = true
                publishCollapsedState()
                return
            }
            guard !isActuallyCollapsed else { return }

            pendingSave?.cancel()
            let width = sidebar.frame.width
            let save = DispatchWorkItem {
                ConfigStore.shared.set(Double(width), forKey: SidebarSplitMetrics.widthKey)
            }
            pendingSave = save
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: save)
        }
    }
}

final class FolderNativeSplitView: NSSplitView {
    var beginSidebarReveal: ((FolderNativeSplitView) -> Bool)?
    var endSidebarReveal: ((FolderNativeSplitView) -> Void)?
    var windowWidthDidChange: ((FolderNativeSplitView) -> Void)?
    var allowsSidebarReveal = true {
        didSet {
            guard allowsSidebarReveal != oldValue else { return }
            window?.invalidateCursorRects(for: self)
            needsDisplay = true
        }
    }
    nonisolated(unsafe) private var windowResizeObserver: NSObjectProtocol?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let windowResizeObserver {
            NotificationCenter.default.removeObserver(windowResizeObserver)
            self.windowResizeObserver = nil
        }
        guard let window else { return }
        windowResizeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResizeNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.windowWidthDidChange?(self)
            }
        }
        windowWidthDidChange?(self)
    }

    deinit {
        if let windowResizeObserver {
            NotificationCenter.default.removeObserver(windowResizeObserver)
        }
    }

    private var sidebarIsCollapsed: Bool { (subviews.first?.frame.width ?? 0) < 1 }

    /// Der greifbare Rand bei zugeklappter Sidebar.
    ///
    /// Breiter als der Trennbereich selbst, weil dessen acht Punkte mit der
    /// Maus kaum zu treffen sind. Nur solange die Sidebar zu ist — offen
    /// gehört die Fläche wieder dem Inhalt.
    private static let revealZoneWidth: CGFloat = 16

    /// **Konstant.** Eine bewegliche Breite wäre die naheliegende Idee — null,
    /// solange die Sidebar zu ist — und genau das ging schief: Beim Aufklappen
    /// per Knopf stand sie noch auf null, das erste Ziehen fragte sie neu ab,
    /// und die acht Punkte erschienen als Lücke, die vorher nicht da war.
    ///
    /// Unsichtbar wird der Bereich stattdessen über das Zeichnen: bei zugeklappter
    /// Sidebar bekommt er den Grund des Inhalts und ist von dessen Rand nicht zu
    /// unterscheiden. Die Geometrie bleibt dabei in jedem Zustand dieselbe.
    override var dividerThickness: CGFloat { SidebarSplitMetrics.dividerWidth }

    /// Der zugeklappte Rand muss die Maus selbst annehmen. Ohne das landet der
    /// Klick auf der Inhaltsfläche, die dort beginnt, und der Zug kommt nie an.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard sidebarIsCollapsed, allowsSidebarReveal, let superview else { return super.hitTest(point) }
        let lokal = convert(point, from: superview)
        if bounds.contains(lokal), lokal.x <= Self.revealZoneWidth { return self }
        return super.hitTest(point)
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        // Auf und zu wechselt den Zeiger. Ohne diese Ansage behält das Fenster
        // den alten Bereich, bis irgendetwas anderes ihn neu berechnet.
        window?.invalidateCursorRects(for: self)
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        guard sidebarIsCollapsed, allowsSidebarReveal else { return }
        // Der Zeiger sagt, dass hier etwas aufzuziehen ist — dieselbe Ansage,
        // die der offene Trennbereich macht.
        addCursorRect(
            NSRect(x: 0, y: 0, width: Self.revealZoneWidth, height: bounds.height),
            cursor: .resizeRight
        )
    }

    override func mouseDown(with event: NSEvent) {
        let location = convert(event.locationInWindow, from: nil)
        guard sidebarIsCollapsed, allowsSidebarReveal, location.x <= Self.revealZoneWidth,
              let beginSidebarReveal, let window else {
            super.mouseDown(with: event)
            return
        }

        // Ein Klick auf den Rand bleibt ein Klick — aufziehen tut nur der Zug.
        // Danach folgt die Kante der Maus, genau wie beim Zuziehen.
        let startX = location.x
        var ziehtAuf = false
        window.trackEvents(
            matching: [.leftMouseDragged, .leftMouseUp],
            timeout: .greatestFiniteMagnitude,
            mode: .eventTracking
        ) { [weak self] trackedEvent, stop in
            guard let self, let trackedEvent else {
                stop.pointee = true
                return
            }
            if trackedEvent.type == .leftMouseUp {
                if ziehtAuf { self.endSidebarReveal?(self) }
                stop.pointee = true
                return
            }
            let trackedLocation = self.convert(trackedEvent.locationInWindow, from: nil)
            guard ziehtAuf || trackedLocation.x - startX >= 3 else { return }
            if !ziehtAuf {
                guard beginSidebarReveal(self) else {
                    stop.pointee = true
                    return
                }
                ziehtAuf = true
            }
            self.setPosition(trackedLocation.x, ofDividerAt: 0)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        // Bei zugeklappter Sidebar bleibt der Rand leer. Ein Griff dort wäre
        // der einzige sichtbare Rest eines Bereichs, den es gerade nicht gibt.
    }

    /// Zeichnet den Trennbereich vollständig selbst.
    ///
    /// Der Bereich ist acht Punkt breit, damit er sich gut greifen lässt. Wurde
    /// nur eine Linie hineingezeichnet, blieben an seinen beiden Rändern die
    /// Haarlinien stehen, die das System dort setzt — im hellen Erscheinungsbild
    /// sah man deshalb zwei Striche nebeneinander statt einem. Im dunklen fiel
    /// es nicht auf, weil dort alle drei kaum Kontrast haben.
    ///
    /// Deshalb wird die Fläche zuerst gefüllt. Was darunter lag, ist damit weg,
    /// und es bleibt genau eine Trennlinie — die, die wir selbst setzen.
    override func drawDivider(in rect: NSRect) {
        // A closed sidebar keeps one subtle, native grip at the edge. The
        // split view itself owns this state, so the grip cannot remain visible
        // after the sidebar has reopened.
        guard !sidebarIsCollapsed else {
            NSColor.folderBase.setFill()
            rect.fill()
            guard allowsSidebarReveal else { return }
            let grip = NSRect(x: rect.midX - 2, y: rect.midY - 22, width: 4, height: 44)
            NSColor.secondaryLabelColor.withAlphaComponent(0.55).setFill()
            NSBezierPath(roundedRect: grip, xRadius: 2, yRadius: 2).fill()
            return
        }

        NSColor.folderSidebar.setFill()
        rect.fill()

        NSColor.separatorColor.setFill()
        NSRect(x: rect.maxX - 1, y: rect.minY, width: 1, height: rect.height).fill()

        let grip = NSRect(x: rect.midX - 1.5, y: rect.midY - 17, width: 3, height: 34)
        NSColor.secondaryLabelColor.withAlphaComponent(0.55).setFill()
        NSBezierPath(roundedRect: grip, xRadius: 1.5, yRadius: 1.5).fill()
    }
}

private struct FileLoadingStateView: View {
    var body: some View {
        Color.folderBase
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityLabel("Loading folder contents")
    }
}

private struct FileEmptyStateView: View {
    let title: String
    let message: String
    let systemImage: String
    let actionTitle: String
    let action: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 42))
                .foregroundStyle(Color.folderAccent)
                .frame(width: 68, height: 68)
                .background(Color.folderAccent.opacity(0.12), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            Text(title).font(.headline.weight(.semibold))
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button(actionTitle, action: action)
                .buttonStyle(.borderedProminent)
                .tint(.folderAccent)
        }
        .padding(28)
        .background(Color.folderSurface)
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(Color.folderStroke, lineWidth: 1)
        }
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Search Results Views

struct SearchResultsGridView: View {
    @ObservedObject var searchViewModel: SearchViewModel
    @ObservedObject var fileExplorerViewModel: FileExplorerViewModel
    @StateObject private var clipboardManager = ClipboardManager.shared

    private let spacing: CGFloat = GridColumnMath.spacing
    var body: some View {
        GeometryReader { geometry in
            let columnCount = GridColumnMath.columns(
                availableWidth: geometry.size.width,
                itemMinimum: GridColumnMath.itemMinimum(iconSize: fileExplorerViewModel.viewMode.iconSize)
            )
            ScrollView {
                LazyVGrid(columns: GridColumnMath.gridItems(count: columnCount, iconSize: fileExplorerViewModel.viewMode.iconSize), spacing: spacing) {
                    ForEach(Array(searchViewModel.searchResults), id: \.id) { (item: FileSystemItem) in
                        FileGridItem(item: item, isSelected: searchViewModel.isSelected(item), clipboardManager: clipboardManager, isDimmed: false, iconSize: CGFloat(fileExplorerViewModel.viewMode.iconSize))
                            .overlay {
                                Color.clear
                                    .multiFileDrag(
                                        urls: searchViewModel.isSelected(item)
                                            ? searchViewModel.searchResults.filter { searchViewModel.selectedItems.contains($0.id) }.map { $0.path }
                                            : [item.path],
                                        enabled: true,
                                        onSingleClick: { modifiers in handleSearchItemClick(item, modifiers: modifiers) },
                                        onDoubleClick: {
                                            fileExplorerViewModel.openItem(item)
                                        }
                                    )
                            }
                            .contextMenu {
                                FileContextMenu(
                                    item: item,
                                    viewModel: fileExplorerViewModel,
                                    clipboardManager: clipboardManager,
                                    allItems: searchViewModel.searchResults,
                                    selectedItemIDs: searchViewModel.selectedItems,
                                    searchViewModel: searchViewModel
                                )
                            }
                    }
                }
                .padding()
                .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
                .background(
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture {
                            NSApp.keyWindow?.makeFirstResponder(nil)
                            searchViewModel.clearSelection()
                        }
                )
            }
            .onAppear { fileExplorerViewModel.gridColumnsPerRow = columnCount }
            .onChange(of: columnCount) { count in fileExplorerViewModel.gridColumnsPerRow = count }
        }
    }

    private func handleSearchItemClick(
        _ item: FileSystemItem,
        modifiers modifierFlags: NSEvent.ModifierFlags = NSEvent.modifierFlags
    ) {
        NSApp.keyWindow?.makeFirstResponder(nil)

        if modifierFlags.contains(.shift) {
            if let lastSelected = searchViewModel.lastSelectedItem,
               let lastItem = searchViewModel.searchResults.first(where: { $0.id == lastSelected }) {
                searchViewModel.selectRange(from: lastItem, to: item)
            } else {
                searchViewModel.toggleSelection(for: item)
            }
        } else if modifierFlags.contains(.command) {
            searchViewModel.toggleSelection(for: item)
        } else {
            searchViewModel.selectOnly(item)
        }
    }
}

struct SearchResultsListView: View {
    @ObservedObject var searchViewModel: SearchViewModel
    @ObservedObject var fileExplorerViewModel: FileExplorerViewModel
    @StateObject private var clipboardManager = ClipboardManager.shared

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(Array(searchViewModel.searchResults), id: \.id) { (item: FileSystemItem) in
                    FileListRow(item: item, isSelected: searchViewModel.isSelected(item), clipboardManager: clipboardManager, fileExplorerViewModel: fileExplorerViewModel, isDimmed: false)
                        .overlay {
                            Color.clear
                                .multiFileDrag(
                                    urls: searchViewModel.isSelected(item)
                                        ? searchViewModel.searchResults.filter { searchViewModel.selectedItems.contains($0.id) }.map { $0.path }
                                        : [item.path],
                                    enabled: true,
                                    onSingleClick: { modifiers in handleSearchItemClick(item, modifiers: modifiers) },
                                    onDoubleClick: {
                                        fileExplorerViewModel.openItem(item)
                                    }
                                )
                        }
                        .contextMenu {
                            FileContextMenu(
                                item: item,
                                viewModel: fileExplorerViewModel,
                                clipboardManager: clipboardManager,
                                allItems: searchViewModel.searchResults,
                                selectedItemIDs: searchViewModel.selectedItems,
                                searchViewModel: searchViewModel
                            )
                        }
                }
            }
            .padding(.horizontal)
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
            .background(
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture {
                        NSApp.keyWindow?.makeFirstResponder(nil)
                        searchViewModel.clearSelection()
                    }
            )
        }
    }

    private func handleSearchItemClick(
        _ item: FileSystemItem,
        modifiers modifierFlags: NSEvent.ModifierFlags = NSEvent.modifierFlags
    ) {
        NSApp.keyWindow?.makeFirstResponder(nil)

        if modifierFlags.contains(.shift) {
            if let lastSelected = searchViewModel.lastSelectedItem,
               let lastItem = searchViewModel.searchResults.first(where: { $0.id == lastSelected }) {
                searchViewModel.selectRange(from: lastItem, to: item)
            } else {
                searchViewModel.toggleSelection(for: item)
            }
        } else if modifierFlags.contains(.command) {
            searchViewModel.toggleSelection(for: item)
        } else {
            searchViewModel.selectOnly(item)
        }
    }
}

// MARK: - Tag Filter Results Views

struct TagFilterResultsGridView: View {
    @ObservedObject var viewModel: FileExplorerViewModel
    @StateObject private var clipboardManager = ClipboardManager.shared

    private let spacing: CGFloat = 16
    private var columns: [GridItem] {
        [GridItem(.adaptive(minimum: CGFloat(viewModel.viewMode.iconSize + 40)), spacing: spacing)]
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header showing which tag is being filtered
            if let tagColor = viewModel.tagFilterMode {
                HStack {
                    Circle()
                        .fill(Color(hex: tagColor.rawValue))
                        .frame(width: 12, height: 12)
                    Text("\(tagColor.displayName) Tagged Items")
                        .font(.headline)
                    Text("(\(viewModel.tagFilteredItems.count) items)")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .padding(.horizontal)
                .padding(.vertical, 8)

                Divider()
            }

            ZStack {
                // Background tap catcher
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture {
                        viewModel.clearSelection()
                    }

                ScrollView {
                    LazyVGrid(columns: columns, spacing: spacing) {
                        ForEach(Array(viewModel.tagFilteredItems), id: \.id) { (item: FileSystemItem) in
                            FileGridItem(item: item, isSelected: viewModel.isSelected(item), clipboardManager: clipboardManager, isDimmed: false, iconSize: CGFloat(viewModel.viewMode.iconSize))
                                .overlay {
                                    Color.clear.multiFileDrag(
                                        urls: [item.path],
                                        onSingleClick: { modifiers in handleItemClick(item, modifiers: modifiers) },
                                        onDoubleClick: { viewModel.openItem(item) }
                                    )
                                }
                                .contextMenu {
                                    // Die Tag-Ansicht zeigt Dateien aus dem ganzen
                                    // Benutzerordner, nicht den aktuellen Ordner.
                                    // Ohne diese Liste greift das Kontextmenue auf
                                    // den falschen Bestand zu.
                                    FileContextMenu(
                                        item: item,
                                        viewModel: viewModel,
                                        clipboardManager: clipboardManager,
                                        allItems: viewModel.tagFilteredItems,
                                        selectedItemIDs: viewModel.selectedItems
                                    )
                                }
                        }
                    }
                    .padding()
                }
            }
        }
    }

    private func handleItemClick(
        _ item: FileSystemItem,
        modifiers modifierFlags: NSEvent.ModifierFlags = NSEvent.modifierFlags
    ) {

        if modifierFlags.contains(.shift) {
            if let lastSelected = viewModel.lastSelectedItem,
               let lastItem = viewModel.tagFilteredItems.first(where: { $0.id == lastSelected }) {
                // Range selection within tag filtered items
                guard let startIndex = viewModel.tagFilteredItems.firstIndex(where: { $0.id == lastItem.id }),
                      let endIndex = viewModel.tagFilteredItems.firstIndex(where: { $0.id == item.id }) else {
                    return
                }
                let range = startIndex < endIndex ? startIndex...endIndex : endIndex...startIndex
                for index in range {
                    viewModel.selectedItems.insert(viewModel.tagFilteredItems[index].id)
                }
                viewModel.lastSelectedItem = item.id
            } else {
                viewModel.toggleSelection(for: item)
            }
        } else if modifierFlags.contains(.command) {
            viewModel.toggleSelection(for: item)
        } else {
            viewModel.selectOnly(item)
        }
    }
}

struct TagFilterResultsListView: View {
    @ObservedObject var viewModel: FileExplorerViewModel
    @StateObject private var clipboardManager = ClipboardManager.shared

    var body: some View {
        VStack(spacing: 0) {
            // Header showing which tag is being filtered
            if let tagColor = viewModel.tagFilterMode {
                HStack {
                    Circle()
                        .fill(Color(hex: tagColor.rawValue))
                        .frame(width: 12, height: 12)
                    Text("\(tagColor.displayName) Tagged Items")
                        .font(.headline)
                    Text("(\(viewModel.tagFilteredItems.count) items)")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .padding(.horizontal)
                .padding(.vertical, 8)

                Divider()
            }

            ZStack {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture {
                        viewModel.clearSelection()
                    }

                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(viewModel.tagFilteredItems), id: \.id) { (item: FileSystemItem) in
                            FileListRow(item: item, isSelected: viewModel.isSelected(item), clipboardManager: clipboardManager, fileExplorerViewModel: viewModel, isDimmed: false)
                                .overlay {
                                    Color.clear.multiFileDrag(
                                        urls: [item.path],
                                        onSingleClick: { modifiers in handleItemClick(item, modifiers: modifiers) },
                                        onDoubleClick: { viewModel.openItem(item) }
                                    )
                                }
                                .contextMenu {
                                    // Die Tag-Ansicht zeigt Dateien aus dem ganzen
                                    // Benutzerordner, nicht den aktuellen Ordner.
                                    // Ohne diese Liste greift das Kontextmenue auf
                                    // den falschen Bestand zu.
                                    FileContextMenu(
                                        item: item,
                                        viewModel: viewModel,
                                        clipboardManager: clipboardManager,
                                        allItems: viewModel.tagFilteredItems,
                                        selectedItemIDs: viewModel.selectedItems
                                    )
                                }
                        }
                    }
                    .padding(.horizontal)
                }
            }
        }
    }

    private func handleItemClick(
        _ item: FileSystemItem,
        modifiers modifierFlags: NSEvent.ModifierFlags = NSEvent.modifierFlags
    ) {

        if modifierFlags.contains(.shift) {
            if let lastSelected = viewModel.lastSelectedItem,
               let lastItem = viewModel.tagFilteredItems.first(where: { $0.id == lastSelected }) {
                // Range selection within tag filtered items
                guard let startIndex = viewModel.tagFilteredItems.firstIndex(where: { $0.id == lastItem.id }),
                      let endIndex = viewModel.tagFilteredItems.firstIndex(where: { $0.id == item.id }) else {
                    return
                }
                let range = startIndex < endIndex ? startIndex...endIndex : endIndex...startIndex
                for index in range {
                    viewModel.selectedItems.insert(viewModel.tagFilteredItems[index].id)
                }
                viewModel.lastSelectedItem = item.id
            } else {
                viewModel.toggleSelection(for: item)
            }
        } else if modifierFlags.contains(.command) {
            viewModel.toggleSelection(for: item)
        } else {
            viewModel.selectOnly(item)
        }
    }
}
