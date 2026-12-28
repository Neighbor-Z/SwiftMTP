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
    @Published private(set) var preparedFiles = 0
    @Published private(set) var isPreparingDownload = false
    private var preparedOffset = 0
    private(set) var preparationTotal: Int?
    private var scannedFiles = 0
    private var lastPreparationUpdate: TimeInterval = 0
    @Published var silentTransferStats: TransferStatistics? = nil
    @Published var errorMessage: String? = nil
    @Published private(set) var isTransferActive: Bool = false
    @Published var isShowingNameConflictAlert: Bool = false
    @Published private(set) var pendingDownloadConfirmation: TransferResult?
    @Published var transferReport: String?
    @Published private(set) var transferReportTitle = String(localized: "Download incomplete")
    @Published private(set) var capacityWarning: String?
    @Published var directoryWarning: String?
    @Published var directoryError: String?
    private var walkFallback: [String]?
    private var pendingWalkRecovery: (path: String, message: String)?
    private var retryingWalk = false
    private var sessionReplaced = false
    private var queuedTransferFailure: TransferResult?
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
    private var canStartOperation: Bool {
        connectionState.isConnected && operation == .none && pendingWalkRecovery == nil
    }
    private enum RequestChannel { case operation, walk, capacity, cancel }
    private var requestIDs: [RequestChannel: String] = [:]
    private var sessionID = UUID().uuidString
    private let liveActivityOwnerID = UUID().uuidString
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

    private var walkPath: String?
    private var walkSequence: UInt64 = 0
    private var confirmedDirectory: (storage: String, path: String)?
    private var pendingRootReload = false

    func canWrite(to path: String) -> Bool {
        canStartOperation && !isLoading && requestIDs[.walk] == nil &&
        confirmedDirectory?.storage == selectedStorage?.id &&
        confirmedDirectory?.path.utf8.elementsEqual(path.utf8) == true
    }

    var canModifyDirectory: Bool { canWrite(to: currentPath) }

    // MARK: – Gomtp routing (C callbacks cannot capture Swift context)
    private enum Operation {
        case none
        case initializing
        case fetchingStorages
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
    private var promiseDestinations: [String: PromiseDestination]?
    private var promiseTransfer: PromiseTransfer?
    @Published private(set) var waitingForFinder = false
    private var promiseTimeout: DispatchWorkItem?
    private let promiseWaitInterval: TimeInterval
    private var downloadRetryConfirmed = false
    private var hasTransferOperation: Bool {
        operation == .downloading || operation == .silentDownloading || operation == .uploading
    }
    private var transferCompletion: ((Error?, Set<String>) -> Void)?
    private var scopedSourceURLs: [URL] = []
    private var scopedDestinationURL: URL?
    private var connectionGeneration = 0
    private var capacityRefreshContext: (deviceID: String, generation: Int)?
    private var capacityRefreshRequested = false
    private var reconnectAfterDispose = false
    private var cachedDeviceInfo: (name: String, manufacturer: String)? = nil
    private var pendingNavigationPath: String? = nil
    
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
            MTPManager.route(ptr, channel: .walk) { $0.handleWalkDone(jsonString: $1) }
        }
        static let transferDone: GomtpOnCbResult = { ptr in
            MTPManager.route(ptr) { manager, json in
                guard manager.hasTransferOperation else { return }
                manager.handleDone(jsonString: json)
            }
        }
        static let preprocess: GomtpOnCbResult = { ptr in
            MTPManager.route(ptr) { $0.handlePreprocess(jsonString: $1) }
        }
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

    init(deviceId: String, promiseWaitInterval: TimeInterval = 30) {
        self.deviceId = deviceId
        self.promiseWaitInterval = promiseWaitInterval
        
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

        let ownerID = liveActivityOwnerID
        if !deviceId.isEmpty {
            DispatchQueue.main.async {
                if #available(macOS 27.3, *) {
                    MainActor.assumeIsolated {
                        TransferLiveActivityController.shared.end(ownerID: ownerID, clearRealTransferTracking: true)
                    }
                }
            }
        }
    }

    // Only progress and committed Finder results supply fresh stats. A new request
    // may still have the previous request's transferStats while it is preparing.
    private func syncLiveActivity(stats: TransferStatistics? = nil) {
        guard !deviceId.isEmpty else { return }
        guard #available(macOS 27.3, *) else { return }
        let isActive = isTransferActive
            && (operation == .downloading || operation == .uploading)
            && pendingDownloadConfirmation == nil
            && pendingUploadConfirmation == nil
        let ownerID = liveActivityOwnerID
        let deviceID = self.deviceId
        let deviceName = connectionState.device?.name ?? deviceDisplayName
        let apply = { [weak self] in
            MainActor.assumeIsolated {
                TransferLiveActivityController.shared.synchronize(
                    ownerID: ownerID,
                    deviceID: deviceID,
                    deviceName: deviceName,
                    isActive: isActive,
                    stats: stats,
                    onCancel: { [weak self] in
                        self?.cancelTransfer()
                    }
                )
            }
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }
    
    // MARK: – Callback handlers
    private func handlePreprocess(jsonString: String) {
        guard operation == .downloading, isPreparingDownload,
              pendingDownloadConfirmation == nil, !cancellationRequested else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if let data = parseEnvelopeData(jsonString) as? [String: Any],
           let reported = (data["scannedFiles"] as? NSNumber)?.intValue {
            scannedFiles = max(scannedFiles, reported)
            preparedFiles = preparedOffset + scannedFiles
            lastPreparationUpdate = now
            return
        }
        scannedFiles += 1
        if scannedFiles == 1 || preparedOffset + scannedFiles == preparationTotal || now - lastPreparationUpdate >= 0.1 {
            preparedFiles = preparedOffset + scannedFiles
            lastPreparationUpdate = now
        }
    }
    
    private func handleProgress(jsonString: String) {
        guard hasTransferOperation, pendingDownloadConfirmation == nil else { return }
        let (errorString, dataAny) = parseEnvelope(jsonString)
        // The done callback owns cleanup and the final error/partial-result report.
        guard errorString == nil, let dataAny,
              let progressData = decodeFullTransferProgress(from: dataAny) else { return }
        isPreparingDownload = false
        let stats = TransferStatistics(progressData: promiseTransfer?.progress(progressData) ?? progressData)
        if operation == .silentDownloading {
            silentTransferStats = stats
        } else {
            transferStats = stats
            transferProgress = stats.overallProgress
            syncLiveActivity(stats: stats)
        }
    }
    
    // handleDeviceListDone removed — now handled by MultiDeviceCoordinator.
    
    // A Finder provider may arrive while the user is navigating. The current
    // Walk can finish before or after the transfer without completing it.
    private func handleWalkDone(jsonString: String) {
        requestIDs.removeValue(forKey: .walk)
        defer { recoverWalkIfIdle() }
        let requested = walkPath
        walkPath = nil
        let fallback = walkFallback
        walkFallback = nil
        guard connectionState.isConnected else { return }
        isLoading = false
        let envelope = try? JSONSerialization.jsonObject(with: Data(jsonString.utf8)) as? [String: Any]
        let kind = envelope?["errorType"] as? String
        if kind == "ErrorWalkCancelled" {
            if let fallback { navigationStack = fallback }
            return
        }
        if kind == "ErrorStaleSession" { sessionReplaced = true }
        let queued = kind == "ErrorSessionInvalidated" || kind == "ErrorStaleSession"
        let invalidated = queued || envelope?["sessionInvalidated"] as? Bool == true
        let partial = !invalidated && kind == "ErrorEnumerationIncomplete"
        let message = envelope?["error"] as? String ?? ""
        let failed = invalidated || envelope?["complete"] as? Bool == false ||
            !message.isEmpty || kind?.isEmpty == false
        if failed && !partial {
            let error = parseEnvelopeErrorOnly(jsonString) ?? String(localized: "Operation failed")
            let pathFailure = kind == "ErrorFileNotFound" || kind == "ErrorInvalidPath" || kind == "ErrorLookupIncomplete"
            if kind == "ErrorDeviceChanged" || (!pathFailure && ErrorStringLocalizer.isDeviceDisconnectedError(error)) {
                handleDeviceDisconnected()
                return
            }
            if invalidated || (!pathFailure && ErrorStringLocalizer.isFatalUSBOrSessionError(error)) {
                if !queued, var failure = queuedTransferFailure {
                    failure.error = message
                    transferReport = failure.failureSummary
                }
                if pendingWalkRecovery == nil || !queued {
                    pendingWalkRecovery = (fallback?.last ?? currentPath, ErrorStringLocalizer.localize(error))
                }
                return
            }
            let reason: String
            switch kind {
            case "ErrorFileNotFound": reason = String(localized: "The folder does not exist on this device.")
            case "ErrorLookupIncomplete": reason = String(localized: "Failed to read directory")
            default: reason = ErrorStringLocalizer.localize(error)
            }
            failWalk(reason, fallback: fallback)
            if fallback == nil, requested == currentPath, currentPath != "/",
               kind == "ErrorFileNotFound" || kind == "ErrorInvalidPath" {
                // A restored path can disappear while the USB session is reset.
                navigationStack = ["/"]
                pendingRootReload = true
            }
            return
        }
        retryingWalk = false
        guard let values = envelope?["data"],
              let decoded = try? JSONDecoder().decode([GomtpWalkFileInfo].self, from: dataFromAny(values)) else {
            failWalk(String(localized: "Failed to read directory"), fallback: fallback)
            return
        }
        if let storage = selectedStorage, let requested {
            confirmedDirectory = (storage.id, requested)
        }
        lastDirectoryJson = jsonString
        directoryWarning = partial ? (message.isEmpty ? kind : message) : nil
        files = decoded.map { fi in
            MTPFile(id: String(fi.objectId), name: fi.name, size: fi.size, sizeKnown: fi.sizeKnown ?? true,
                    dateModified: MTPFile.parseModificationDate(fi.dateAdded) ?? Date(), isDirectory: fi.isFolder,
                    path: fi.path, extension_: fi.extension_)
        }
    }

    private func failWalk(_ message: String, fallback: [String]?) {
        retryingWalk = false
        if let fallback {
            navigationStack = fallback
        } else {
            confirmedDirectory = nil
            files = []
            lastDirectoryJson = ""
        }
        directoryError = message
    }

    // Walk and transfers have independent request IDs. Never replace an in-flight
    // transfer callback (or release its security scope) with Dispose.
    private func recoverWalkIfIdle() {
        guard requestIDs[.walk] == nil else { return }
        if pendingRootReload && operation == .none && pendingWalkRecovery == nil {
            pendingRootReload = false
            let message = directoryError
            loadFiles(at: "/")
            directoryError = message
            return
        }
        guard let recovery = pendingWalkRecovery else { return }
        if !connectionState.isConnected { pendingWalkRecovery = nil; return }
        if pendingUploadConfirmation != nil { resolveUploadConflicts(replace: false) }
        if pendingDownloadConfirmation != nil || (promiseTransfer != nil && downloadRequestJSON == nil) {
            stopPendingDownload()
            return
        }
        guard operation == .none else { return }
        pendingWalkRecovery = nil
        queuedTransferFailure = nil
        guard !sessionReplaced else {
            // The replacement belongs to a different session. Reinitializing
            // it here would close a live handle belonging to another owner.
            clearWalkState()
            connectionState = .error(recovery.message)
            errorMessage = recovery.message
            return
        }
        guard !retryingWalk else {
            // A persistently broken device must not cause a reconnect loop.
            retryingWalk = false
            files = []
            lastDirectoryJson = ""
            connectionState = .error(recovery.message)
            errorMessage = recovery.message
            disposeStaleBackendSession()
            return
        }
        retryingWalk = true
        reconnectAndRestore(to: recovery.path)
    }

    private func handleDone(jsonString: String) {
        defer { recoverWalkIfIdle() }
        if disconnectAfterConnect && (operation == .initializing || operation == .fetchingStorages) {
            let reconnect = reconnectAfterDispose
            disconnectAfterConnect = false
            operation = .none
            disconnectDevice()
            reconnectAfterDispose = reconnect
            return
        }
        if operation == .uploading, var input = uploadInput,
           let body = try? JSONSerialization.jsonObject(with: Data(jsonString.utf8)) as? [String: Any],
           body["errorType"] as? String == "ErrorUploadConflict", body["sessionInvalidated"] as? Bool != true,
           body["filesSent"] as? Int == 0, body["bytesSent"] as? Int == 0,
           let conflicts = body["uploadConflicts"] as? [[String: Any]], !conflicts.isEmpty {
            // A new prompt carries the entire current set. Never accumulate
            // authorizations for an object that disappeared between attempts.
            input["approvedConflicts"] = conflicts
            uploadInput = input
            requestIDs.removeValue(forKey: .operation)
            pendingUploadConfirmation = conflicts.compactMap { item in
                guard let path = item["path"] as? String, let name = item["name"] as? String else { return nil }
                let requested = (path as NSString).lastPathComponent
                return name.utf8.elementsEqual(requested.utf8) ? path : "\(path) (\(name))"
            }
            if cancellationRequested || pendingWalkRecovery != nil || pendingUploadConfirmation?.count != conflicts.count {
                resolveUploadConflicts(replace: false)
            } else {
                syncLiveActivity()
            }
            return
        }
        if (operation == .downloading || operation == .silentDownloading),
           !downloadRetryConfirmed, downloadRequestJSON != nil,
           let result = try? JSONDecoder().decode(TransferResult.self, from: Data(jsonString.utf8)),
           result.sessionInvalidated != true, result.requiresDownloadConfirmation {
            pendingDownloadConfirmation = result
            if cancellationRequested || pendingWalkRecovery != nil {
                resolveDownloadPreflight(continueDownload: false)
                return
            }
            if promiseTransfer?.continueReadable == true {
                resolveDownloadPreflight(continueDownload: true)
                return
            }
            if promiseTransfer == nil { transferStats = nil }
            silentTransferStats = nil
            if transferStats == nil { transferProgress = nil }
            if !isTransferActive { isTransferActive = true }
            syncLiveActivity()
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
            let isPromise = completedOp == .downloading && transferCompletion != nil
            let errorString = parseEnvelopeErrorOnly(jsonString)
            var result = try? JSONDecoder().decode(TransferResult.self, from: Data(jsonString.utf8))
            let completed = Set(result?.completedSources ?? [])
            let partial: PartialDownloadError?
            if isPromise, let result, result.isPartialEnumeration, downloadRetryConfirmed, !cancellationRequested {
                partial = PartialDownloadError(message: result.issueDetails, conflicts: result.conflictingSources ?? [])
            } else {
                partial = nil
            }
            if let transfer = promiseTransfer, var current = result {
                let conflict = current.fileConflict == true && current.sessionInvalidated != true
                transfer.recordPartialResults(current, completed: completed)
                if (errorString == nil || conflict || partial != nil), !transfer.isLastRequest, !cancellationRequested {
                    let stats = transfer.commit(current, previous: transferStats)
                    transferStats = stats
                    transferProgress = stats.overallProgress
                    syncLiveActivity(stats: stats)
                    // The batch checks its queue after delivering this request's
                    // completions. A gap alone must not split the overlay.
                    requestIDs.removeValue(forKey: .operation)
                    if let total = preparationTotal {
                        preparedFiles = min(total, preparedOffset + transfer.requestCount)
                    } else {
                        preparedFiles = preparedOffset + max(scannedFiles, Int(current.filesSent ?? 0))
                    }
                    finishTransferRequest(errorString: errorString, completed: completed, conflict: conflict, partial: partial)
                    return
                }
                // Cancellation can race a successful final USB reply for
                // this request while other Finder providers are still queued.
                if cancellationRequested { transfer.recordCancelledPromises() }
                transfer.includePreviousResults(in: &current)
                result = current
            }
            operation = .none
            isTransferActive = false
            transferProgress = nil
            transferStats = nil
            silentTransferStats = nil
            syncLiveActivity()
            finishTransferCompletion(errorString: errorString, completed: completed,
                                     conflict: isPromise && result?.fileConflict == true && result?.sessionInvalidated != true,
                                     partial: partial)

            if errorString == nil, let result, result.hasPartialResults {
                transferReportTitle = String(localized: "Download incomplete")
                transferReport = result.failureSummary
                return
            }
            if let errorString {
                let queued = result?.errorType == "ErrorSessionInvalidated" || result?.errorType == "ErrorStaleSession"
                if result?.errorType == "ErrorStaleSession" { sessionReplaced = true }
                if queued, completedOp != .uploading {
                    if let recovery = pendingWalkRecovery { result?.error = recovery.message }
                    if requestIDs[.walk] != nil { queuedTransferFailure = result }
                }
                let classifyMessage = result?.isLocalFailure != true && !queued
                if completedOp == .uploading, let backup = result?.backupPath {
                    transferReportTitle = String(localized: "Upload incomplete")
                    transferReport = result?.error ?? backup
                    if result?.errorType == "ErrorDeviceChanged" {
                        handleDeviceDisconnected()
                    } else if result?.sessionInvalidated == true {
                        scheduleRecovery(errorString)
                    } else {
                        refreshStorageCapacity()
                        loadFiles(at: currentPath)
                    }
                } else if classifyMessage && ErrorStringLocalizer.isDeviceDisconnectedError(errorString) {
                    handleDeviceDisconnected()
                } else if classifyMessage && ErrorStringLocalizer.isTransferCancelledError(errorString) {
                    if isPromise, var result, (result.filesSent ?? 0) > 0 || result.hasPartialResults {
                        result.error = String(localized: "Transfer cancelled")
                        transferReportTitle = String(localized: "Download incomplete")
                        transferReport = result.failureSummary
                    } else {
                        errorMessage = ErrorStringLocalizer.localize(errorString)
                    }
                    scheduleRecovery(errorString)
                } else if queued || result?.sessionInvalidated == true ||
                            (classifyMessage && ErrorStringLocalizer.isFatalUSBOrSessionError(errorString)) {
                    if completedOp != .uploading {
                        transferReportTitle = String(localized: "Download incomplete")
                        transferReport = result?.failureSummary ?? ErrorStringLocalizer.localize(errorString)
                    } else {
                        transferReportTitle = String(localized: "Upload incomplete")
                        transferReport = ErrorStringLocalizer.localize(errorString)
                    }
                    scheduleRecovery(errorString)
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

            guard completedOp != .silentDownloading, !isPromise else { return }
            if completedOp == .uploading {
                refreshStorageCapacity()
                loadFiles(at: currentPath)
            }
            notifyTransferComplete(uploading: completedOp == .uploading)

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
            syncLiveActivity()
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
        requestIDs.removeValue(forKey: .walk)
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
        clearWalkState()
        requestIDs.removeValue(forKey: .walk)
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
        navigateToStack(navigationStack + [newPath])
    }
    
    func navigateBack() {
        guard canStartOperation else { return }
        guard canGoBack else { return }
        navigateToStack(Array(navigationStack.dropLast()))
    }
    
    func navigate(toIndex index: Int) {
        guard canStartOperation else { return }
        guard index < navigationStack.count else { return }
        navigateToStack(Array(navigationStack.prefix(index + 1)))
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
        navigateToStack(stack)
    }

    private func navigateToStack(_ stack: [String]) {
        // Until the matching Walk succeeds, files still belong to the last
        // displayed directory, even if another navigation supersedes this one.
        let previous = walkFallback ?? (canModifyDirectory ? navigationStack : [])
        navigationStack = stack
        loadFiles(at: currentPath, previous: previous.isEmpty ? nil : previous)
    }
    
    // MARK: – File Listing
    func loadFiles(at path: String, previous: [String]? = nil) {
        guard canStartOperation else { return }
        guard let storage = selectedStorage else { return }
        guard storage.id != "" else { return }
        
        if previous == nil { directoryWarning = nil }
        directoryError = nil
        walkPath = path
        walkSequence &+= 1
        walkFallback = previous
        isLoading = true
        
        let storageId = self.uint32FromStorageId(storage.id)
        let skipHiddenFiles = false
        
        let input: [String: Any] = [
            "deviceId": self.deviceId,
            "storageId": Int(storageId),
            "fullPath": path,
            "walkSequence": walkSequence,
            "recursive": false,
            "skipDisallowedFiles": false,
            "skipHiddenFiles": skipHiddenFiles
        ]
        
        guard let jsonString = self.requestJSON(input, channel: .walk) else {
            DispatchQueue.main.async { [weak self] in
                self?.isLoading = false
            }
            return
        }
        
        DispatchQueue.global(qos: .userInitiated).async {
            jsonString.withCString { ptr in
                GomtpWalk(ptr, CallbackRouter.walkDone)
            }
        }
    }
    
    // MARK: – Transfer
    /// Retained by both the Finder request and the synchronous Go call. Device
    /// removal may finish the UI request before Go has removed a partial file.
    final class PromiseDestination {
        let url: URL
        private let scoped: Bool

        init(_ url: URL) {
            self.url = url
            scoped = url.startAccessingSecurityScopedResource()
        }

        deinit {
            if scoped { url.stopAccessingSecurityScopedResource() }
        }
    }

    static func existingSources(_ files: [MTPFile], in directory: URL) -> [String] {
        files.filter { FileManager.default.fileExists(atPath: directory.appendingPathComponent($0.name).path) }.map(\.path)
    }

    func download(files: [MTPFile], destinationURL: URL, replacing sources: [String] = []) {
        beginDownload(files, to: destinationURL, preview: false, replacing: sources, completion: nil)
    }

    private func beginDownload(_ files: [MTPFile], to destination: URL, preview: Bool, replacing: [String] = [],
                               targets: [String: PromiseDestination]? = nil, transfer: PromiseTransfer? = nil,
                               completion: ((Error?, Set<String>) -> Void)?) {
        guard !files.isEmpty else { completion?(nil, []); return }
        guard transfer?.ended != true else { completion?(CocoaError(.userCancelled), []); return }
        let continuing = transfer != nil && transfer === promiseTransfer && operation == .downloading
            && downloadRequestJSON == nil && connectionState.isConnected
        guard continuing || canStartOperation, let storage = selectedStorage else {
            completion?(NSError(domain: "MTPManager.Transfer", code: 1, userInfo: [
                NSLocalizedDescriptionKey: canStartOperation ? "No storage selected." : "Another operation is running."
            ]), [])
            return
        }

        // The bridge uses path-keyed dictionaries. A drag splits canonically
        // equivalent paths into separate calls; a folder export cannot safely
        // overwrite equivalent names in a single destination.
        guard Set(files.map(\.path)).count == files.count else {
            let error = CocoaError(.fileWriteFileExists)
            if let completion {
                completion(error, [])
            } else {
                transferReportTitle = String(localized: "Download incomplete")
                transferReport = String(localized: "A file or folder with the same name already exists.")
            }
            return
        }
        // Keep paths as fallback for stale IDs and older gomtp versions.
        var ids: [String: UInt32] = [:]
        for file in files {
            if let objectID = UInt32(file.id) {
                ids[file.path] = objectID
            }
        }
        var input: [String: Any] = [
            "deviceId": deviceId,
            "storageId": Int(uint32FromStorageId(storage.id)),
            "sources": files.map(\.path),
            "sourceObjectIds": ids,
            "sourceIsDirectory": Dictionary(uniqueKeysWithValues: files.map { ($0.path, $0.isDirectory) }),
            "destination": destination.path,
            "preprocessFiles": true
        ]
        if let targets {
            input["promises"] = ["targets": targets.mapValues { $0.url.path }]
            if let transfer { input["batchId"] = transfer.batchID }
        } else if !replacing.isEmpty {
            input["replaceSources"] = replacing
        }
        guard let jsonString = requestJSON(input) else {
            completion?(NSError(domain: "MTPManager.Transfer", code: 3,
                                userInfo: [NSLocalizedDescriptionKey: "Failed to encode download payload."]), [])
            return
        }
        transferCompletion = completion
        promiseDestinations = targets
        promiseTransfer = transfer
        transfer?.begin(files)
        if targets == nil { beginSecurityScopedAccess(destinationURL: destination) }
        operation = preview ? .silentDownloading : .downloading
        if !continuing {
            if let transfer {
                preparationTotal = transfer.preparationTotal
            } else {
                preparationTotal = files.contains(where: \.isDirectory) ? nil : files.count
            }
            preparedFiles = 0
            scannedFiles = 0
            transferStats = nil
            if !preview { transferProgress = 0 }
            silentTransferStats = nil
            transferReport = nil
            if !preview {
                isTransferActive = true
            }
        }
        cancellationRequested = false
        preparedOffset = preparedFiles
        scannedFiles = 0
        isPreparingDownload = !preview
        downloadRequestJSON = jsonString
        downloadRetryConfirmed = false
        syncLiveActivity()
        sendDownload(jsonString)
    }

    func notifyTransferComplete(uploading: Bool) {
        guard NSApp?.isActive == false else { return }
        let content = UNMutableNotificationContent()
        content.title = String(localized: "Transfer Complete")
        content.body = uploading ? String(localized: "Import completed successfully.") : String(localized: "Export completed successfully.")
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { granted, _ in
            if granted { UNUserNotificationCenter.current().add(request) }
        }
    }

    // Keep the original sources and their security scopes across a read-only
    // preflight. A new request can approve only the exact objects Go reported.
    private var uploadInput: [String: Any]?
    @Published private(set) var pendingUploadConfirmation: [String]?

    @discardableResult
    func upload(sourceURLs: [URL]) -> Bool {
        guard canModifyDirectory, !sourceURLs.isEmpty, let storage = selectedStorage else { return false }
        let input: [String: Any] = [
            "deviceId": deviceId, "storageId": Int(uint32FromStorageId(storage.id)),
            "sources": sourceURLs.map(\.path), "destination": currentPath, "preprocessFiles": true
        ]
        guard let jsonString = requestJSON(input) else { return false }
        beginSecurityScopedAccess(sourceURLs: sourceURLs)
        uploadInput = input
        cancellationRequested = false
        transferReport = nil
        operation = .uploading
        isTransferActive = true
        transferProgress = 0
        syncLiveActivity()
        sendUpload(jsonString)
        return true
    }

    private func sendUpload(_ jsonString: String) {
        DispatchQueue.global(qos: .userInitiated).async {
            jsonString.withCString { ptr in
                GomtpUploadFiles(ptr, nil, CallbackRouter.progress, CallbackRouter.transferDone)
            }
        }
    }

    func resolveUploadConflicts(replace: Bool) {
        guard operation == .uploading, pendingUploadConfirmation != nil else { return }
        pendingUploadConfirmation = nil
        if replace, connectionState.isConnected, pendingWalkRecovery == nil,
           let input = uploadInput, let destination = input["destination"] as? String,
           destination.utf8.elementsEqual(currentPath.utf8), let storage = selectedStorage,
           input["storageId"] as? Int == Int(uint32FromStorageId(storage.id)),
           let json = requestJSON(input) {
            syncLiveActivity()
            sendUpload(json)
            return
        }
        operation = .none
        isTransferActive = false
        transferProgress = nil
        transferStats = nil
        syncLiveActivity()
        finishTransferCompletion(errorString: nil)
    }

    func downloadPromise(file: MTPFile, to destinationFolderURL: URL, completion: @escaping (Error?) -> Void) {
        downloadPromiseBatch(files: [file], to: destinationFolderURL, completion: completion)
    }

    func downloadPromiseBatch(files: [MTPFile], to destinationFolderURL: URL, completion: @escaping (Error?) -> Void) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async {
                self.downloadPromiseBatch(files: files, to: destinationFolderURL, completion: completion)
            }
            return
        }
        beginDownload(files, to: destinationFolderURL, preview: false) { error, _ in completion(error) }
    }

    func downloadPromises(files: [MTPFile], targets: [String: PromiseDestination], transfer: PromiseTransfer,
                          completion: @escaping (Error?, Set<String>) -> Void) {
        guard let first = files.first, let destination = targets[first.path] else {
            completion(CocoaError(.fileWriteInvalidFileName), [])
            return
        }
        beginDownload(files, to: destination.url.deletingLastPathComponent(),
                      preview: false, targets: targets, transfer: transfer, completion: completion)
    }
    
    func downloadAndPreview(file: MTPFile, to destinationFolderURL: URL, completion: @escaping (Error?) -> Void) {
        beginDownload([file], to: destinationFolderURL, preview: true, replacing: [file.path]) { error, _ in completion(error) }
    }
    
    func deleteFiles(_ filesToDelete: [MTPFile]) {
        guard canModifyDirectory else { return }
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
        guard canModifyDirectory else { return }
        guard let storage = selectedStorage else { return }
        
        if files.contains(where: { $0.name == name }) {
            DispatchQueue.main.async { [weak self] in
                self?.isShowingNameConflictAlert = true
            }
            return
        }
        
        let storageId = uint32FromStorageId(storage.id)
        let fullPath = currentPath == "/" ? "/\(name)" : "\(currentPath)/\(name)"
        
        let input: [String: Any] = [
            "deviceId": self.deviceId,
            "storageId": Int(storageId),
            "fullPath": fullPath
        ]
        guard let jsonString = requestJSON(input) else { return }
        isLoading = true
        operation = .makingDirectory
        DispatchQueue.global(qos: .userInitiated).async {
            jsonString.withCString { ptr in
                GomtpMakeDirectory(ptr, CallbackRouter.done)
            }
        }
    }
    
    func renameFile(_ file: MTPFile, to newName: String) {
        guard canModifyDirectory else { return }
        guard let storage = selectedStorage else { return }
        
        if file.name != newName && files.contains(where: { $0.name == newName }) {
            DispatchQueue.main.async { [weak self] in
                self?.isShowingNameConflictAlert = true
            }
            return
        }
        
        let storageId = uint32FromStorageId(storage.id)
        
        let input: [String: Any] = [
            "deviceId": self.deviceId,
            "storageId": Int(storageId),
            "fullPath": file.path,
            "newFileName": newName
        ]
        
        guard let jsonString = requestJSON(input) else { return }
        isLoading = true
        operation = .renaming
        DispatchQueue.global(qos: .userInitiated).async {
            jsonString.withCString { ptr in
                GomtpRenameFile(ptr, CallbackRouter.done)
            }
        }
    }
    
    private func sendDownload(_ jsonString: String) {
        DispatchQueue.global(qos: .userInitiated).async { [promiseDestinations] in
            defer { withExtendedLifetime(promiseDestinations) {} }
            jsonString.withCString { ptr in
                GomtpDownloadFiles(ptr, CallbackRouter.preprocess, CallbackRouter.progress, CallbackRouter.transferDone)
            }
        }
    }

    func resolveDownloadPreflight(continueDownload: Bool) {
        guard pendingDownloadConfirmation != nil else { return }
        if continueDownload, let original = downloadRequestJSON,
           var input = try? JSONSerialization.jsonObject(with: Data(original.utf8)) as? [String: Any] {
            input["preprocessFiles"] = false
            if let jsonString = requestJSON(input) {
                pendingDownloadConfirmation = nil
                promiseTransfer?.continueReadable = true
                preparedFiles = preparedOffset
                scannedFiles = 0
                downloadRetryConfirmed = true
                if operation == .silentDownloading { isTransferActive = false }
                syncLiveActivity()
                sendDownload(jsonString)
                return
            }
        }
        stopPendingDownload()
    }

    func cancelPromiseTransfer(_ transfer: PromiseTransfer) {
        guard promiseTransfer === transfer else { return }
        cancelTransfer()
    }

    func promiseQueued(_ transfer: PromiseTransfer) {
        guard promiseTransfer === transfer else { return }
        clearPromiseWait()
    }

    private func clearPromiseWait() {
        promiseTimeout?.cancel()
        promiseTimeout = nil
        if waitingForFinder { waitingForFinder = false }
    }

    func continueWaitingForFinder() {
        guard waitingForFinder, let transfer = promiseTransfer else { return }
        waitForPromises(transfer)
    }

    // Only the batch knows when its queue is empty. No timeout while Go is
    // running, while awaiting preflight confirmation, or before the first URL.
    func waitForPromises(_ transfer: PromiseTransfer) {
        guard promiseTransfer === transfer, downloadRequestJSON == nil, !transfer.ended else { return }
        clearPromiseWait()
        if transfer.isLastRequest {
            stopPendingDownload()
            return
        }
        // Providers may be asked to write before AppKit signals the drop.
        // Only a missing end callback uses the longer watchdog.
        schedulePromiseTimeout(transfer, delay: transfer.dragAccepted ? promiseWaitInterval : 10 * promiseWaitInterval)
    }

    private func schedulePromiseTimeout(_ transfer: PromiseTransfer, delay: TimeInterval) {
        let timeout = DispatchWorkItem { [weak self, weak transfer] in
            guard let self, let transfer, self.promiseTransfer === transfer,
                  self.downloadRequestJSON == nil, !transfer.ended else { return }
            if self.waitingForFinder {
                transfer.recordMissingPromises()
                self.stopPendingDownload()
            } else {
                self.waitingForFinder = true
                self.schedulePromiseTimeout(transfer, delay: self.promiseWaitInterval)
            }
        }
        promiseTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: timeout)
    }

    func abandonPromiseTransfer(_ transfer: PromiseTransfer) {
        guard promiseTransfer === transfer, downloadRequestJSON == nil else { return }
        stopPendingDownload()
    }

    // No Go request is running during confirmation or between Finder callbacks.
    private func stopPendingDownload() {
        // Finder may discard its remaining providers after a collision, so
        // there may never be a last Go request to present the accumulated report.
        let summary = promiseTransfer?.stoppedSummary(preflight: pendingDownloadConfirmation)
        if let summary {
            transferReportTitle = String(localized: "Download incomplete")
            transferReport = summary
        }
        operation = .none
        isTransferActive = false
        transferProgress = nil
        transferStats = nil
        silentTransferStats = nil
        syncLiveActivity()
        finishTransferCompletion(errorString: summary == nil ? String(localized: "Download cancelled before transferring files.") : String(localized: "Transfer cancelled"))
        recoverWalkIfIdle()
    }

    // MARK: – Cancel Transfer
    func cancelTransfer() {
        if pendingUploadConfirmation != nil {
            resolveUploadConflicts(replace: false)
            return
        }
        if let transfer = promiseTransfer, downloadRequestJSON == nil {
            abandonPromiseTransfer(transfer)
            return
        }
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
    
    // A transfer and Walk can both have an outstanding terminal callback.
    // Drain both before replacing the session, preserving the real failure.
    private func scheduleRecovery(_ message: String) {
        if pendingWalkRecovery == nil {
            pendingWalkRecovery = (walkFallback?.last ?? currentPath, ErrorStringLocalizer.localize(message))
        }
    }

    /// After a user-initiated cancel, the MTP session is left in a corrupt state
    /// (broken transaction IDs, pending USB data, or invalid directory access). We must 
    /// dispose and reconnect to reset the protocol state, then navigate to the target path.
    func reconnectAndRestore(to targetPath: String) {
        if pendingWalkRecovery != nil { retryingWalk = true }
        confirmedDirectory = nil
        pendingRootReload = false
        let savedPath = pendingWalkRecovery?.path ?? targetPath
        pendingWalkRecovery = nil
        walkFallback = nil
        connectionGeneration += 1
        capacityWarning = nil
        reconnectAfterDispose = true
        requestIDs.removeValue(forKey: .walk)
        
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
        clearWalkState()
        let previousSessionID = sessionID
        disconnectAfterConnect = false
        requestIDs.removeAll()
        invalidateCapacityRefresh()
        pendingNavigationPath = nil
        pendingStorageID = nil
        connectionGeneration += 1
        capacityWarning = nil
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
        syncLiveActivity()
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
        clearWalkState()
        let previousSessionID = sessionID
        disconnectAfterConnect = false
        reconnectAfterDispose = false
        requestIDs.removeAll()
        invalidateCapacityRefresh()
        pendingNavigationPath = nil
        pendingStorageID = nil
        connectionGeneration += 1
        capacityWarning = nil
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
        syncLiveActivity()
        finishTransferCompletion(errorString: "Device USB state changed.")
        errorMessage = nil
        sessionID = UUID().uuidString

        if disposeBackend, !deviceId.isEmpty {
            disposeBackendSession(sessionId: previousSessionID)
        }
    }

    // An old discovery result must never disconnect a replacement session.
    func invalidateBackendSession(_ id: String) {
        guard !id.isEmpty, id == sessionID, operation != .disposing else { return }
        if connectionState.isConnected && (hasTransferOperation || requestIDs[.walk] != nil) {
            scheduleRecovery(String(localized: "Operation failed"))
            recoverWalkIfIdle()
            return
        }
        resetForUSBStateChange(disposeBackend: false)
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
    
    private func finishTransferCompletion(errorString: String?, completed: Set<String> = [], conflict: Bool = false,
                                          partial: PartialDownloadError? = nil) {
        clearPromiseWait()
        if let transfer = promiseTransfer {
            transfer.ended = true
            if let json = toJsonString(["deviceId": deviceId, "sessionId": sessionID, "batchId": transfer.batchID]) {
                DispatchQueue.global(qos: .utility).async {
                    json.withCString { GomtpEndDownloadBatch($0) }
                }
            }
        }
        promiseTransfer = nil
        preparedFiles = 0
        preparationTotal = nil
        finishTransferRequest(errorString: errorString, completed: completed, conflict: conflict, partial: partial)
    }

    private func finishTransferRequest(errorString: String?, completed: Set<String>, conflict: Bool = false,
                                       partial: PartialDownloadError? = nil) {
        isPreparingDownload = false
        cancellationRequested = false
        uploadInput = nil
        pendingUploadConfirmation = nil
        downloadRequestJSON = nil
        promiseDestinations = nil
        downloadRetryConfirmed = false
        pendingDownloadConfirmation = nil
        endSecurityScopedAccess()
        guard let completion = transferCompletion else { return }
        transferCompletion = nil
        if let partial {
            completion(partial, completed)
        } else if conflict {
            completion(CocoaError(.fileWriteFileExists), completed)
        } else if let errorString {
            completion(NSError(domain: "MTPManager.Transfer", code: 3, userInfo: [
                NSLocalizedDescriptionKey: errorString
            ]), completed)
        } else {
            completion(nil, completed)
        }
    }
    
    private func clearWalkState() {
        sessionReplaced = false
        queuedTransferFailure = nil
        confirmedDirectory = nil
        walkPath = nil
        pendingRootReload = false
        walkFallback = nil
        pendingWalkRecovery = nil
        retryingWalk = false
        directoryError = nil
        directoryWarning = nil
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
