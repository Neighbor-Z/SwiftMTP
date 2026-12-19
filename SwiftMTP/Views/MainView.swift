import SwiftUI
import Foundation
import AppKit

struct MainView: View {
    @EnvironmentObject private var coordinator: MultiDeviceCoordinator

    @StateObject private var favoritesManager = FavoritesManager()
    @State private var selection: Set<MTPFile.ID> = []
    @State private var isShowingNewFolderDialog = false
    @State private var isShowingRenameDialog = false
    @State private var newFolderName = ""
    @State private var newFileName = ""
    @State private var isShowingDeleteConfirmation = false
    @State private var isShowingDeviceInfo = false
    @State private var searchQuery: String = ""
    @State private var unfilteredFiles: [MTPFile]? = nil
    @State private var isShowingExportReplaceAlert = false
    @State private var pendingExportDestinationURL: URL?
    @State private var pendingExportFiles: [MTPFile] = []
    @State private var replaceSources: [String] = []
    @State private var selectedFavoriteID: UUID? = nil
    @State private var isShowingGoToFolderDialog = false
    @State private var customFolderPath = ""
    @State private var isShowingAISearch = false
    @StateObject private var aiNLSearch = AINaturalLanguageSearchManager()
    @State private var windowID = UUID()
    @State private var isWindowClosed = false
    @ObservedObject private var windowManager = WindowManager.shared
    @State private var registeredWindow: NSWindow?
    // A Boolean toggle can cancel out when multiple manager changes arrive before a render.
    @State private var managerRefreshToken: UInt64 = 0
    /// Reactively resolved manager — updated when coordinator.connectedManagers changes.
    @State private var resolvedManager: MTPManager?
    /// Tracks the bound deviceId for fixed-device windows; migrates automatically if the same
    /// physical device re-enumerates with a different productId after switching USB modes.
    @State private var boundDeviceId: String?

    let deviceId: String?

    private var manager: MTPManager {
        if let resolvedManager { return resolvedManager }
        if let boundDeviceId { return coordinator.manager(for: boundDeviceId) }
        // nil-deviceId window with no auto-resolved device → placeholder
        return coordinator.placeholderManager
    }

    init(deviceId: String? = nil) {
        self.deviceId = deviceId
        _boundDeviceId = State(initialValue: deviceId)
    }

    // AI Analysis State (Persists until app exit)
    @State private var aiHelpResult: String?
    @State private var isAIProcessing = false
    
    // Quick Action (Finder "Send to SwiftMTP") State
    @State private var activeShareRequest: ShareRequest?
    @State private var isSharePickerActive = false
    @State private var selectedShareDeviceID: String?
    @State private var pendingShareTransfer: (
        request: ShareRequest, manager: MTPManager, storageID: String, destination: String, revision: Int
    )?
    @ObservedObject private var quickActionState = QuickActionState.shared

    @EnvironmentObject private var viewModeSettings: ViewModeSettings
    private var viewMode: FileBrowserViewMode { FileBrowserViewMode(rawValue: viewModeSettings.viewModeRaw) ?? .list }

    var selectedFiles: [MTPFile] {
        manager.sortedFiles.filter { selection.contains($0.id) }
    }

    var deleteDialogTitle: String {
        if selectedFiles.count == 1, let first = selectedFiles.first {
            let template = String(localized: "Delete \"%@\"?")
            return String(format: template, first.name)
        }
        let count = selectedFiles.count
        if count == 1 {
            let template = String(localized: "Delete %d item?")
            return String(format: template, count)
        } else {
            let template = String(localized: "Delete %d items?")
            return String(format: template, count)
        }
    }

    private var shareManager: MTPManager {
        if let selectedShareDeviceID {
            return coordinator.manager(for: selectedShareDeviceID)
        }
        return manager.deviceId.isEmpty ? coordinator.manager(for: nil) : manager
    }

    private func presentNextShareRequest() {
        guard windowManager.isShareWindow(id: windowID),
              !isSharePickerActive, pendingShareTransfer == nil else { return }
        guard !quickActionState.requests.isEmpty else {
            windowManager.releaseShareWindow(id: windowID)
            return
        }
        guard !manager.isTransferBusy, !shareManager.isTransferBusy,
              manager.transferReport == nil, shareManager.transferReport == nil,
              registeredWindow?.attachedSheet == nil,
              let request = quickActionState.takeNext() else { return }
        selectedShareDeviceID = nil
        isSharePickerActive = true
        activeShareRequest = request
        windowManager.showMainWindow()
    }

    private func sharePickerDidDismiss() {
        isSharePickerActive = false
        guard !isWindowClosed else { return }
        guard let transfer = pendingShareTransfer else {
            presentNextShareRequest()
            return
        }
        pendingShareTransfer = nil
        let target = transfer.manager
        // A disconnect/reconnect or storage change during dismissal must never
        // send the files to a different device or storage.
        guard coordinator.connectedManagers[target.deviceId] === target,
              target.connectionState.isConnected, !target.isTransferBusy, target.transferReport == nil,
              target.connectionRevision == transfer.revision,
              target.canWrite(to: transfer.destination),
              target.selectedStorage?.id == transfer.storageID else {
            quickActionState.requeue(transfer.request)
            presentNextShareRequest()
            return
        }
        var stack = ["/"]
        var current = ""
        for component in transfer.destination.split(separator: "/") {
            current += "/\(component)"
            stack.append(current)
        }
        target.navigationStack = stack
        // upload acquires its own security scope before the request is released.
        guard target.upload(sourceURLs: transfer.request.urls) else {
            quickActionState.requeue(transfer.request)
            presentNextShareRequest()
            return
        }
        if target !== manager { openDeviceSession(target.deviceId) }
        DispatchQueue.main.async { presentNextShareRequest() }
    }

    var body: some View {
        // Reading managerRefreshToken forces SwiftUI to re-evaluate the body
        // whenever the underlying MTPManager publishes state changes
        // (connectionState, navigationStack, isLoading, files, etc.).
        let _ = managerRefreshToken
        focusedContent
    }

