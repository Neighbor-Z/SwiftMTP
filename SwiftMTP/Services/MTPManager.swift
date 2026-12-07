import Foundation
import Combine
import AppKit
import UserNotifications

/// Manages MTP device communication.
final class MTPManager: ObservableObject {
    
    // MARK: – Published State
    @Published var connectionState: ConnectionState = .disconnected
    @Published var files: [MTPFile] = []
    @Published var navigationStack: [String] = []
    @Published var selectedStorage: MTPStorage? = nil
    @Published var isLoading: Bool = false
    @Published var transferProgress: Double? = nil
    @Published var transferStats: TransferStatistics? = nil
    @Published var silentTransferStats: TransferStatistics? = nil
    @Published var errorMessage: String? = nil
    @Published private(set) var isTransferActive: Bool = false
    @Published var isShowingNameConflictAlert: Bool = false
    @Published private(set) var pendingDownloadConfirmation: TransferResult?
    @Published var transferReport: String?
    @Published private(set) var transferReportTitle = String(localized: "Download incomplete")
    @Published private(set) var capacityWarning: String?
    @Published var directoryWarning: String?
    @Published var lastDirectoryJson: String = ""
    
    /// The deviceId this manager is scoped to. Set once at init, never changes.
    let deviceId: String
    
    /// Display name derived from cached device info after initialization.
    var deviceDisplayName: String {
        cachedDeviceInfo?.name ?? deviceId
    }
    
    var isTransferBusy: Bool { hasTransferOperation }
    var connectionRevision: Int { connectionGeneration }
    var isConnectionBusy: Bool { operation == .initializing || operation == .fetchingStorages || operation == .disposing }
    /// Invoked when an active MTP operation discovers that the device disconnected unexpectedly.
    var onUnexpectedDisconnect: ((String) -> Void)?
    private var canStartOperation: Bool { connectionState.isConnected && (operation == .none || operation == .walking) }
    private enum RequestChannel { case operation, capacity, cancel }
    private var requestIDs: [RequestChannel: String] = [:]
    private var sessionID = UUID().uuidString
    private var disconnectAfterConnect = false
    private var cancellationRequested = false
    private var pendingStorageID: String?

    /// Resolve current storage metadata by ID; callers must not replace it with a stale snapshot.
    func selectStorage(_ id: String) {
        guard canStartOperation, let storage = connectionState.device?.storages.first(where: { $0.id == id }) else { return }
        selectedStorage = storage
        navigationStack = ["/"]
        loadFiles(at: "/")
    }

    var currentPath: String { navigationStack.last ?? "/" }
    var canGoBack: Bool { navigationStack.count > 1 }
    
