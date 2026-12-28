import SwiftUI
import AppKit

/// Owns the original URLs (including their sandbox extensions) until the picker
/// is cancelled or MTPManager has acquired its own access for the transfer.
final class ShareRequest: Identifiable {
    let id = UUID()
    let urls: [URL]
    private let scopedURLs: [URL]

    init(urls: [URL]) {
        self.urls = urls
        scopedURLs = urls.filter { $0.startAccessingSecurityScopedResource() }
    }

    deinit {
        scopedURLs.forEach { $0.stopAccessingSecurityScopedResource() }
    }
}

/// A queue survives cold launch and periods without a main window. Repeated
/// shares must not replace the files in an already visible picker.
final class QuickActionState: ObservableObject {
    static let shared = QuickActionState()
    @Published private(set) var requests: [ShareRequest] = []

    func enqueue(_ urls: [URL]) {
        let files = urls.filter(\.isFileURL)
        guard !files.isEmpty else { return }
        requests.append(ShareRequest(urls: files))
    }

    func requeue(_ request: ShareRequest) {
        requests.insert(request, at: 0)
    }

    func takeNext() -> ShareRequest? {
        guard !requests.isEmpty else { return nil }
        return requests.removeFirst()
    }
}

class AppDelegate: NSObject, NSApplicationDelegate {
    private var terminationTimeout: Timer?

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()
        if #available(macOS 27.3, *) {
            TransferLiveActivityController.shared.removeOrphanedActivities()
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        if #available(macOS 27.3, *) {
            TransferLiveActivityController.shared.retryStartIfNeeded()
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard #available(macOS 27.3, *) else { return .terminateNow }
        guard terminationTimeout == nil else { return .terminateLater }
        let tasks = TransferLiveActivityController.shared.prepareForTermination()
        guard !tasks.isEmpty else { return .terminateNow }

        // AppKit waits in modal panel mode. A stalled ActivityKit service must not block Quit.
        let timeout = Timer(timeInterval: 2, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.finishTermination() }
        }
        terminationTimeout = timeout
        RunLoop.main.add(timeout, forMode: .modalPanel)
        RunLoop.main.add(timeout, forMode: .common)
        Task { @MainActor [weak self] in
            for task in tasks { await task.value }
            self?.finishTermination()
        }
        return .terminateLater
    }

    @MainActor private func finishTermination() {
        guard let timeout = terminationTimeout else { return }
        terminationTimeout = nil
        timeout.invalidate()
        NSApp.reply(toApplicationShouldTerminate: true)
    }

    /// Launch Services delivers these URLs with the user's file access grant.
    /// Do not convert them to paths and reconstruct URLs before using them.
    func application(_ application: NSApplication, open urls: [URL]) {
        var remainingURLs: [URL] = []
        for url in urls {
            if #available(macOS 27.3, *),
               MainActor.assumeIsolated({ TransferActivityCancellation.handleURL(url) }) {
                continue
            }
            remainingURLs.append(url)
        }
        if !remainingURLs.isEmpty {
            receiveSharedFiles(remainingURLs)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        WindowManager.shared.showMainWindow()
        return false
    }

    @objc func sendToSwiftMTP(_ pboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        // readObjects preserves the pasteboard's sandbox access information.
        let urls = pboard.readObjects(forClasses: [NSURL.self],
                                     options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        receiveSharedFiles(urls)
    }

    private func receiveSharedFiles(_ urls: [URL]) {
        guard urls.contains(where: \.isFileURL) else { return }
        QuickActionState.shared.enqueue(urls)
        WindowManager.shared.showMainWindow()
    }

}

@main
struct SwiftMTPApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    
    init() {
        let coordinator = MultiDeviceCoordinator()
        let viewModeSettings = ViewModeSettings()
        _coordinator = StateObject(wrappedValue: coordinator)
        _viewModeSettings = StateObject(wrappedValue: viewModeSettings)
        coordinator.viewModeSettings = viewModeSettings

        // Sharing and Dock reopen can need a window before any MainView appears.
        // Create it through AppKit; the system retains ownership of Cmd-N.
        WindowManager.shared.installCreateWindowAction {
            AppKitWindowManager.shared.openWindow(
                for: nil, coordinator: coordinator, viewModeSettings: viewModeSettings
            )
            return true
        }
    }

    @StateObject private var coordinator: MultiDeviceCoordinator
    @StateObject private var viewModeSettings: ViewModeSettings

    var body: some Scene {
        WindowGroup {
            MainView(deviceId: nil)
                .environmentObject(viewModeSettings)
                .environmentObject(coordinator)
        }
        // AppDelegate routes shared files through WindowManager, which reuses
        // an existing MainView and creates one only when none is registered.
        // Prevent SwiftUI from also creating a scene for the same file event.
        .handlesExternalEvents(matching: [])
        .commands {
            AppMenuCommands(viewModeSettings: viewModeSettings)
        }
        //.defaultSize(width: 900, height: 600)
        
        Settings {
            SettingsView()
        }
        .handlesExternalEvents(matching: [])
    }
}