    private var focusedContent: some View {
        notificationContent
            .focusedValue(\.isConnected, manager.connectionState.isConnected)
            .focusedValue(\.canGoBack, manager.canGoBack)
            .focusedValue(\.isTransferActive, manager.isTransferActive)
            .focusedValue(\.isSelectedFilesEmpty, selectedFiles.isEmpty)
            .focusedValue(\.isSingleItemSelected, selectedFiles.count == 1)
            .focusedValue(
                \.isSingleFileSelected, selectedFiles.count == 1 && !selectedFiles[0].isDirectory
            )
            .focusedValue(\.navigateToPathAction, { manager.navigateToPath($0) })
            .focusedValue(\.navigateBackAction, { manager.navigateBack() })
            .focusedValue(\.showFolderPromptAction, { isShowingGoToFolderDialog = true })
            .focusedValue(\.showDeviceInfoAction, { isShowingDeviceInfo = true })
            .focusedValue(\.showNewFolderAction, { isShowingNewFolderDialog = true })
            .focusedValue(\.showRenameAction, showRenameDialog)
            .focusedValue(
                \.showDeleteConfirmationAction, { isShowingDeleteConfirmation = true }
            )
            .focusedValue(\.connectDeviceAction, openNextDeviceSession)
            .focusedValue(\.disconnectDeviceAction, disconnectCurrentDevice)
            .focusedValue(\.openFileAction, postOpenFileAction)
            .focusedValue(\.quickLookAction, postQuickLookAction)
    }