    var sortedFiles: [MTPFile] {
        files.sorted {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory && !$1.isDirectory }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    func hasConflictingItems(for sourceURLs: [URL]) -> Bool {
        guard !sourceURLs.isEmpty else { return false }
        let existingNames = Set(files.map { $0.name })
        for url in sourceURLs {
            if existingNames.contains(url.lastPathComponent) {
                return true
            }
        }
        return false
    }
    
    // MARK: – Gomtp routing (C callbacks cannot capture Swift context)
    private enum Operation {
        case none
        case initializing
        case fetchingStorages
        case walking
        case deleting
        case makingDirectory
        case renaming
        case uploading
        case downloading
        case silentDownloading
        case disposing
    }

    private var operation: Operation = .none
    private var downloadRequestJSON: String?
    private var downloadRetryConfirmed = false
    private var hasTransferOperation: Bool {
        operation == .downloading || operation == .silentDownloading || operation == .uploading
    }
    private var transferCompletion: ((Error?) -> Void)?
    private var scopedSourceURLs: [URL] = []
    private var scopedDestinationURL: URL?
    private var connectionGeneration = 0
    private var capacityRefreshContext: (deviceID: String, generation: Int)?
    private var capacityRefreshRequested = false
    private var reconnectAfterDispose = false
    private var cachedDeviceInfo: (name: String, manufacturer: String)? = nil
    private var pendingNavigationPath: String? = nil
    
    // MARK: – Promise Downloads (for multi-select drag-drop)
    private let promiseQueueLock = DispatchQueue(label: "app.swiftmtp.promise-queue", attributes: [])
    private var promiseDownloadBatch: [(file: MTPFile, destination: URL, completion: (Error?) -> Void)] = []
    private var promiseBatchTimer: Timer?
    private var isProcessingPromiseBatch: Bool = false
    
    // MARK: – USB Monitor (kept for USB protocol detection only)
    private var usbMonitor: USBMonitor?
    
    
    // MARK: – Registry-Based Callback Routing
    /// Thread-safe registry: deviceId → weak manager reference.
    /// Callbacks parse `deviceId` from Go JSON envelope and dispatch to the correct instance.
    private static var managerRegistry: [String: WeakManagerRef] = [:]
    private static let registryLock = NSLock()
    
    private struct WeakManagerRef {
        weak var value: MTPManager?
    }
    
    private static func route(_ jsonPtr: UnsafeMutablePointer<CChar>?,
                              channel: RequestChannel = .operation,
                              to handler: @escaping (MTPManager, String) -> Void) {
        guard let jsonPtr else { return }
        let json = String(cString: jsonPtr)
        guard let envelope = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              let id = envelope["deviceId"] as? String,
              let manager = manager(for: id),
              let requestID = envelope["requestId"] as? String else { return }
        DispatchQueue.main.async { [weak manager] in
            guard let manager, Self.manager(for: id) === manager,
                  manager.requestIDs[channel] == requestID else { return }
            handler(manager, json)
        }
    }

    /// Look up the manager for a given deviceId.
    private static func manager(for deviceId: String) -> MTPManager? {
        registryLock.lock()
        let ref = managerRegistry[deviceId]
        registryLock.unlock()
        return ref?.value
    }
    
    private enum CallbackRouter {
        static let done: GomtpOnCbResult = { ptr in
            MTPManager.route(ptr) { $0.handleDone(jsonString: $1) }
        }
        // A late directory callback must not be interpreted as transfer completion.
        static let walkDone: GomtpOnCbResult = { ptr in
            MTPManager.route(ptr) { manager, json in
                guard manager.operation == .walking else { return }
                manager.handleDone(jsonString: json)
            }
        }
        static let transferDone: GomtpOnCbResult = { ptr in
            MTPManager.route(ptr) { manager, json in
                guard manager.hasTransferOperation else { return }
                manager.handleDone(jsonString: json)
            }
        }
        static let preprocess: GomtpOnCbResult = { _ in }
        static let ignore: GomtpOnCbResult = { _ in }
        static let progress: GomtpOnCbResult = { ptr in
            MTPManager.route(ptr) { $0.handleProgress(jsonString: $1) }
        }
        static let capacityDone: GomtpOnCbResult = { ptr in
            MTPManager.route(ptr, channel: .capacity) { $0.handleCapacityRefresh($1) }
        }
        static let cancelDone: GomtpOnCbResult = { ptr in
            MTPManager.route(ptr, channel: .cancel) { $0.handleCancelDone(jsonString: $1) }
        }
    }

    init(deviceId: String) {
        self.deviceId = deviceId
        
        // Register in the global registry for callback routing
        Self.registryLock.lock()
        Self.managerRegistry[deviceId] = WeakManagerRef(value: self)
        Self.registryLock.unlock()
        
        // USB monitor for protocol detection only (not hotplug)
        self.usbMonitor = USBMonitor()
    }
    
    deinit {
        // Unregister from callback routing
        Self.registryLock.lock()
        if Self.managerRegistry[deviceId]?.value == nil || Self.managerRegistry[deviceId]?.value === self {
            Self.managerRegistry.removeValue(forKey: deviceId)
        }
        Self.registryLock.unlock()
        
        usbMonitor?.stopMonitoring()
        usbMonitor = nil
    }
    
    // MARK: – Callback handlers
    private func handlePreprocess(jsonPtr: UnsafeMutablePointer<CChar>?) {
        // Currently unused by the Swift UI.
        _ = jsonPtr
    }
    
    private func handleProgress(jsonString: String) {
        guard hasTransferOperation, pendingDownloadConfirmation == nil else { return }
        let (errorString, dataAny) = parseEnvelope(jsonString)
        // The done callback owns cleanup and the final error/partial-result report.
        guard errorString == nil, let dataAny,
              let progressData = decodeFullTransferProgress(from: dataAny) else { return }
        let stats = TransferStatistics(progressData: progressData)
        if operation == .silentDownloading {
            silentTransferStats = stats
        } else {
            transferStats = stats
            transferProgress = stats.overallProgress
        }
    }
    
    // handleDeviceListDone removed — now handled by MultiDeviceCoordinator.
    
    private func handleDone(jsonString: String) {
        if disconnectAfterConnect && (operation == .initializing || operation == .fetchingStorages) {
            let reconnect = reconnectAfterDispose
            disconnectAfterConnect = false
            operation = .none
            disconnectDevice()
            reconnectAfterDispose = reconnect
            return
        }
        if (operation == .downloading || operation == .silentDownloading),
           !downloadRetryConfirmed, downloadRequestJSON != nil,
           let result = try? JSONDecoder().decode(TransferResult.self, from: Data(jsonString.utf8)),
           result.requiresDownloadConfirmation {
            pendingDownloadConfirmation = result
            if cancellationRequested { resolveDownloadPreflight(continueDownload: false); return }
            transferStats = nil
            silentTransferStats = nil
            transferProgress = nil
            isTransferActive = true
            return // Keep the request, destination access and completion until the user decides.
        }
        switch operation {
        case .initializing:
            if let errorString = parseEnvelopeErrorOnly(jsonString) {
                do {
                    if ErrorStringLocalizer.isDeviceDisconnectedError(errorString) {
                        self.handleDeviceDisconnected()
                    } else {
                        let localizedError = ErrorStringLocalizer.localize(errorString)
                        self.connectionState = .error(localizedError)
                        self.errorMessage = localizedError
                    }
                }
                operation = .none
                return
            }
            
            // Extract device info from the Initialize response
            if let dataAny = parseEnvelopeData(jsonString),
               let deviceInfo = parseDeviceInfo(dataAny) {
                self.cachedDeviceInfo = deviceInfo
            }
            
            operation = .fetchingStorages
            let fetchStoragesInput: [String: Any] = ["deviceId": self.deviceId]
            if let fetchJson = self.requestJSON(fetchStoragesInput) {
                DispatchQueue.global(qos: .userInitiated).async {
                    fetchJson.withCString { ptr in
                        GomtpFetchStorages(ptr, CallbackRouter.done)
                    }
                }
            }
            
        case .fetchingStorages:
            if let errorString = parseEnvelopeErrorOnly(jsonString) {
                if ErrorStringLocalizer.isDeviceDisconnectedError(errorString) {
                    self.handleDeviceDisconnected()
                } else {
                    let localizedError = ErrorStringLocalizer.localize(errorString)
                    self.connectionState = .error(localizedError)
                    self.errorMessage = localizedError
                    self.disposeStaleBackendSession()
                }
                operation = .none
                return
            }
            
            guard let dataAny = parseEnvelopeData(jsonString) else {
                do {
                    let localizedError = String(localized: "Invalid storages payload")
                    self.connectionState = .error(localizedError)
                    self.disposeStaleBackendSession()
                }
                operation = .none
                return
            }
            
            let storages = parseStorages(dataAny)
            guard let first = storages.first else {
                do {
                    let localizedError = String(localized: "No storages found")
                    self.connectionState = .error(localizedError)
                    self.errorMessage = localizedError
                    self.disposeStaleBackendSession()
                }
                operation = .none
                return
            }
            
            // Use cached device info from initialization, or fallback to defaults
            let deviceName = self.cachedDeviceInfo?.name ?? "MTP Device"
            let deviceManufacturer = self.cachedDeviceInfo?.manufacturer ?? ""
            
            let detectedUSB: USBMonitor.USBDetectionResult = self.usbMonitor?.detectCurrentUSBProtocol(
                productHint: deviceName,
                manufacturerHint: deviceManufacturer
            )
                ?? (protocolName: "Unknown", speedMbps: 0, maxSpeedBytesPerSecond: 42_000_000)
            let usbProtocol = self.mapUSBProtocol(from: detectedUSB.protocolName)
            
            let device = MTPDevice(
                id: self.deviceId,
                name: deviceName,
                manufacturer: deviceManufacturer,
                storages: storages,
                usbProtocol: usbProtocol,
                usbSpeedMbps: detectedUSB.speedMbps,
                maxSpeedBytesPerSecond: detectedUSB.maxSpeedBytesPerSecond
            )
            operation = .none
            do {
                self.isLoading = true
                self.connectionState = .connected(device)
                let restored = self.pendingStorageID.flatMap { id in storages.first(where: { $0.id == id }) }
                let canRestorePath = self.pendingStorageID == nil || restored != nil
                self.selectedStorage = restored ?? first
                self.pendingStorageID = nil
                if let pendingPath = self.pendingNavigationPath, canRestorePath {
                    self.pendingNavigationPath = nil
                    self.navigateToPath(pendingPath)
                } else {
                    self.pendingNavigationPath = nil
                    self.navigationStack = ["/"]
                    self.loadFiles(at: "/")
                }
            }
            
        case .walking:
            // Check if this walk was superseded by a newer directory request.
            // The Go backend returns errorType="ErrorWalkCancelled" when it detects
            // that a newer Walk has been queued. In that case, silently ignore this
            // result — the newer Walk's callback will update the UI.
            let envelope = try? JSONSerialization.jsonObject(with: Data(jsonString.utf8)) as? [String: Any]
            let errorType = envelope?["errorType"] as? String
            if errorType == "ErrorWalkCancelled" { return }
            let partial = envelope?["complete"] as? Bool == false
            let warning = partial ? envelope?["error"] as? String : nil

            if !partial, let errorString = parseEnvelopeErrorOnly(jsonString) {
                do {
                    if ErrorStringLocalizer.isDeviceDisconnectedError(errorString) {
                        self.handleDeviceDisconnected()
                    } else {
                        self.isLoading = false
                        let localizedError = ErrorStringLocalizer.localize(errorString)
                        self.connectionState = .error(localizedError)
                        self.errorMessage = localizedError
                    }
                }
                operation = .none
                return
            }

            do {
                self.lastDirectoryJson = jsonString
            }
            
            guard let filesAny = parseEnvelopeData(jsonString) else {
                do { self.isLoading = false }
                operation = .none
                return
            }
            
            let filesData = dataFromAny(filesAny)
            if filesData.isEmpty {
                // e.g. empty directory listing: gomtp typically returns `data: []`.
                do {
                    self.files = []
                    self.isLoading = false
                }
                operation = .none
                return
            }
            guard let decoded = try? JSONDecoder().decode([GomtpWalkFileInfo].self, from: filesData) else {
                do { self.isLoading = false }
                operation = .none
                return
            }
            
            let mappedFiles: [MTPFile] = decoded.map { fi in
                MTPFile(
                    id: String(fi.objectId),
                    name: fi.name,
                    size: fi.size,
                    sizeKnown: fi.sizeKnown ?? true,
                    dateModified: MTPFile.parseModificationDate(fi.dateAdded) ?? Date(),
                    isDirectory: fi.isFolder,
                    path: fi.path,
                    extension_: fi.extension_
                )
            }
            
            do {
                self.directoryWarning = warning
                self.files = mappedFiles
                self.isLoading = false
            }
            operation = .none
            
        case .deleting, .makingDirectory, .renaming:
            operation = .none
            if let errorString = parseEnvelopeErrorOnly(jsonString) {
                if ErrorStringLocalizer.isDeviceDisconnectedError(errorString) {
                    handleDeviceDisconnected()
                } else {
                    // A failed batch can still have deleted/created some items.
                    transferReportTitle = String(localized: "Operation failed")
                    transferReport = ErrorStringLocalizer.localize(errorString)
                    refreshStorageCapacity()
                    loadFiles(at: currentPath)
                }
                return
            }
            refreshStorageCapacity()
            loadFiles(at: currentPath)

        case .silentDownloading, .downloading, .uploading:
            let completedOp = operation
            let errorString = parseEnvelopeErrorOnly(jsonString)
            let result = try? JSONDecoder().decode(TransferResult.self, from: Data(jsonString.utf8))
            operation = .none
            isTransferActive = false
            transferProgress = nil
            transferStats = nil
            silentTransferStats = nil
            finishTransferCompletion(errorString: errorString)

            if let errorString {
                if ErrorStringLocalizer.isDeviceDisconnectedError(errorString) {
                    handleDeviceDisconnected()
                } else if ErrorStringLocalizer.isTransferCancelledError(errorString) {
                    errorMessage = ErrorStringLocalizer.localize(errorString)
                    reconnectAndRestore(to: currentPath)
                } else if ErrorStringLocalizer.isFatalUSBOrSessionError(errorString) {
                    if completedOp != .uploading {
                        transferReportTitle = String(localized: "Download incomplete")
                        transferReport = result?.failureSummary ?? ErrorStringLocalizer.localize(errorString)
                    } else {
                        transferReportTitle = String(localized: "Upload incomplete")
                        transferReport = ErrorStringLocalizer.localize(errorString)
                    }
                    reconnectAndRestore(to: currentPath)
                } else if completedOp != .uploading {
                    // A partial download must remain an error, even if some files succeeded.
                    transferReportTitle = String(localized: "Download incomplete")
                    transferReport = result?.failureSummary ?? ErrorStringLocalizer.localize(errorString)
                } else {
                    transferReportTitle = String(localized: "Upload incomplete")
                    transferReport = ErrorStringLocalizer.localize(errorString)
                    refreshStorageCapacity()
                    loadFiles(at: currentPath)
                }
                return
            }

            guard completedOp != .silentDownloading else { return }
            if completedOp == .uploading { refreshStorageCapacity() }
            loadFiles(at: currentPath)
            if !NSApplication.shared.isActive {
                let content = UNMutableNotificationContent()
                content.title = String(localized: "Transfer Complete")
                content.body = completedOp == .uploading ? String(localized: "Import completed successfully.") : String(localized: "Export completed successfully.")
                let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
                UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { granted, _ in
                    if granted { UNUserNotificationCenter.current().add(request) }
                }
            }

        case .disposing:
            connectionState = .disconnected
            files = []
            navigationStack = []
            selectedStorage = nil
            isTransferActive = false
            transferProgress = nil
            transferStats = nil
            silentTransferStats = nil
            errorMessage = nil
            isLoading = false
            cachedDeviceInfo = nil
            operation = .none
            if reconnectAfterDispose {
                reconnectAfterDispose = false
                connectDevice()
            }
            
        case .none:
            break
        }
    }
    
    // MARK: – Device Connection
    func connectDevice() {
        if disconnectAfterConnect { reconnectAfterDispose = true; return }
        if operation == .disposing { reconnectAfterDispose = true; return }
        guard !hasTransferOperation, !isConnectionBusy, !connectionState.isConnected else { return }
        sessionID = UUID().uuidString
        connectionGeneration += 1
        capacityWarning = nil
        self.connectionState = .connecting
        self.errorMessage = nil
        
        operation = .initializing
        let configuredZone = UserDefaults.standard.string(forKey: "deviceTimeZone.\(deviceId)") ?? ""
        let input: [String: Any] = [
            "deviceId": self.deviceId,
            "deviceTimeZone": configuredZone.isEmpty ? TimeZone.current.identifier : configuredZone
        ]
        if let jsonString = requestJSON(input) {
            DispatchQueue.global(qos: .userInitiated).async {
                jsonString.withCString { ptr in
                    GomtpInitialize(ptr, CallbackRouter.done)
                }
            }
        }
    }
    
    func disconnectDevice() {
        guard !hasTransferOperation, operation != .disposing else { return }
        reconnectAfterDispose = false
        connectionState = .disconnected
        invalidateCapacityRefresh()
        if operation == .initializing || operation == .fetchingStorages {
            disconnectAfterConnect = true
            return // Dispose only after the outstanding Initialize/FetchStorages callback.
        }
        connectionGeneration += 1
        capacityWarning = nil
        operation = .disposing
        let input: [String: Any] = ["deviceId": self.deviceId]
        if let jsonString = requestJSON(input) {
            DispatchQueue.global(qos: .userInitiated).async {
                jsonString.withCString { ptr in
                    GomtpDispose(ptr, CallbackRouter.done)
                }
            }
        }
    }
    
    // USB Hotplug & Retry Logic removed — now handled by MultiDeviceCoordinator.
    
    // MARK: – Navigation
    func navigate(to directory: MTPFile) {
        guard canStartOperation else { return }
        guard directory.isDirectory else { return }
        let newPath = currentPath == "/" ? "/\(directory.name)" : "\(currentPath)/\(directory.name)"
        navigationStack.append(newPath)
        loadFiles(at: newPath)
    }
    
    func navigateBack() {
        guard canStartOperation else { return }
        guard canGoBack else { return }
        navigationStack.removeLast()
        loadFiles(at: currentPath)
    }
    
    func navigate(toIndex index: Int) {
        guard canStartOperation else { return }
        guard index < navigationStack.count else { return }
        navigationStack = Array(navigationStack.prefix(index + 1))
        loadFiles(at: currentPath)
    }

    /// Navigate directly to an absolute path (e.g. "/Pictures/Screenshots").
    /// Builds the full breadcrumb navigation stack from "/" to the target.
    func navigateToPath(_ path: String) {
        guard canStartOperation else { return }
        guard selectedStorage != nil else { return }
        var stack: [String] = ["/"]
        let components = path.split(separator: "/").map(String.init)
        var current = ""
        for component in components {
            current += "/\(component)"
            stack.append(current)
        }
        navigationStack = stack
        loadFiles(at: path)
    }
    
    // MARK: – File Listing
    func loadFiles(at path: String) {
        guard canStartOperation else { return }
        guard let storage = selectedStorage else { return }
        guard storage.id != "" else { return }
        
        directoryWarning = nil
        isLoading = true
        
        let storageId = self.uint32FromStorageId(storage.id)
        let skipHiddenFiles = false
        
        let input: [String: Any] = [
            "deviceId": self.deviceId,
            "storageId": Int(storageId),
            "fullPath": path,
            "recursive": false,
            "skipDisallowedFiles": false,
            "skipHiddenFiles": skipHiddenFiles
        ]
        
        guard let jsonString = self.requestJSON(input) else {
            DispatchQueue.main.async { [weak self] in
                self?.isLoading = false
            }
            return
        }
        
        operation = .walking
        DispatchQueue.global(qos: .userInitiated).async {
            jsonString.withCString { ptr in
                GomtpWalk(ptr, CallbackRouter.walkDone)
            }
        }
    }
    
    // MARK: – Transfer
    func download(files: [MTPFile], destinationURL: URL) {
        guard canStartOperation else { return }
        guard !files.isEmpty else { return }
        guard let storage = selectedStorage else { return }
        
        let storageId = self.uint32FromStorageId(storage.id)
        let sources = files.map(\.path)
        let destination = destinationURL.path
        
        DispatchQueue.main.async { [weak self] in
            self?.isTransferActive = true
            self?.transferProgress = 0
        }
        beginSecurityScopedAccess(destinationURL: destinationURL)
        
        let preprocessFiles = true
        
        let input: [String: Any] = [
            "deviceId": self.deviceId,
            "storageId": Int(storageId),
            "sources": sources,
            "destination": destination,
            "preprocessFiles": preprocessFiles
        ]
        
        guard let jsonString = requestJSON(input) else {
            DispatchQueue.main.async { [weak self] in
                self?.isTransferActive = false
                self?.transferProgress = nil
            }
            endSecurityScopedAccess()
            return
        }
        operation = .downloading
        startDownload(jsonString)
    }
    
    @discardableResult
    func upload(sourceURLs: [URL]) -> Bool {
        guard canStartOperation else { return false }
        guard !sourceURLs.isEmpty else { return false }
        guard let storage = selectedStorage else { return false }
        
        DispatchQueue.main.async { [weak self] in
            self?.isTransferActive = true
            self?.transferProgress = 0
        }
        beginSecurityScopedAccess(sourceURLs: sourceURLs)
        let storageId = uint32FromStorageId(storage.id)
        let sources = sourceURLs.map(\.path)
        let destination = currentPath
        
        let preprocessFiles = true
        
        let input: [String: Any] = [
            "deviceId": self.deviceId,
            "storageId": Int(storageId),
            "sources": sources,
            "destination": destination,
            "preprocessFiles": preprocessFiles
        ]
        
        guard let jsonString = requestJSON(input) else {
            DispatchQueue.main.async { [weak self] in
                self?.isTransferActive = false
                self?.transferProgress = nil
            }
            endSecurityScopedAccess()
            return false
        }
        cancellationRequested = false
        transferReport = nil
        isLoading = false
        operation = .uploading
        DispatchQueue.global(qos: .userInitiated).async {
            jsonString.withCString { ptr in
                GomtpUploadFiles(ptr, CallbackRouter.preprocess, CallbackRouter.progress, CallbackRouter.transferDone)
            }
        }
        return true
    }
    
    func downloadPromise(file: MTPFile, to destinationFolderURL: URL, completion: @escaping (Error?) -> Void) {
        downloadPromiseBatch(files: [file], to: destinationFolderURL, completion: completion)
    }

    /// Reuse the same per-device download for Finder's batch file promises.
    func downloadPromiseBatch(files: [MTPFile], to destinationFolderURL: URL, completion: @escaping (Error?) -> Void) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { self.downloadPromiseBatch(files: files, to: destinationFolderURL, completion: completion) }
            return
        }
        guard !files.isEmpty else {
            completion(nil)
            return
        }
        if !canStartOperation {
            completion(NSError(domain: "MTPManager.Transfer", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Another transfer is already running."
            ]))
            return
        }
        guard let storage = selectedStorage else {
            completion(NSError(domain: "MTPManager.Transfer", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "No storage selected."
            ]))
            return
        }
        
        transferCompletion = completion
        DispatchQueue.main.async { [weak self] in
            self?.isTransferActive = true
            self?.transferProgress = 0
        }
        
        let storageId = self.uint32FromStorageId(storage.id)
        let sources = files.map(\.path)
        let destination = destinationFolderURL.path
        let preprocessFiles = true
        
        let input: [String: Any] = [
            "deviceId": self.deviceId,
            "storageId": Int(storageId),
            "sources": sources,
            "destination": destination,
            "preprocessFiles": preprocessFiles
        ]
        
        guard let jsonString = requestJSON(input) else {
            DispatchQueue.main.async { [weak self] in
                self?.isTransferActive = false
                self?.transferProgress = nil
            }
            finishTransferCompletion(errorString: "Failed to encode download payload.")
            return
        }
        
        operation = .downloading
        startDownload(jsonString)
    }
    
    func downloadAndPreview(file: MTPFile, to destinationFolderURL: URL, completion: @escaping (Error?) -> Void) {
        if !canStartOperation {
            completion(NSError(domain: "MTPManager.Transfer", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Another operation is running."
            ]))
            return
        }
        guard let storage = selectedStorage else {
            completion(NSError(domain: "MTPManager.Transfer", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "No storage selected."
            ]))
            return
        }
        
        transferCompletion = completion
        
        let storageId = self.uint32FromStorageId(storage.id)
        let sources = [file.path]
        let destination = destinationFolderURL.path
        let preprocessFiles = true
        
        let input: [String: Any] = [
            "deviceId": self.deviceId,
            "storageId": Int(storageId),
            "sources": sources,
            "destination": destination,
            "preprocessFiles": preprocessFiles
        ]
        
        guard let jsonString = requestJSON(input) else {
            finishTransferCompletion(errorString: "Failed to encode download payload.")
            return
        }
        
        operation = .silentDownloading
        startDownload(jsonString)
    }
    
    func deleteFiles(_ filesToDelete: [MTPFile]) {
        guard canStartOperation else { return }
        guard !filesToDelete.isEmpty else { return }
        guard let storage = selectedStorage else { return }
        
        let storageId = uint32FromStorageId(storage.id)
        let filePaths = filesToDelete.map(\.path)
        
        let input: [String: Any] = [
            "deviceId": self.deviceId,
            "storageId": Int(storageId),
            "files": filePaths
        ]
        
        guard let jsonString = requestJSON(input) else { return }
        operation = .deleting
        DispatchQueue.global(qos: .userInitiated).async {
            jsonString.withCString { ptr in
                GomtpDeleteFile(ptr, CallbackRouter.done)
            }
        }
    }
    
    func createFolder(named name: String) {
        guard canStartOperation else { return }
        guard let storage = selectedStorage else { return }
        
        if files.contains(where: { $0.name == name }) {
            DispatchQueue.main.async { [weak self] in
                self?.isShowingNameConflictAlert = true
            }
            return
        }
        
        let storageId = uint32FromStorageId(storage.id)
        let fullPath = currentPath == "/" ? "/\(name)" : "\(currentPath)/\(name)"
        
        DispatchQueue.main.async { [weak self] in
            self?.isLoading = true
        }
        
        let input: [String: Any] = [
            "deviceId": self.deviceId,
            "storageId": Int(storageId),
            "fullPath": fullPath
        ]
        guard let jsonString = requestJSON(input) else { return }
        operation = .makingDirectory
        DispatchQueue.global(qos: .userInitiated).async {
            jsonString.withCString { ptr in
                GomtpMakeDirectory(ptr, CallbackRouter.done)
            }
        }
    }
    
    func renameFile(_ file: MTPFile, to newName: String) {
        guard canStartOperation else { return }
        guard let storage = selectedStorage else { return }
        
        if file.name != newName && files.contains(where: { $0.name == newName }) {
            DispatchQueue.main.async { [weak self] in
                self?.isShowingNameConflictAlert = true
            }
            return
        }
        
        let storageId = uint32FromStorageId(storage.id)
        
        DispatchQueue.main.async { [weak self] in
            self?.isLoading = true
        }
        
        let input: [String: Any] = [
            "deviceId": self.deviceId,
            "storageId": Int(storageId),
            "fullPath": file.path,
            "newFileName": newName
        ]
        
        guard let jsonString = requestJSON(input) else { return }
        operation = .renaming
        DispatchQueue.global(qos: .userInitiated).async {
            jsonString.withCString { ptr in
                GomtpRenameFile(ptr, CallbackRouter.done)
            }
        }
    }
    
    private func startDownload(_ jsonString: String) {
        cancellationRequested = false
        isLoading = false
        downloadRequestJSON = jsonString
        downloadRetryConfirmed = false
        transferReport = nil
        transferStats = nil
        silentTransferStats = nil
        sendDownload(jsonString)
    }

    private func sendDownload(_ jsonString: String) {
        DispatchQueue.global(qos: .userInitiated).async {
            jsonString.withCString { ptr in
                GomtpDownloadFiles(ptr, CallbackRouter.preprocess, CallbackRouter.progress, CallbackRouter.transferDone)
            }
        }
    }

    func resolveDownloadPreflight(continueDownload: Bool) {
        guard pendingDownloadConfirmation != nil else { return }
        pendingDownloadConfirmation = nil
        if continueDownload, let original = downloadRequestJSON,
           var input = try? JSONSerialization.jsonObject(with: Data(original.utf8)) as? [String: Any] {
            input["preprocessFiles"] = false
            if let jsonString = requestJSON(input) {
                downloadRetryConfirmed = true
                isTransferActive = operation != .silentDownloading
                sendDownload(jsonString)
                return
            }
        }
        // No transfer started: cancellation here needs neither CancelTransfer nor reconnect.
        operation = .none
        isTransferActive = false
        transferProgress = nil
        transferStats = nil
        silentTransferStats = nil
        finishTransferCompletion(errorString: String(localized: "Download cancelled before transferring files."))
    }

    // MARK: – Cancel Transfer
    func cancelTransfer() {
        if pendingDownloadConfirmation != nil {
            resolveDownloadPreflight(continueDownload: false)
            return
        }
        guard hasTransferOperation, !cancellationRequested, let transferID = requestIDs[.operation] else { return }
        cancellationRequested = true
        
        let input: [String: Any] = ["deviceId": self.deviceId, "transferRequestId": transferID]
        guard let jsonString = requestJSON(input, channel: .cancel) else { return }
        
        // Fire-and-forget: CancelTransfer uses its own callback that does NOT
        // go through the operation state machine (similar to FetchAvailableDevices).
        DispatchQueue.global(qos: .userInitiated).async {
            jsonString.withCString { ptr in
                GomtpCancelTransfer(ptr, CallbackRouter.cancelDone)
            }
        }
    }
    
    private func handleCancelDone(jsonString: String) {
        
        if let errorString = parseEnvelopeErrorOnly(jsonString) {
            print("MTPManager: CancelTransfer error: \(errorString)")
        } else {
            print("MTPManager: Transfer cancelled successfully")
        }
        // The actual transfer operation's done callback will fire separately
        // with a cancellation error, which handleDone will process normally.
        // We don't reset UI state here — let the transfer's own error handling do it.
    }
    
    /// After a user-initiated cancel, the MTP session is left in a corrupt state
    /// (broken transaction IDs, pending USB data, or invalid directory access). We must 
    /// dispose and reconnect to reset the protocol state, then navigate to the target path.
    func reconnectAndRestore(to targetPath: String) {
        connectionGeneration += 1
        capacityWarning = nil
        reconnectAfterDispose = true
        let savedPath = targetPath
        
        // Save the path to restore after reconnection
        pendingNavigationPath = savedPath
        pendingStorageID = selectedStorage?.id
        invalidateCapacityRefresh()
        
        // Show connecting state while we reset
        connectionState = .connecting
        
        // Dispose the corrupt MTP session, then reconnect.
        operation = .disposing
        let input: [String: Any] = ["deviceId": self.deviceId]
        if let jsonString = requestJSON(input) {
            DispatchQueue.global(qos: .userInitiated).async {
                jsonString.withCString { ptr in
                    GomtpDispose(ptr, CallbackRouter.done)
                }
            }
        }
    }
    
    // MARK: – Helpers
    private func isDeviceDisconnectedError(_ error: String) -> Bool {
        // Electron uses `errorType` to detect device changed / lost device.
        // Our `parseEnvelopeErrorOnly` may format it as: `ErrorDeviceChanged: ...`
        return error.contains("ErrorDeviceChanged") || error.contains("LIBUSB_ERROR_NO_DEVICE")
    }
    
    func handleDeviceDisconnected(notifyCoordinator: Bool = true) {
        let previousSessionID = sessionID
        disconnectAfterConnect = false
        requestIDs.removeAll()
        invalidateCapacityRefresh()
        pendingNavigationPath = nil
        pendingStorageID = nil
        connectionGeneration += 1
        capacityWarning = nil
        directoryWarning = nil
        reconnectAfterDispose = false
        connectionState = .disconnected
        files = []
        navigationStack = []
        selectedStorage = nil
        isLoading = false
        isTransferActive = false
        transferProgress = nil
        transferStats = nil
        silentTransferStats = nil
        cachedDeviceInfo = nil
        operation = .none
        finishTransferCompletion(errorString: "Device disconnected.")
        errorMessage = nil
        sessionID = UUID().uuidString

        if !deviceId.isEmpty {
            disposeBackendSession(sessionId: previousSessionID)
        }
        if notifyCoordinator, !deviceId.isEmpty {
            let id = deviceId
            DispatchQueue.main.async { [weak self] in
                self?.onUnexpectedDisconnect?(id)
            }
        }
    }

    /// Resets local session state and disposes the Go backend container immediately when IOKit
    /// reports that this device's USB state changed (mode switch, interface detach, or port reset).
    func resetForUSBStateChange(disposeBackend: Bool = true) {
        let previousSessionID = sessionID
        disconnectAfterConnect = false
        reconnectAfterDispose = false
        requestIDs.removeAll()
        invalidateCapacityRefresh()
        pendingNavigationPath = nil
        pendingStorageID = nil
        connectionGeneration += 1
        capacityWarning = nil
        directoryWarning = nil
        connectionState = .disconnected
        files = []
        navigationStack = []
        selectedStorage = nil
        isLoading = false
        isTransferActive = false
        transferProgress = nil
        transferStats = nil
        silentTransferStats = nil
        cachedDeviceInfo = nil
        operation = .none
        finishTransferCompletion(errorString: "Device USB state changed.")
        errorMessage = nil
        sessionID = UUID().uuidString

        if disposeBackend, !deviceId.isEmpty {
            disposeBackendSession(sessionId: previousSessionID)
        }
    }

    /// Releases an open Go backend container after a failed connection step (e.g. `No storages found`)
    /// without altering the Swift UI `.error` state.
    private func disposeStaleBackendSession() {
        guard !deviceId.isEmpty else { return }
        let previousSessionID = sessionID
        sessionID = UUID().uuidString
        disposeBackendSession(sessionId: previousSessionID)
    }

    /// Fire-and-forget backend dispose that does not occupy `operation` (so reconnect/rescan isn't blocked).
    private func disposeBackendSession(sessionId: String) {
        guard !deviceId.isEmpty else { return }
        let input: [String: Any] = [
            "deviceId": self.deviceId,
            "sessionId": sessionId,
            "requestId": UUID().uuidString
        ]
        guard let jsonString = toJsonString(input) else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            jsonString.withCString { ptr in
                GomtpDispose(ptr, CallbackRouter.ignore)
            }
        }
    }
    
    private func beginSecurityScopedAccess(sourceURLs: [URL]) {
        scopedSourceURLs = sourceURLs.filter { $0.startAccessingSecurityScopedResource() }
    }
    
    private func beginSecurityScopedAccess(destinationURL: URL) {
        if destinationURL.startAccessingSecurityScopedResource() {
            scopedDestinationURL = destinationURL
        }
    }
    
    private func endSecurityScopedAccess() {
        scopedSourceURLs.forEach { $0.stopAccessingSecurityScopedResource() }
        scopedSourceURLs = []
        scopedDestinationURL?.stopAccessingSecurityScopedResource()
        scopedDestinationURL = nil
    }
    
    private func finishTransferCompletion(errorString: String?) {
        cancellationRequested = false
        downloadRequestJSON = nil
        downloadRetryConfirmed = false
        pendingDownloadConfirmation = nil
        endSecurityScopedAccess()
        guard let completion = transferCompletion else { return }
        transferCompletion = nil
        if let errorString {
            completion(NSError(domain: "MTPManager.Transfer", code: 3, userInfo: [
                NSLocalizedDescriptionKey: errorString
            ]))
        } else {
            completion(nil)
        }
    }
    
    private func invalidateCapacityRefresh() {
        requestIDs.removeValue(forKey: .capacity)
        capacityRefreshContext = nil
        capacityRefreshRequested = false
    }

    /// Separate callback routing lets capacity refresh coexist with the directory walk.
    /// Backend locking serializes device access; this does not replace `operation`.
    func refreshStorageCapacity() {
        guard connectionState.isConnected else { return }
        if capacityRefreshContext != nil {
            capacityRefreshRequested = true
            return
        }
        guard let jsonString = requestJSON(["deviceId": deviceId], channel: .capacity) else { return }
        capacityRefreshContext = (deviceId, connectionGeneration)
        DispatchQueue.global(qos: .userInitiated).async {
            jsonString.withCString { ptr in
                GomtpFetchStorages(ptr, CallbackRouter.capacityDone)
            }
        }
    }

    private func handleCapacityRefresh(_ jsonString: String?) {
        guard let context = capacityRefreshContext else { return }
        capacityRefreshContext = nil
        defer {
            if capacityRefreshRequested {
                capacityRefreshRequested = false
                refreshStorageCapacity()
            }
        }
        guard context.deviceID == deviceId, context.generation == connectionGeneration,
              case .connected(let device) = connectionState else { return }
        guard let jsonString, parseEnvelopeErrorOnly(jsonString) == nil,
              let data = parseEnvelopeData(jsonString) as? [[String: Any]] else {
            capacityWarning = String(localized: "Could not refresh capacity. Showing previous values.")
            return
        }
        let storages = parseStorages(data)
        guard !storages.isEmpty else {
            capacityWarning = String(localized: "Could not refresh capacity. Showing previous values.")
            return
        }
        // Do not select the first storage or navigate to root as initial connection does.
        if let selected = selectedStorage {
            guard let updated = storages.first(where: { $0.id == selected.id }) else {
                capacityWarning = String(localized: "Could not refresh capacity. Showing previous values.")
                return
            }
            selectedStorage = updated
        }
        connectionState = .connected(MTPDevice(
            id: device.id, name: device.name, manufacturer: device.manufacturer,
            storages: storages, usbProtocol: device.usbProtocol,
            usbSpeedMbps: device.usbSpeedMbps, maxSpeedBytesPerSecond: device.maxSpeedBytesPerSecond
        ))
        capacityWarning = nil
    }

    // fetchAvailableDevices and switchDevice removed — now handled by MultiDeviceCoordinator.
    
    private func uint32FromStorageId(_ storageId: String) -> UInt32 {
        if let v = UInt32(storageId) { return v }
        // Some storages may have non-numeric IDs; best-effort fallback.
        return 0
    }
    
    private func requestJSON(_ input: [String: Any], channel: RequestChannel = .operation) -> String? {
        var input = input
        let id = UUID().uuidString
        input["requestId"] = id
        input["sessionId"] = sessionID
        guard let json = toJsonString(input) else { return nil }
        requestIDs[channel] = id
        return json
    }

    private func toJsonString(_ object: Any) -> String? {
        guard JSONSerialization.isValidJSONObject(object) else { return nil }
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: []) else { return nil }
        return String(data: data, encoding: .utf8)
    }
    
    private func dataFromAny(_ any: Any) -> Data {
        // In Foundation, `NSJSONSerialization` sometimes directly throws/triggers exceptions
        // for non-JSON container types, try?/Catch may not be able to catch.
        // Use isValidJSONObject for strong verification to avoid the collapse of empty dir or other cases.
        guard JSONSerialization.isValidJSONObject(any) else { return Data() }
        return (try? JSONSerialization.data(withJSONObject: any, options: [])) ?? Data()
    }
    
    private func parseEnvelope(_ jsonString: String) -> (error: String?, data: Any?) {
        guard let data = jsonString.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data, options: []),
              let dict = obj as? [String: Any]
        else {
            return ("Invalid gomtp JSON", nil)
        }
        
        let errorString = (dict["error"] as? String) ?? ""
        // Electron treats `errorType` as `stderr`.
        let errorTypeString = (dict["errorType"] as? String) ?? ""
        let dataAny = dict["data"]
        
        if !errorString.isEmpty && !errorTypeString.isEmpty {
            return ("\(errorTypeString): \(errorString)", dataAny)
        }
        if !errorString.isEmpty {
            return (errorString, dataAny)
        }
        if !errorTypeString.isEmpty {
            return (errorTypeString, dataAny)
        }
        return (nil, dataAny)
    }
    
    private func parseEnvelopeErrorOnly(_ jsonString: String) -> String? {
        let (error, _) = parseEnvelope(jsonString)
        return error
    }
    
    private func parseEnvelopeData(_ jsonString: String) -> Any? {
        let (_, data) = parseEnvelope(jsonString)
        return data
    }
    
    private func parseDeviceInfo(_ any: Any) -> (name: String, manufacturer: String)? {
        // Data structure from Go's send_to_js: { mtpDeviceInfo: {...}, usbDeviceInfo: {...} }
        guard let dict = any as? [String: Any] else { return nil }
        
        // Try to get from mtpDeviceInfo first (MTP protocol info)
        if let mtpInfo = dict["mtpDeviceInfo"] as? [String: Any] {
            let model = mtpInfo["Model"] as? String ?? ""
            let manufacturer = mtpInfo["Manufacturer"] as? String ?? ""
            
            // If we have a model, use it along with manufacturer
            if !model.isEmpty || !manufacturer.isEmpty {
                return (name: model.isEmpty ? "MTP Device" : model, manufacturer: manufacturer)
            }
        }
        
        // Fallback to usbDeviceInfo
        if let usbInfo = dict["usbDeviceInfo"] as? [String: Any] {
            let deviceName = usbInfo["DeviceName"] as? String ?? ""
            let manufacturer = usbInfo["Manufacturer"] as? String ?? ""
            
            if !deviceName.isEmpty || !manufacturer.isEmpty {
                return (name: deviceName.isEmpty ? "Android Device" : deviceName, manufacturer: manufacturer)
            }
        }
        
        return nil
    }
    
    private func parseStorages(_ any: Any) -> [MTPStorage] {
        guard let list = any as? [[String: Any]] else { return [] }
        return list.compactMap { storage in
            let sidInt = int64FromAny(storage["Sid"]) ?? int64FromAny(storage["sid"]) ?? 0
            guard let sid = UInt32(exactly: sidInt) else { return nil }
            let id = String(sid)
            
            let infoAny = storage["Info"] as? [String: Any] ?? storage["info"] as? [String: Any]
            let name = infoAny?["StorageDescription"] as? String ?? "Storage"
            
            let freeSpace = MTPStorage.capacityBytes(from: infoAny?["FreeSpaceInBytes"])
            let totalSpace = MTPStorage.capacityBytes(from: infoAny?["MaxCapability"])
            
            return MTPStorage(
                id: id,
                name: name,
                freeSpace: freeSpace,
                totalSpace: totalSpace
            )
        }
    }
    
    private func int64FromAny(_ any: Any?) -> Int64? {
        switch any {
        case let v as Int64: return v
        case let v as UInt64: return Int64(exactly: v)
        case let v as Int: return Int64(v)
        case let v as Double: return Int64(exactly: v)
        case let v as Float: return Int64(exactly: v)
        case let v as NSNumber: return v.int64Value
        default: return nil
        }
    }
    
    private struct GomtpWalkFileInfo: Decodable {
        let size: Int64
        let sizeKnown: Bool?
        let isFolder: Bool
        let dateAdded: String
        let name: String
        let path: String
        let extension_: String
        let objectId: UInt32
        
        private enum CodingKeys: String, CodingKey {
            case size, sizeKnown
            case isFolder
            case dateAdded
            case name
            case path
            case extension_ = "extension"
            case objectId
        }
    }
    
    // MARK: - Transfer Progress Decoding
    
    private func decodeFullTransferProgress(from dataAny: Any) -> TransferProgressData? {
        let d = dataFromAny(dataAny)
        guard !d.isEmpty else { return nil }
        return try? JSONDecoder().decode(TransferProgressData.self, from: d)
    }
    
    private func mapUSBProtocol(from name: String) -> USBProtocol {
        switch name {
        case "USB 2.0": return .usb20
        case "USB 3.0": return .usb30
        case "USB 3.1": return .usb31
        case "USB 3.2": return .usb32
        default: return .unknown
        }
    }
}