// Keep focused menu state in Commands so focus updates do not rebuild the app scene.
private struct AppMenuCommands: Commands {
    @ObservedObject var viewModeSettings: ViewModeSettings

    @FocusedValue(\.isConnected) var isConnected
    @FocusedValue(\.isTransferActive) var isTransferActive
    @FocusedValue(\.isSelectedFilesEmpty) var isSelectedFilesEmpty
    @FocusedValue(\.isSingleFileSelected) var isSingleFileSelected
    @FocusedValue(\.showDeviceInfoAction) var showDeviceInfoAction
    @FocusedValue(\.showNewFolderAction) var showNewFolderAction
    @FocusedValue(\.showRenameAction) var showRenameAction
    @FocusedValue(\.showDeleteConfirmationAction) var showDeleteConfirmationAction
    @FocusedValue(\.connectDeviceAction) var connectDeviceAction
    @FocusedValue(\.disconnectDeviceAction) var disconnectDeviceAction
    @FocusedValue(\.isSingleItemSelected) var isSingleItemSelected
    @FocusedValue(\.openFileAction) var openFileAction
    @FocusedValue(\.quickLookAction) var quickLookAction

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button { showNewFolderAction?() } label: { Label("New Folder", systemImage: "folder.badge.plus") }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(isConnected != true || isTransferActive == true)
            Button { openFileAction?() } label: { Label("Open", systemImage: "arrow.up.forward.app") }
                .keyboardShortcut("o", modifiers: [.command])
                .disabled(isConnected != true || isTransferActive == true || isSingleItemSelected != true)
            Button { showRenameAction?() } label: { Label("Rename", systemImage: "character.cursor.ibeam") }
                .disabled(isConnected != true || isTransferActive == true || isSingleItemSelected != true)
            Button { quickLookAction?() } label: { Label("Quick Look", systemImage: "eye") }
                .keyboardShortcut("y", modifiers: [.command])
                .disabled(isConnected != true || isTransferActive == true || isSingleItemSelected != true)
            Button { showDeleteConfirmationAction?() } label: { Label("Delete", systemImage: "trash") }
                .keyboardShortcut(.delete, modifiers: [.command])
                .disabled(isConnected != true || isTransferActive == true || isSelectedFilesEmpty == true)
                .labelStyle(.titleAndIcon)
            
            Divider()
            
            if isConnected == true {
                Button { disconnectDeviceAction?() } label: { Label("Disconnect Device", systemImage: "cable.connector.slash") }
                    .keyboardShortcut("e", modifiers: [.command])
                    .disabled(isTransferActive == true)
                    .labelStyle(.titleAndIcon)
            } else {
                Button { connectDeviceAction?() } label: { Label("Connect Device", systemImage: "cable.connector") }
                    .keyboardShortcut("k", modifiers: [.command])
                    .disabled(isConnected == true)
                    .labelStyle(.titleAndIcon)
            }
            Button { showDeviceInfoAction?() } label: { Label("Device Info", systemImage: "info.circle") }
                .keyboardShortcut("i", modifiers: [.command])
                .disabled(isConnected != true || isTransferActive == true)
                .labelStyle(.titleAndIcon)
            
            Divider()
            