    private var notificationContent: some View {
        alertContent
            .onReceive(quickActionState.$requests) { _ in
                DispatchQueue.main.async { presentNextShareRequest() }
            }
            .onReceive(windowManager.$shareWindowID) { _ in
                DispatchQueue.main.async { presentNextShareRequest() }
            }
            .onReceive(shareManager.$isTransferActive) { _ in
                DispatchQueue.main.async { presentNextShareRequest() }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndSheetNotification)) { notification in
                guard notification.object as? NSWindow === registeredWindow else { return }
                DispatchQueue.main.async { presentNextShareRequest() }
            }
            .onReceive(
                NotificationCenter.default.publisher(
                    for: NSNotification.Name("SwiftMTPImportAction"))
            ) { _ in
                guard NSApp.mainWindow === registeredWindow else { return }
                handleImport()
            }
            .onReceive(
                NotificationCenter.default.publisher(
                    for: NSNotification.Name("SwiftMTPExportAction"))
            ) { notification in
                guard NSApp.mainWindow === registeredWindow else { return }
                if let destinationURL = notification.userInfo?["destinationURL"] as? URL {
                    handleExport(destinationURL: destinationURL, files: selectedFiles)
                }
            }
    }

    private var alertContent: some View {
        lifecycleContent
            .alert("New Folder", isPresented: $isShowingNewFolderDialog) {
                TextField("Folder name", text: $newFolderName)
                Button("Cancel", role: .cancel) {}
                Button("Create", action: createNewFolder)
            } message: {
                Text("Enter a name for the new folder.")
            }
            .alert(String(localized: "Rename"), isPresented: $isShowingRenameDialog) {
                TextField(String(localized: "New Name"), text: $newFileName)
                Button(String(localized: "Cancel"), role: .cancel) {}
                Button(String(localized: "Rename"), action: renameSelectedFile)
            } message: {
                renameAlertMessage
            }
            .alert(
                String(localized: "Replace and merge the existing items?"),
                isPresented: $isShowingExportReplaceAlert
            ) {
                Button(String(localized: "Replace"), action: confirmExportReplace)
                Button("Cancel", role: .cancel) {
                    pendingExportFiles.removeAll()
                    pendingExportDestinationURL = nil
                }
            }
            .confirmationDialog(
                deleteDialogTitle, isPresented: $isShowingDeleteConfirmation,
                titleVisibility: .visible
            ) {
                Button("Delete", role: .destructive, action: deleteSelectedFiles)
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This action cannot be undone.")
            }
            .alert(String(localized: "Operation failed"), isPresented: Binding(
                get: { manager.directoryError != nil && !isSharePickerActive && !manager.isTransferActive && manager.transferReport == nil },
                set: { if !$0 { manager.directoryError = nil } }
            )) {
                Button(String(localized: "OK"), role: .cancel) {}
            } message: {
                Text(manager.directoryError ?? "")
            }
            .alert(String(localized: "Go to Folder"), isPresented: $isShowingGoToFolderDialog) {
                TextField(String(localized: "/path/to/folder"), text: $customFolderPath)
                Button(String(localized: "Cancel"), role: .cancel) { customFolderPath = "" }
                Button(String(localized: "Go"), action: goToCustomFolder)
            } message: {
                Text(String(localized: "Enter the absolute path on the device."))
            }
            .alert(String(localized: "Item Exists"), isPresented: nameConflictAlertBinding) {
                Button(String(localized: "OK"), role: .cancel) {}
            } message: {
                Text(String(localized: "A file or folder with the same name already exists."))
            }
    }

    @ViewBuilder
    private var renameAlertMessage: some View {
        if let file = selectedFiles.first {
            Text(String(format: String(localized: "Enter a new name for \"%@\"."), file.name))
        }
    }

    private var lifecycleContent: some View {
        presentationContent
            .onChange(of: manager.connectionState) { newState in
                if case .disconnected = newState {
                    selection = []
                    searchQuery = ""
                    unfilteredFiles = nil
                }
                if case .error = newState {
                    selection = []
                }
                registerCurrentWindowIfNeeded()
            }
            .onReceive(coordinator.$connectedManagers) { managers in
                resolveSessionManager(using: managers)
            }
            .onReceive(coordinator.$sessionReadinessGeneration) { _ in
                resolveSessionManager(using: coordinator.connectedManagers)
            }
            .onReceive(coordinator.$migratedDeviceIds) { _ in
                resolveSessionManager(using: coordinator.connectedManagers)
            }
            .onReceive(manager.objectWillChange) { _ in managerRefreshToken &+= 1 }
            .onReceive(coordinator.$pendingStorageSelection) { _ in
                consumePendingStorageSelectionIfNeeded()
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) {
                notification in
                guard let window = notification.object as? NSWindow, window === registeredWindow
                else { return }
                isWindowClosed = true
                windowManager.unregister(id: windowID)
                if let request = activeShareRequest ?? pendingShareTransfer?.request {
                    quickActionState.requeue(request)
                }
                activeShareRequest = nil
                pendingShareTransfer = nil
                registeredWindow = nil
                coordinator.unregisterOpenSession(manager.deviceId, window: window)
                DispatchQueue.main.async {
                    if !quickActionState.requests.isEmpty { windowManager.showMainWindow() }
                }
            }
            .onAppear {
                resolveSessionManager(using: coordinator.connectedManagers)
                consumePendingStorageSelectionIfNeeded()
            }
            .onChange(of: searchQuery, perform: handleSearchQueryChange)
            .onChange(of: manager.currentPath) { _ in resetSelectionAndSearch() }
    }

    private var presentationContent: some View {
        mainContent
            .background(
                WindowCaptureView { window in
                    guard !isWindowClosed, registeredWindow !== window else { return }
                    registeredWindow = window
                    windowManager.register(window, id: windowID)
                    registerCurrentWindowIfNeeded()
                    presentNextShareRequest()
                }
            )
            .animation(.easeInOut(duration: 0.18), value: manager.transferProgress != nil)
            .animation(.easeInOut(duration: 0.18), value: manager.isTransferActive)
            .animation(.easeInOut(duration: 0.18), value: isShowingDeviceInfo)
            .sheet(item: $activeShareRequest, onDismiss: sharePickerDidDismiss) { request in
                let target = shareManager
                ShareDestinationPickerView(
                    manager: target,
                    availableDevices: coordinator.availableDevices,
                    onSelectDevice: { id in
                        selectedShareDeviceID = id
                        if coordinator.connectedManagers[id] == nil { coordinator.connectDevice(id) }
                    },
                    pendingURLs: request.urls,
                    onConfirm: { _, destination in
                        guard let storage = target.selectedStorage else { return }
                        pendingShareTransfer = (request, target, storage.id, destination, target.connectionRevision)
                        activeShareRequest = nil
                    },
                    onCancel: { activeShareRequest = nil }
                )
                .id(ObjectIdentifier(target))
                .interactiveDismissDisabled(true)
            }
            .sheet(isPresented: transferOverlayBinding, onDismiss: { presentNextShareRequest() }) {
                Group {
                    if let conflicts = manager.pendingUploadConfirmation {
                        VStack(alignment: .leading, spacing: 16) {
                            Text("Replace and merge the existing items?").font(.headline)
                            ScrollView {
                                Text(verbatim: conflicts.joined(separator: "\n"))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .frame(maxHeight: 200)
                            HStack {
                                Spacer()
                                Button("Cancel", role: .cancel) { manager.resolveUploadConflicts(replace: false) }
                                    .keyboardShortcut(.cancelAction)
                                Button("Replace", role: .destructive) { manager.resolveUploadConflicts(replace: true) }
                            }
                        }
                        .padding(20).frame(width: 460)
                    } else if let confirmation = manager.pendingDownloadConfirmation {
                        VStack(alignment: .leading, spacing: 16) {
                            Text("Download scan incomplete").font(.headline)
                            Text("Some items could not be read. Continue with readable items?")
                            ScrollView {
                                Text(confirmation.issueDetails)
                                    .font(.caption).textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .frame(maxHeight: 200)
                            HStack {
                                Spacer()
                                Button("Cancel", role: .cancel) {
                                    manager.resolveDownloadPreflight(continueDownload: false)
                                }
                                .keyboardShortcut(.cancelAction)
                                Button("Continue") {
                                    manager.resolveDownloadPreflight(continueDownload: true)
                                }
                            }
                        }
                        .padding(20).frame(width: 460)
                    } else if let report = manager.transferReport {
                        VStack(alignment: .leading, spacing: 16) {
                            Text(manager.transferReportTitle).font(.headline)
                            ScrollView {
                                Text(report).textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .frame(maxHeight: 240)
                            HStack {
                                Spacer()
                                Button("OK") { manager.transferReport = nil }
                                    .keyboardShortcut(.defaultAction)
                            }
                        }
                        .padding(20).frame(width: 460)
                    } else {
                        TransferOverlay(
                            stats: manager.transferStats,
                            isPreparing: manager.isTransferActive && (manager.isPreparingDownload || manager.transferStats == nil),
                            preparedFiles: manager.preparedFiles,
                            preparationTotal: manager.preparationTotal,
                            onKeepWaiting: manager.waitingForFinder ? { manager.continueWaitingForFinder() } : nil,
                            onCancel: { manager.cancelTransfer() }
                        )
                    }
                }
                .interactiveDismissDisabled(true)
            }
            .popover(isPresented: $isShowingAISearch) {
                ScrollView {
                    AISearchSuggestionView(
                        aiNLSearch: aiNLSearch,
                        searchQuery: searchQuery,
                        context: manager.lastDirectoryJson,
                        onResult: handleAINLSearchResult
                    )
                }
                .frame(width: 300, height: 80)
                .padding()
            }
            .toolbar { toolbarContent }
    }

    @ViewBuilder
    private var mainContent: some View {
        ZStack {
            contentView
            if isShowingDeviceInfo, let device = manager.connectionState.device {
                DeviceInfoOverlay(
                    device: device,
                    selectedStorage: manager.selectedStorage,
                    aiHelpResult: $aiHelpResult,
                    isAIProcessing: $isAIProcessing,
                    onDismiss: { isShowingDeviceInfo = false }
                )
                .transition(.opacity)
            }
        }
    }

    private var selectedStorageBinding: Binding<MTPStorage?> {
        Binding(
            get: { manager.selectedStorage },
            set: { if let storage = $0 { manager.selectStorage(storage.id) } }
        )
    }

    private var nameConflictAlertBinding: Binding<Bool> {
        Binding(
            get: { manager.isShowingNameConflictAlert },
            set: { manager.isShowingNameConflictAlert = $0 }
        )
    }

    private var transferOverlayBinding: Binding<Bool> {
        Binding(
            get: { (manager.isTransferActive || manager.transferReport != nil) && !isSharePickerActive },
            set: { _ in }
        )
    }

    private func createNewFolder() {
        let name = newFolderName.trimmingCharacters(in: .whitespaces)
        if !name.isEmpty {
            manager.createFolder(named: name)
        }
        newFolderName = ""
    }

    private func renameSelectedFile() {
        let name = newFileName.trimmingCharacters(in: .whitespaces)
        if let file = selectedFiles.first, !name.isEmpty {
            manager.renameFile(file, to: name)
        }
        newFileName = ""
    }

    private func confirmExportReplace() {
        guard let destinationURL = pendingExportDestinationURL else { return }
        guard !pendingExportFiles.isEmpty else { return }
        manager.download(files: pendingExportFiles, destinationURL: destinationURL, replacing: replaceSources)
        pendingExportFiles.removeAll()
        pendingExportDestinationURL = nil
    }

    private func deleteSelectedFiles() {
        manager.deleteFiles(selectedFiles)
        selection = []
    }

    private func goToCustomFolder() {
        let path = customFolderPath.trimmingCharacters(in: .whitespaces)
        if !path.isEmpty {
            manager.navigateToPath(path)
        }
        customFolderPath = ""
    }

    private func handleSearchQueryChange(_ query: String) {
        if query.isEmpty {
            if let original = unfilteredFiles {
                manager.files = original
                unfilteredFiles = nil
            }
        } else {
            if unfilteredFiles == nil {
                unfilteredFiles = manager.files
            }
            manager.files = unfilteredFiles!.filter {
                $0.name.localizedCaseInsensitiveContains(query)
            }
        }
    }

    private func resetSelectionAndSearch() {
        selection = []
        searchQuery = ""
        unfilteredFiles = nil
    }

    private func showRenameDialog() {
        if let first = selectedFiles.first {
            newFileName = first.name
            isShowingRenameDialog = true
        }
    }

    private func openNextDeviceSession() {
        // If our own device isn't connected, connect it first
        if let boundDeviceId, !boundDeviceId.isEmpty, coordinator.connectedManagers[boundDeviceId] == nil {
            coordinator.connectDevice(boundDeviceId)
            return
        }
        if let nextDeviceId = coordinator.nextUnopenedSessionDeviceId(excluding: manager.deviceId) {
            openDeviceSession(nextDeviceId)
        } else if let deviceId = coordinator.nextUnconnectedDeviceId() {
            coordinator.connectDevice(deviceId)
        }
    }

    private func connectCurrentDevice() {
        // Use the effective device ID (could be auto-resolved for nil-deviceId windows)
        let effectiveId = manager.deviceId
        guard !effectiveId.isEmpty else { return }
        coordinator.connectDevice(effectiveId)
    }

    private func disconnectCurrentDevice() {
        coordinator.disconnectDevice(manager.deviceId)
        selection = []
        searchQuery = ""
        unfilteredFiles = nil
    }

    private func postOpenFileAction() {
        NotificationCenter.default.post(
            name: NSNotification.Name("SwiftMTPOpenFileAction"), object: nil)
    }

    private func postQuickLookAction() {
        NotificationCenter.default.post(
            name: NSNotification.Name("SwiftMTPToggleQuickLook"), object: nil)
    }

    @ViewBuilder
    private var contentView: some View {
        if #available(macOS 13.0, *) {
            PersistentNavigationSplitView(window: registeredWindow) {
                SidebarView(
                    manager: manager,
                    selectedStorage: selectedStorageBinding,
                    selectedFavoriteID: $selectedFavoriteID,
                    favoritesManager: favoritesManager,
                    onFavoriteSelected: { item in
                        handleFavoriteTap(item)
                    },
                    onOpenDeviceSession: openDeviceSession
                )
                .navigationSplitViewColumnWidth(min: 200, ideal: 230, max: 280)
            } detail: {
                GeometryReader { geometry in
                    fileBrowserView(safeAreaInsets: geometry.safeAreaInsets)
                        .searchable(text: $searchQuery, placement: .toolbar, prompt: Text("Search")) {
                            Button {
                                isShowingAISearch = true
                            } label: {
                                Label("Search with AI", systemImage: "sparkles")
                            }
                            .disabled(aiNLSearch.isProcessing)
                        }
                        .safeAreaInset(edge: .top, spacing: 0) {
                            if manager.connectionState.isConnected {
                                pathBar(safeAreaInsets: geometry.safeAreaInsets)
                                    .padding(.top, geometry.safeAreaInsets.top)
                            }
                        }
                        .safeAreaInset(edge: .bottom, spacing: 0) {
                            statusBar(safeAreaInsets: geometry.safeAreaInsets)
                        }
                        .ignoresSafeArea(.all)
                }
            }
        } else {
            NavigationView {
                SidebarView(
                    manager: manager,
                    selectedStorage: selectedStorageBinding,
                    selectedFavoriteID: $selectedFavoriteID,
                    favoritesManager: favoritesManager,
                    onFavoriteSelected: { item in
                        handleFavoriteTap(item)
                    },
                    onOpenDeviceSession: openDeviceSession
                )
                .frame(minWidth: 200, idealWidth: 230, maxWidth: 280)

                GeometryReader { geometry in
                    fileBrowserView(safeAreaInsets: geometry.safeAreaInsets)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .searchable(text: $searchQuery, placement: .toolbar, prompt: Text("Search")) {
                            Button {
                                isShowingAISearch = true
                            } label: {
                                Label("Search with AI", systemImage: "sparkles")
                            }
                            .disabled(aiNLSearch.isProcessing)
                        }
                        .safeAreaInset(edge: .top, spacing: 0) {
                            if manager.connectionState.isConnected {
                                pathBar(safeAreaInsets: geometry.safeAreaInsets)
                                    .padding(.top, geometry.safeAreaInsets.top)
                            }
                        }
                        .safeAreaInset(edge: .bottom, spacing: 0) {
                            statusBar(safeAreaInsets: geometry.safeAreaInsets)
                        }
                        .ignoresSafeArea(.all)
                }
            }
            .background(LegacySidebarStateBridge())
        }
    }
    
    @ViewBuilder
    private func fileBrowserView(safeAreaInsets: EdgeInsets) -> some View {
        if viewMode == .icons {
            FileIconView(
                manager: manager,
                selection: $selection,
                onDoubleClick: { file in
                    if file.isDirectory { manager.navigate(to: file) }
                },
                onAddToFavorites: { file in
                    let fullPath = file.path
                    favoritesManager.addFavorite(name: file.name, path: fullPath)
                },
                isPathFavorited: { path in
                    favoritesManager.contains(path: path)
                },
                safeAreaInsets: safeAreaInsets
            )
        } else if viewMode == .gallery {
            FileGalleryView(
                manager: manager,
                selection: $selection,
                onDoubleClick: { file in
                    if file.isDirectory { manager.navigate(to: file) }
                },
                onAddToFavorites: { file in
                    let fullPath = file.path
                    favoritesManager.addFavorite(name: file.name, path: fullPath)
                },
                isPathFavorited: { path in
                    favoritesManager.contains(path: path)
                },
                safeAreaInsets: safeAreaInsets
            )
        } else {
            FileListView(
                manager: manager,
                selection: $selection,
                onDoubleClick: { file in
                    if file.isDirectory { manager.navigate(to: file) }
                },
                onAddToFavorites: { file in
                    let fullPath = file.path
                    favoritesManager.addFavorite(name: file.name, path: fullPath)
                },
                isPathFavorited: { path in
                    favoritesManager.contains(path: path)
                },
                safeAreaInsets: safeAreaInsets
            )
        }
    }

    // MARK: – Path Bar
    private func pathBar(safeAreaInsets: EdgeInsets) -> some View {
        HStack(spacing: 6) {
            if #available(macOS 26.0, *) {
                Spacer()
                    .frame(width: safeAreaInsets.leading)
            }
            
            Button {
                manager.navigateBack()
            } label: {
                Image(systemName: "chevron.backward")
                    .font(.system(size: 11, weight: .semibold))
            }
            .buttonStyle(.plain)
            .help("Enclosing Folder")
            .onHover { isHovering in
                if isHovering {
                    NSCursor.pointingHand.push()
                } else {
                    NSCursor.pop()
                }
            }
            .disabled(!manager.canGoBack)

            PathBarView(navigationStack: manager.navigationStack) { index in
                manager.navigate(toIndex: index)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            Group {
                if #available(macOS 26.0, *) {
                    Color.clear.background(.ultraThinMaterial)
                } else if #available(macOS 13.0, *) {
                    Color.clear.background(.bar)
                } else {
                    Color(nsColor: .windowBackgroundColor)
                }
            }
        )
        .overlay(alignment: .bottom) {
            Divider()
        }
    }

    // MARK: – Status Bar
    private func statusBar(safeAreaInsets: EdgeInsets) -> some View {
        VStack(spacing: 0) {
            Divider()
            HStack {
                if #available(macOS 26.0, *) {
                    Spacer()
                        .frame(width: safeAreaInsets.leading)
                }
                
                Text(statusText)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                if let stats = manager.silentTransferStats {
                    HStack(spacing: 8) {
                        ProgressView(value: stats.overallProgress)
                            .progressViewStyle(.linear)
                            .frame(width: 100)
//                        Text(stats.elapsedTimeString)
//                            .font(.system(size: 10, design: .monospaced))
//                            .foregroundStyle(.secondary)
                        Text(stats.speedString)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                        Text(stats.overallProgress == nil ? stats.totalSentSizeString : stats.remainingTimeString)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                        Text(stats.overallProgress?.formatted(.percent.precision(.fractionLength(0))) ?? "—")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
        }
        .background(
            Group {
                if #available(macOS 26.0, *) {
                    Color.clear.background(.ultraThinMaterial)
                } else if #available(macOS 13.0, *) {
                    Color.clear.background(.bar)
                } else {
                    Color(nsColor: .windowBackgroundColor)
                }
            }
        )
    }

    private var statusText: String {
        if manager.connectionState.device != nil, let warning = manager.capacityWarning { return warning }
        if manager.connectionState.device != nil, let warning = manager.directoryWarning { return warning }
        if manager.silentTransferStats != nil {
            return String(localized: "Preparing preview...")
        }
        if manager.isTransferActive {
            let stats = manager.transferStats
            let filesProgressString = stats?.filesProgressString ?? ""
            return String(localized: "Transferring…") + " " + filesProgressString
        }
        if manager.isLoading { return String(localized: "Loading…") }
        if case .error(let message) = manager.connectionState { return message }

        if !selection.isEmpty {
            let count = selection.count
            if count == 1 {
                let template = String(localized: "%d item selected")
                return String(format: template, count)
            } else {
                let template = String(localized: "%d items selected")
                return String(format: template, count)
            }
        }

        let count = manager.sortedFiles.count
        if count == 1 {
            let template = String(localized: "%d item")
            return String(format: template, count)
        } else {
            let template = String(localized: "%d items")
            return String(format: template, count)
        }
    }

    // MARK: – Toolbar
    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        // Left: connection button
        ToolbarItemGroup(placement: .navigation) {
            // Dedicated side bar button for macOS 12
            if #unavailable(macOS 13.0) {
                Button {
                    NSApp.keyWindow?.firstResponder?.tryToPerform(#selector(NSSplitViewController.toggleSidebar(_:)), with: nil)
                } label: {
                    Label(String(localized: "Toggle Sidebar"), systemImage: "sidebar.leading")
                }
                .help(String(localized: "Toggle Sidebar"))
            }

            // Show connect or disconnect based purely on this window's device state
            // Use manager.deviceId (which may be auto-resolved) instead of the static deviceId
            if manager.connectionState.isConnected {
                Button {
                    disconnectCurrentDevice()
                } label: {
                    Label("Disconnect", systemImage: "cable.connector.slash")
                }
                .help("Disconnect Device")
            } else if !manager.deviceId.isEmpty {
                Button {
                    connectCurrentDevice()
                } label: {
                    Label("Connect Device", systemImage: "cable.connector")
                }
                .help(String(localized: "Connect Device"))
            }
        }

        // Right: file actions
        ToolbarItemGroup(placement: .primaryAction) {
            // View Mode
            Picker("", selection: $viewModeSettings.viewModeRaw) {
                Label(String(localized: "as Icons"), systemImage: "square.grid.2x2").tag(FileBrowserViewMode.icons.rawValue)
                Label(String(localized: "as List"), systemImage: "list.bullet").tag(FileBrowserViewMode.list.rawValue)
                Label(String(localized: "as Gallery"), systemImage: "squares.below.rectangle").tag(FileBrowserViewMode.gallery.rawValue)
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .frame(width: 50)
            .help(String(localized: "Change View"))

            Spacer(minLength: 12)

            // Import
            Button {
                handleImport()
            } label: {
                if #available(macOS 13.0, *) {
                    Label(String(localized: "Import"), systemImage: "iphone.and.arrow.forward.inward")
                } else {
                    Label(String(localized: "Import"), systemImage: "arrow.down.to.line")
                }
            }
            .help(String(localized: "Import files from Mac to device"))
            .disabled(!manager.canModifyDirectory)
            
            // Export
            Button {
                let panel = NSOpenPanel()
                panel.canChooseFiles = false
                panel.canChooseDirectories = true
                panel.prompt = String(localized: "Export Here")
                if panel.runModal() == .OK, let url = panel.url {
                    handleExport(destinationURL: url, files: selectedFiles)
                }
            } label: {
                if #available(macOS 13.0, *) {
                    Label(String(localized: "Export"), systemImage: "iphone.and.arrow.forward.outward")
                } else {
                    Label(String(localized: "Export"), systemImage: "arrow.up.to.line")
                }
            }
            .help(String(localized: "Export selected files to Mac"))
            .disabled(selectedFiles.isEmpty || !manager.connectionState.isConnected || manager.isTransferActive)

            Spacer(minLength: 12)

            // New Folder
            Button {
                isShowingNewFolderDialog = true
            } label: {
                Label("New Folder", systemImage: "folder.badge.plus")
            }
            .help(String(localized: "Create new folder"))
            .disabled(!manager.canModifyDirectory)
            
            // Rename
            Button {
                if let first = selectedFiles.first {
                    newFileName = first.name
                    isShowingRenameDialog = true
                }
            } label: {
                Label("Rename", systemImage: "character.cursor.ibeam")
            }
            .help(String(localized: "Rename"))
            .disabled(!manager.canModifyDirectory || selectedFiles.count != 1)

            // Delete
            Button {
                isShowingDeleteConfirmation = true
            } label: {
                Label("Delete", systemImage: "trash")
            }
            .help(String(localized: "Delete selected items"))
            .disabled(selectedFiles.isEmpty || !manager.canModifyDirectory)

            Spacer(minLength: 12)

            // Device Info
            Button {
                isShowingDeviceInfo = true
            } label: {
                Label(String(localized: "Device Info"), systemImage: "info.circle")
            }
            .help(String(localized: "Show device information"))
            .disabled(!manager.connectionState.isConnected || manager.isTransferActive)
        }
    }

    private func resolveSessionManager(using managers: [String: MTPManager]) {
        let newManager: MTPManager?
        if let currentBoundId = boundDeviceId {
            let effectiveBoundId: String
            if let migratedId = coordinator.migratedDeviceIds[currentBoundId],
               managers[migratedId] != nil || coordinator.availableDevices.contains(where: { $0.id == migratedId }) {
                boundDeviceId = migratedId
                effectiveBoundId = migratedId
            } else {
                effectiveBoundId = currentBoundId
            }
            newManager = managers[effectiveBoundId]
        } else if let current = resolvedManager, !current.deviceId.isEmpty {
            if let live = managers[current.deviceId] {
                // Keep binding while this device remains managed (including user-initiated Disconnect).
                newManager = live
            } else if let migratedId = coordinator.migratedDeviceIds[current.deviceId],
                      let migrated = managers[migratedId] {
                // Same physical device re-enumerated under a new productId/deviceId.
                newManager = migrated
            } else {
                // Previously adopted device was physically removed from USB (or switched out of MTP).
                // Release the stale binding so this window can adopt the next available session cleanly.
                let autoId = coordinator.nextUnopenedSessionDeviceId()
                    ?? managers.keys.sorted().first { !coordinator.hasOpenSession(for: $0) }
                newManager = autoId.flatMap { managers[$0] }
            }
        } else {
            // For nil-deviceId windows, adopt the first available manager
            // regardless of connection state (including error/connecting).
            // This ensures error messages are displayed in the initial window.
            let autoId = coordinator.nextUnopenedSessionDeviceId()
                ?? managers.keys.sorted().first { !coordinator.hasOpenSession(for: $0) }
            newManager = autoId.flatMap { managers[$0] }
        }

        if resolvedManager !== newManager {
            if let oldManager = resolvedManager, !oldManager.deviceId.isEmpty, oldManager.deviceId != newManager?.deviceId {
                coordinator.unregisterOpenSession(oldManager.deviceId, window: registeredWindow)
            }
            resolvedManager = newManager
            selection = []
            searchQuery = ""
            unfilteredFiles = nil
            if let newManager, !newManager.deviceId.isEmpty, let window = registeredWindow {
                coordinator.registerOpenSession(newManager.deviceId, window: window)
                window.title = newManager.deviceDisplayName
            } else if let window = registeredWindow {
                window.title = "SwiftMTP"
            }
        }
        registerCurrentWindowIfNeeded()
    }

    private func registerCurrentWindowIfNeeded() {
        DispatchQueue.main.async {
            guard let window = registeredWindow else { return }
            let id = manager.deviceId
            if !id.isEmpty, coordinator.connectedManagers[id] != nil {
                coordinator.registerOpenSession(id, window: window)
                window.title = manager.deviceDisplayName
            } else {
                coordinator.registerOpenSession("", window: window)
                window.title = "SwiftMTP"
            }
        }
    }

    private func openDeviceSession(_ deviceId: String) {
        if coordinator.focusSession(deviceId) { return }
        guard coordinator.canOpenNewSession(for: deviceId) else { return }
        AppKitWindowManager.shared.openWindow(
            for: deviceId,
            coordinator: coordinator,
            viewModeSettings: viewModeSettings
        )
    }

    private func consumePendingStorageSelectionIfNeeded() {
        guard !manager.deviceId.isEmpty else { return }
        guard let storage = coordinator.consumePendingStorageSelection(for: manager.deviceId) else {
            return
        }
        guard manager.selectedStorage?.id != storage.id || manager.currentPath != "/" else {
            return
        }
        selectedFavoriteID = nil
        manager.selectStorage(storage.id)
    }

    private func handleImport() {
        guard manager.canModifyDirectory else { return }
        let target = manager
        let revision = target.connectionRevision
        let storage = target.selectedStorage?.id
        let path = target.currentPath
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = String(localized: "Import")
        guard panel.runModal() == .OK, target === manager, target.connectionRevision == revision,
              target.selectedStorage?.id == storage, target.currentPath.utf8.elementsEqual(path.utf8) else { return }
        target.upload(sourceURLs: panel.urls)
    }

    private func handleExport(destinationURL: URL, files: [MTPFile]) {
        guard !files.isEmpty else { return }
        replaceSources = MTPManager.existingSources(files, in: destinationURL)
        if !replaceSources.isEmpty {
            pendingExportFiles = files
            pendingExportDestinationURL = destinationURL
            isShowingExportReplaceAlert = true
            return
        }
        manager.download(files: files, destinationURL: destinationURL)
    }

    private func handleFavoriteTap(_ item: FavoriteItem) {
        manager.navigateToPath(item.path)
    }

    // MARK: – AI Natural Language Search Result Handler

    /// Handles the result from the inline AI natural language search.
    /// On success, filters the file list to only show matched names.
    /// On error, the AINLSearchManager already sets `errorMessage` for display.
    private func handleAINLSearchResult(_ result: AINLSearchResult) {
        switch result {
        case .matchedNames(let names):
            let nameSet = Set(names)
            if unfilteredFiles == nil {
                unfilteredFiles = manager.files
            }
            manager.files = unfilteredFiles!.filter { nameSet.contains($0.name) }
        case .error:
            // Error is already displayed via aiNLSearch.errorMessage
            break
        }
    }
}

private enum SidebarVisibilityStore {
    static let userDefaultsKey = "isSidebarCollapsed"

    private static var cachedIsCollapsed: Bool = UserDefaults.standard.bool(forKey: userDefaultsKey)

    static var isCollapsed: Bool {
        get { cachedIsCollapsed }
        set {
            guard cachedIsCollapsed != newValue else { return }
            cachedIsCollapsed = newValue
            UserDefaults.standard.set(newValue, forKey: userDefaultsKey)
        }
    }
}

@available(macOS 13.0, *)
private struct PersistentNavigationSplitView<Sidebar: View, Detail: View>: View {
    @State private var columnVisibility: NavigationSplitViewVisibility
    @State private var isReadyToPersist = false
    let window: NSWindow?
    let sidebar: () -> Sidebar
    let detail: () -> Detail

    init(
        window: NSWindow?,
        @ViewBuilder sidebar: @escaping () -> Sidebar,
        @ViewBuilder detail: @escaping () -> Detail
    ) {
        let isCollapsed = SidebarVisibilityStore.isCollapsed
        _columnVisibility = State(initialValue: isCollapsed ? .detailOnly : .all)
        self.window = window
        self.sidebar = sidebar
        self.detail = detail
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            sidebar()
        } detail: {
            detail()
        }
        .onAppear {
            // Defer persistence by one run-loop turn so transient initial layout
            // passes (before the window settles to its final size) cannot overwrite
            // the stored preference.
            DispatchQueue.main.async {
                isReadyToPersist = true
            }
        }
        .onChange(of: columnVisibility) { newValue in
            guard isReadyToPersist else { return }
            SidebarVisibilityStore.isCollapsed = (newValue == .detailOnly)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { notification in
            guard isReadyToPersist,
                  let closingWindow = notification.object as? NSWindow,
                  let window,
                  closingWindow === window,
                  NSApp.mainWindow === window
            else { return }
            SidebarVisibilityStore.isCollapsed = (columnVisibility == .detailOnly)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            guard isReadyToPersist else { return }
            if window == nil || NSApp.mainWindow == nil || NSApp.mainWindow === window {
                SidebarVisibilityStore.isCollapsed = (columnVisibility == .detailOnly)
            }
        }
    }
}