            Button { handleImportAction() } label: { Label("Import", systemImage: "iphone.and.arrow.forward.inward") }
                .keyboardShortcut("i", modifiers: [.command, .shift])
                .disabled(isConnected != true || isTransferActive == true)
                .labelStyle(.titleAndIcon)
            Button { handleExportAction() } label: { Label("Export", systemImage: "iphone.and.arrow.forward.outward") }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(isConnected != true || isTransferActive == true || isSelectedFilesEmpty == true)
                .labelStyle(.titleAndIcon)
            
            Divider()
            
            Button(String(localized: "Export CLI Usage Guide")) {
                exportCLIUsageAction()
            }
            
            Button(String(localized: "Clear Preview Cache")) {
                clearCacheAction()
            }
        }
        
        GoMenuCommands()
        
        SidebarCommands()

        CommandGroup(before: .toolbar) {
            Toggle(isOn: Binding(
                get: { viewModeSettings.viewModeRaw == FileBrowserViewMode.icons.rawValue },
                set: { if $0 { viewModeSettings.viewModeRaw = FileBrowserViewMode.icons.rawValue } }
            )) {
                Label(String(localized: "as Icons"), systemImage: "square.grid.2x2")
                    .labelStyle(.titleAndIcon)
            }
            .keyboardShortcut("1", modifiers: .command)

            Toggle(isOn: Binding(
                get: { viewModeSettings.viewModeRaw == FileBrowserViewMode.list.rawValue },
                set: { if $0 { viewModeSettings.viewModeRaw = FileBrowserViewMode.list.rawValue } }
            )) {
                Label(String(localized: "as List"), systemImage: "list.bullet")
                    .labelStyle(.titleAndIcon)
            }
            .keyboardShortcut("2", modifiers: .command)

            Toggle(isOn: Binding(
                get: { viewModeSettings.viewModeRaw == FileBrowserViewMode.gallery.rawValue },
                set: { if $0 { viewModeSettings.viewModeRaw = FileBrowserViewMode.gallery.rawValue } }
            )) {
                Label(String(localized: "as Gallery"), systemImage: "squares.below.rectangle")
                    .labelStyle(.titleAndIcon)
            }
            .keyboardShortcut("4", modifiers: .command)

            Divider()
        }
    }

    private func handleImportAction() {
        NotificationCenter.default.post(name: NSNotification.Name("SwiftMTPImportAction"), object: nil)
    }

    private func handleExportAction() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.prompt = String(localized: "Export Here")
        if panel.runModal() == .OK, let url = panel.url {
            // Post notification to trigger export in MainView
            let userInfo: [String: Any] = ["destinationURL": url]
            NotificationCenter.default.post(name: NSNotification.Name("SwiftMTPExportAction"), object: nil, userInfo: userInfo)
        }
    }

    private func exportCLIUsageAction() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "CLI_USAGE.md"
        panel.prompt = String(localized: "Export")
        
        if panel.runModal() == .OK, let destinationURL = panel.url {
            if let sourceURL = Bundle.main.url(forResource: "CLI_USAGE", withExtension: "md") {
                do {
                    if FileManager.default.fileExists(atPath: destinationURL.path) {
                        try FileManager.default.removeItem(at: destinationURL)
                    }
                    try FileManager.default.copyItem(at: sourceURL, to: destinationURL)
                } catch {
                    let alert = NSAlert()
                    alert.messageText = String(localized: "Export Failed")
                    alert.informativeText = error.localizedDescription
                    alert.alertStyle = .critical
                    alert.addButton(withTitle: "OK")
                    alert.runModal()
                }
            } else {
                let alert = NSAlert()
                alert.messageText = String(localized: "Export Failed")
                alert.informativeText = String(localized: "Could not find CLI_USAGE.md in the application bundle.")
                alert.alertStyle = .critical
                alert.addButton(withTitle: "OK")
                alert.runModal()
            }
        }
    }

    private func clearCacheAction() {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("SwiftMTP_QuickLook")
        var size: Int64 = 0
        if let enumerator = FileManager.default.enumerator(at: tempDir, includingPropertiesForKeys: [.fileSizeKey]) {
            for case let fileURL as URL in enumerator {
                if let attrs = try? fileURL.resourceValues(forKeys: [.fileSizeKey]), let fileSize = attrs.fileSize {
                    size += Int64(fileSize)
                }
            }
        }
        
        let sizeMB = Double(size) / 1000.0 / 1000.0
        let alert = NSAlert()
        alert.messageText = String(localized: "Clear Preview Cache")
        alert.informativeText = String(format: String(localized: "Current preview cache size is %.2f MB. Are you sure you want to clear it?"), sizeMB)
        alert.addButton(withTitle: String(localized: "Clear"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        
        if alert.runModal() == .alertFirstButtonReturn {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }
}

struct GoMenuCommands: Commands {
    @FocusedValue(\.isConnected) var isConnected
    @FocusedValue(\.canGoBack) var canGoBack
    @FocusedValue(\.navigateToPathAction) var navigateToPathAction
    @FocusedValue(\.navigateBackAction) var navigateBackAction
    @FocusedValue(\.showFolderPromptAction) var showFolderPromptAction
    
    var body: some Commands {
        CommandMenu(String(localized: "Go")) {
            Button { navigateBackAction?()} label: { Label("Enclosing Folder", systemImage: "arrow.up.folder") }
                .keyboardShortcut(.upArrow, modifiers: [.command])
                .disabled(canGoBack != true)
                
            Divider()
            
            Button { navigateToPathAction?("/DCIM") } label: { Label("Photos", systemImage: "photo.on.rectangle") }
                .disabled(isConnected != true)
                .labelStyle(.titleAndIcon)
            Button { navigateToPathAction?("/Download") } label: { Label("Downloads", systemImage: "arrow.down.circle") }
                .keyboardShortcut("l", modifiers: [.command, .option])
                .disabled(isConnected != true)
                .labelStyle(.titleAndIcon)
                
            Divider()
            
            Button { showFolderPromptAction?() } label: { Label("Go to Folder...", systemImage: "arrow.forward.folder") }
                .keyboardShortcut("g", modifiers: [.command, .shift])
                .disabled(isConnected != true)
        }
    }
}

struct IsConnectedFocusedKey: FocusedValueKey { typealias Value = Bool }
struct CanGoBackFocusedKey: FocusedValueKey { typealias Value = Bool }
struct IsTransferActiveFocusedKey: FocusedValueKey { typealias Value = Bool }
struct IsSelectedFilesEmptyFocusedKey: FocusedValueKey { typealias Value = Bool }
struct IsSingleFileSelectedFocusedKey: FocusedValueKey { typealias Value = Bool }
struct NavigateToPathActionFocusedKey: FocusedValueKey { typealias Value = (String) -> Void }
struct NavigateBackActionFocusedKey: FocusedValueKey { typealias Value = () -> Void }
struct ShowFolderPromptActionFocusedKey: FocusedValueKey { typealias Value = () -> Void }
struct ShowDeviceInfoActionFocusedKey: FocusedValueKey { typealias Value = () -> Void }
struct ShowNewFolderActionFocusedKey: FocusedValueKey { typealias Value = () -> Void }
struct ShowRenameActionFocusedKey: FocusedValueKey { typealias Value = () -> Void }
struct ShowDeleteConfirmationActionFocusedKey: FocusedValueKey { typealias Value = () -> Void }
struct ConnectDeviceActionFocusedKey: FocusedValueKey { typealias Value = () -> Void }
struct DisconnectDeviceActionFocusedKey: FocusedValueKey { typealias Value = () -> Void }
struct IsSingleItemSelectedFocusedKey: FocusedValueKey { typealias Value = Bool }
struct OpenFileActionFocusedKey: FocusedValueKey { typealias Value = () -> Void }
struct QuickLookActionFocusedKey: FocusedValueKey { typealias Value = () -> Void }

extension FocusedValues {
    var isConnected: Bool? {
        get { self[IsConnectedFocusedKey.self] }
        set { self[IsConnectedFocusedKey.self] = newValue }
    }
    var canGoBack: Bool? {
        get { self[CanGoBackFocusedKey.self] }
        set { self[CanGoBackFocusedKey.self] = newValue }
    }
    var isTransferActive: Bool? {
        get { self[IsTransferActiveFocusedKey.self] }
        set { self[IsTransferActiveFocusedKey.self] = newValue }
    }
    var isSelectedFilesEmpty: Bool? {
        get { self[IsSelectedFilesEmptyFocusedKey.self] }
        set { self[IsSelectedFilesEmptyFocusedKey.self] = newValue }
    }
    var isSingleFileSelected: Bool? {
        get { self[IsSingleFileSelectedFocusedKey.self] }
        set { self[IsSingleFileSelectedFocusedKey.self] = newValue }
    }
    var navigateToPathAction: ((String) -> Void)? {
        get { self[NavigateToPathActionFocusedKey.self] }
        set { self[NavigateToPathActionFocusedKey.self] = newValue }
    }
    var navigateBackAction: (() -> Void)? {
        get { self[NavigateBackActionFocusedKey.self] }
        set { self[NavigateBackActionFocusedKey.self] = newValue }
    }
    var showFolderPromptAction: (() -> Void)? {
        get { self[ShowFolderPromptActionFocusedKey.self] }
        set { self[ShowFolderPromptActionFocusedKey.self] = newValue }
    }
    var showDeviceInfoAction: (() -> Void)? {
        get { self[ShowDeviceInfoActionFocusedKey.self] }
        set { self[ShowDeviceInfoActionFocusedKey.self] = newValue }
    }
    var showNewFolderAction: (() -> Void)? {
        get { self[ShowNewFolderActionFocusedKey.self] }
        set { self[ShowNewFolderActionFocusedKey.self] = newValue }
    }
    var showRenameAction: (() -> Void)? {
        get { self[ShowRenameActionFocusedKey.self] }
        set { self[ShowRenameActionFocusedKey.self] = newValue }
    }
    var showDeleteConfirmationAction: (() -> Void)? {
        get { self[ShowDeleteConfirmationActionFocusedKey.self] }
        set { self[ShowDeleteConfirmationActionFocusedKey.self] = newValue }
    }
    var connectDeviceAction: (() -> Void)? {
        get { self[ConnectDeviceActionFocusedKey.self] }
        set { self[ConnectDeviceActionFocusedKey.self] = newValue }
    }
    var disconnectDeviceAction: (() -> Void)? {
        get { self[DisconnectDeviceActionFocusedKey.self] }
        set { self[DisconnectDeviceActionFocusedKey.self] = newValue }
    }
    var isSingleItemSelected: Bool? {
        get { self[IsSingleItemSelectedFocusedKey.self] }
        set { self[IsSingleItemSelectedFocusedKey.self] = newValue }
    }
    var openFileAction: (() -> Void)? {
        get { self[OpenFileActionFocusedKey.self] }
        set { self[OpenFileActionFocusedKey.self] = newValue }
    }
    var quickLookAction: (() -> Void)? {
        get { self[QuickLookActionFocusedKey.self] }
        set { self[QuickLookActionFocusedKey.self] = newValue }
    }
}

/// Registers only MainView windows, including AppKit device tabs. Sharing has
/// one owner at a time; Settings and sheets can never consume the queue.
final class WindowManager: ObservableObject {
    static let shared = WindowManager()
    @Published private(set) var shareWindowID: UUID?
    private var windows: [UUID: NSWindow] = [:]
    private var createWindow: (() -> Bool)?
    private var isCreatingWindow = false
    private var needsMainWindow = false

    func installCreateWindowAction(_ action: @escaping () -> Bool) {
        createWindow = action
        if needsMainWindow { showMainWindow() }
    }

    func register(_ window: NSWindow, id: UUID) {
        windows[id] = window
        isCreatingWindow = false
        if needsMainWindow { showMainWindow() }
    }

    func unregister(id: UUID) {
        windows.removeValue(forKey: id)
        if shareWindowID == id { shareWindowID = nil }
    }

    func isShareWindow(id: UUID) -> Bool {
        windows[id] != nil && shareWindowID == id
    }

    func releaseShareWindow(id: UUID) {
        if shareWindowID == id { shareWindowID = nil }
    }

    func showMainWindow() {
        needsMainWindow = true
        let preferred = shareWindowID.flatMap { windows[$0] }
            ?? NSApp.orderedWindows.first { candidate in
                windows.values.contains { $0 === candidate }
            }
            ?? windows.values.first
        if let window = preferred, let id = windows.first(where: { $0.value === window })?.key {
            needsMainWindow = false
            if !QuickActionState.shared.requests.isEmpty { shareWindowID = id }
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        guard !isCreatingWindow, let createWindow else { return }
        isCreatingWindow = true
        if !createWindow() { isCreatingWindow = false }
    }
}