private struct LegacySidebarStateBridge: NSViewRepresentable {
    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            context.coordinator.attachIfNeeded(from: view)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            context.coordinator.attachIfNeeded(from: nsView)
        }
    }

    final class Coordinator {
        private weak var observedSplitViewController: NSSplitViewController?
        private var collapseObservation: NSKeyValueObservation?
        private var terminateObserver: NSObjectProtocol?
        private var isApplyingInitialState = false

        deinit {
            collapseObservation?.invalidate()
            if let terminateObserver {
                NotificationCenter.default.removeObserver(terminateObserver)
            }
        }

        func attachIfNeeded(from view: NSView) {
            guard let window = view.window,
                  let splitView = Self.findSplitView(in: window.contentView),
                  let controller = splitView.delegate as? NSSplitViewController,
                  let sidebarItem = controller.splitViewItems.first
            else { return }

            guard observedSplitViewController !== controller else { return }
            observedSplitViewController = controller
            collapseObservation?.invalidate()

            isApplyingInitialState = true
            let shouldCollapse = SidebarVisibilityStore.isCollapsed
            if sidebarItem.isCollapsed != shouldCollapse {
                sidebarItem.isCollapsed = shouldCollapse
            }
            isApplyingInitialState = false

            collapseObservation = sidebarItem.observe(\.isCollapsed, options: [.new]) { [weak self] _, change in
                guard let self, !self.isApplyingInitialState, let isCollapsed = change.newValue else { return }
                SidebarVisibilityStore.isCollapsed = isCollapsed
            }

            if terminateObserver == nil {
                terminateObserver = NotificationCenter.default.addObserver(
                    forName: NSApplication.willTerminateNotification,
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                    guard let self,
                          let controller = self.observedSplitViewController,
                          let sidebarItem = controller.splitViewItems.first
                    else { return }
                    let controllerWindow = controller.view.window
                    if controllerWindow == nil || NSApp.mainWindow == nil || NSApp.mainWindow === controllerWindow {
                        SidebarVisibilityStore.isCollapsed = sidebarItem.isCollapsed
                    }
                }
            }
        }

        private static func findSplitView(in view: NSView?) -> NSSplitView? {
            guard let view else { return nil }
            if let splitView = view as? NSSplitView { return splitView }
            for subview in view.subviews {
                if let found = findSplitView(in: subview) { return found }
            }
            return nil
        }
    }
}

private struct WindowCaptureView: NSViewRepresentable {
    let onWindowChange: (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            if let window = view.window {
                onWindowChange(window)
            }
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            if let window = nsView.window {
                onWindowChange(window)
            }
        }
    }
}

// MARK: – Device Info Overlay
private struct DeviceInfoOverlay: View {
    let device: MTPDevice
    let selectedStorage: MTPStorage?
    @Binding var aiHelpResult: String?
    @Binding var isAIProcessing: Bool
    let onDismiss: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.25)
                .ignoresSafeArea()
                .onTapGesture { onDismiss() }

            VStack(alignment: .leading, spacing: 0) {
                // Header
                HStack {
                    Image(systemName: "smartphone")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text("Device Information")
                        .font(.system(size: 15, weight: .semibold))
                }
                .padding(.horizontal, 20)
                .padding(.top, 16)
                .padding(.bottom, 12)

                Divider()
                    .padding(.horizontal, 20)

                // Info rows
                VStack(alignment: .leading, spacing: 0) {
                    InfoRow(label: String(localized: "Manufacturer"), value: device.manufacturer.isEmpty ? "-" : device.manufacturer)
                    InfoRow(label: String(localized: "Device Model"), value: device.name)
                    InfoRow(label: String(localized: "Protocol"), value: device.usbLinkDescription)
                    if let storage = selectedStorage {
                        InfoRow(label: String(localized: "Storage"), value: storage.name)
                        InfoRow(label: String(localized: "Free Space"), value: storage.displayFreeSpace)
                        InfoRow(label: String(localized: "Total Space"), value: storage.displayTotalSpace)
                    }
                }
                .padding(.vertical, 6)
                
                if let result = aiHelpResult {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Image(systemName: "sparkles")
                                .foregroundStyle(.purple)
                            Text("AI Analysis")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(.secondary)
                        }
                        Text(result)
                            .font(.system(size: 12))
                            .lineSpacing(4)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                        Text("*AI can make mistakes. Please double check the facts.")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .background(Color.purple.opacity(0.05))
                    .cornerRadius(8)
                    .frame(width: 320)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 12)
                }

                Divider()
                    .padding(.horizontal, 20)

                // Footer button
                HStack {
                    Spacer()
                    Button(String(localized: "Close")) {
                        onDismiss()
                    }
                    .keyboardShortcut(.escape, modifiers: [])
                    Button {
                        isAIProcessing = true
                        Task {
                            let aiManager = AIManager()
                            let query = "Manufacturer: \(device.manufacturer), Model: \(device.name), Current Protocol: \(device.usbLinkDescription)"
                            let result = await aiManager.sendOneOffRequest(query: query)
                            await MainActor.run {
                                withAnimation {
                                    aiHelpResult = result
                                    isAIProcessing = false
                                }
                            }
                        }
                    } label: {
                        if isAIProcessing {
                            ProgressView().controlSize(.small)
                                .frame(width: 50)
                        } else {
                            Text(String(localized: "AI Analysis"))
                        }
                    }
                    .disabled(isAIProcessing)
                    Spacer()
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
            }
            .frame(width: 360)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(nsColor: .windowBackgroundColor))
                    .shadow(radius: 16, y: 4)
            )
        }
    }
}

// MARK: - AI Search Suggestion View

struct AISearchSuggestionView: View {
    @ObservedObject var aiNLSearch: AINaturalLanguageSearchManager
    let searchQuery: String
    let context: String
    let onResult: (AINLSearchResult) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if aiNLSearch.isProcessing {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Thinking…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } else if aiNLSearch.isSuccess {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text("Done")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            if let error = aiNLSearch.errorMessage {
                HStack(spacing: 6) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.red)
                    Text(error)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
        }
        .onAppear {
            aiNLSearch.search(
                query: searchQuery,
                context: context,
                completion: onResult
            )
        }
    }
}

private struct InfoRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(width: 110, alignment: .trailing)
            Text(value)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.primary)
                .textSelection(.enabled)
            Spacer()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
    }
}

private struct TransferOverlay: View {
    let stats: TransferStatistics?
    let isPreparing: Bool
    var preparedFiles = 0
    var preparationTotal: Int?
    var onKeepWaiting: (() -> Void)? = nil
    var onCancel: (() -> Void)? = nil

    private var preparationFraction: Double? {
        guard let preparationTotal, preparationTotal > 0, preparedFiles > 0 else { return nil }
        return min(1, Double(preparedFiles) / Double(preparationTotal))
    }

    private var currentFileName: String {
        if onKeepWaiting != nil { return String(localized: "Waiting for Finder…") }
        if isPreparing {
            return String(localized: "Preparing transfer…")
        }
        return stats?.currentFileName ?? ""
    }

    private var filesProgressText: String {
        guard isPreparing else { return stats?.filesProgressString ?? "" }
        guard preparedFiles > 0 else { return " " }
        if let preparationTotal {
            return String(format: String(localized: "%d of %d files"), preparedFiles, preparationTotal)
        }
        return String(format: String(localized: "%lld files scanned"), Int64(preparedFiles))
    }

    private var speedText: String {
        isPreparing ? " " : (stats?.speedString ?? "")
    }

    private var totalSentText: String {
        isPreparing ? "" : "\(stats?.totalSentSizeString ?? "")/\(stats?.totalSizeString ?? "") - "
    }

    private var remainingTimeText: String {
        if isPreparing {
            return " \(String(localized: "--"))"
        }
        return " \(stats?.remainingTimeString ?? "")"
    }

    private var progressText: String {
        if isPreparing {
            return preparationFraction?.formatted(.percent.precision(.fractionLength(0))) ?? "—"
        }
        guard let progress = stats?.overallProgress else { return "—" }
        return progress.formatted(.percent.precision(.fractionLength(0)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(currentFileName)
                .font(.system(size: 13, weight: .medium))
            if let onKeepWaiting {
                HStack {
                    Text("The transfer will end if Finder sends no more files.")
                    Button("Keep Waiting", action: onKeepWaiting)
                }
                .font(.caption)
                .frame(width: 360)
            }
                
            HStack(spacing: 8) {
                Group {
                    ProgressView(value: isPreparing ? preparationFraction : stats?.overallProgress)
                        .progressViewStyle(.linear)
                }
                .frame(width: 336)
                
                if let onCancel {
                    Button {
                        onCancel()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "Cancel Transfer"))
                }
            }
            
            HStack(spacing: 8) {
                Text(filesProgressText)
                    .font(.system(size: 11, weight: .semibold))
                Spacer()
                Text(speedText)
                    .font(.system(size: 10, design: .monospaced))
            }
            .foregroundStyle(.secondary)
            .frame(width: 360)

//            if !isPreparing, let stats {
//                Text(String(localized: "Elapsed: ") + stats.elapsedTimeString)
//                    .font(.system(size: 10)).foregroundStyle(.secondary)
//            }

            HStack(spacing: 0) {
                Text(totalSentText)
                    .font(.system(size: 11))
                Text("Remaining:", tableName: "Localizable")
                    .font(.system(size: 10, weight: .semibold))
                Text(remainingTimeText)
                    .font(.system(size: 10))
                Spacer()
                Text(progressText)
                    .font(.system(size: 10, design: .monospaced))
                    .frame(alignment: .trailing)
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .frame(width: 360)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
    }
}

#Preview("中文") {
    let viewModeSettings = ViewModeSettings()
    MainView()
        .environment(\.locale, Locale(identifier: "zh-Hans"))
        .environmentObject(viewModeSettings)
}

#Preview("English") {
    let viewModeSettings = ViewModeSettings()
    MainView()
        .environment(\.locale, Locale(identifier: "en"))
        .environmentObject(viewModeSettings)
}

#Preview("日本語") {
    let viewModeSettings = ViewModeSettings()
    MainView()
        .environment(\.locale, Locale(identifier: "ja"))
        .environmentObject(viewModeSettings)
}

#Preview("Espanal") {
    let viewModeSettings = ViewModeSettings()
    MainView()
        .environment(\.locale, Locale(identifier: "es"))
        .environmentObject(viewModeSettings)
}

#Preview("TransferOverlay") {
    let mockProgress30: TransferStatistics = {
        let mockData = TransferProgressData(
            fullPath: "/storage/emulated/0/DCIM/Camera/VID_20250330_123456.mp4",
            name: "VID_20250330_123456.mp4",
            elapsedTime: 45_000,        // 45 seconds
            speed: 12.5,                // 12.5 MB/s
            totalFiles: 150,
            totalDirectories: 10,
            filesSent: 45,
            filesSentProgress: 30.0,
            activeFileSize: TransferSizeInfo(total: 524_288_000, sent: 157_286_400, progress: 30.0),
            bulkFileSize: TransferSizeInfo(total: 1_073_741_824, sent: 322_122_547, progress: 30.0),
            status: "transferring"
        )
        return TransferStatistics(progressData: mockData)
    }()
    TransferOverlay(stats: mockProgress30, isPreparing: false, onCancel: {})
}

#Preview("QuickLook Overlay - Prompt") {
    QuickLookOverlayView(
        state: .prompt(MTPFile.mock[6]),
        onLoadPreview: {}
    )
}

#Preview("QuickLook Overlay - Loading") {
    QuickLookOverlayView(
        state: .loading,
        onLoadPreview: {}
    )
}

#Preview("Settings") {
    SettingsView()
}

#Preview("AI Disclaimer") {
    ZStack {
        Color.gray.opacity(0.2).ignoresSafeArea()
        AIDisclaimerView(
            onAccept: {},
            onCancel: {}
        )
        .background(Color(nsColor: .windowBackgroundColor))
        .cornerRadius(12)
        .shadow(radius: 10)
    }
}

#Preview("AI Features Intro") {
    ZStack {
        Color.gray.opacity(0.2).ignoresSafeArea()
        AIFeaturesIntroView()
            .background(Color(nsColor: .windowBackgroundColor))
            .cornerRadius(12)
            .shadow(radius: 10)
    }
}
