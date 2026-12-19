import AppKit
import Combine
import Foundation

/// Coordinates multiple simultaneous MTP device sessions.
/// Manages device discovery, USB hotplug, and per-device MTPManager instances.
/// MainView observes this coordinator and presents one tab per connected device.
final class MultiDeviceCoordinator: ObservableObject {

    // MARK: – Published State

    /// All USB-visible MTP devices (connected or not)
    @Published var availableDevices: [MTPDeviceInfo] = []

    /// One MTPManager per connected device, keyed by deviceId
    @Published var connectedManagers: [String: MTPManager] = [:]

    /// Storage selection requested from another tab/window (consumed by the target session view).
    @Published var pendingStorageSelection: [String: MTPStorage] = [:]

    /// Device sessions that already have a SwiftUI window/tab.
    @Published private(set) var openSessionDeviceIds: Set<String> = []



    /// Incremented whenever any managed device's connection state changes.
    @Published private(set) var sessionReadinessGeneration = 0

    /// Maps a removed `deviceId` to the new `deviceId` when the same physical USB device
    /// (same `vendorId` + non-empty `serialNumber`) re-enumerates with a different `productId`
    /// after switching USB modes (e.g. MTP <-> PTP <-> MTP+ADB).
    @Published private(set) var migratedDeviceIds: [String: String] = [:]

    private var sessionWindows: [String: NSWindow] = [:]
    private var managerConnectionCancellables: [String: AnyCancellable] = [:]
    private var managerTransferCancellables: [String: AnyCancellable] = [:]
    let placeholderManager = MTPManager(deviceId: "")

    /// ViewModeSettings reference for AppKit window creation.
    weak var viewModeSettings: ViewModeSettings?

    /// Whether ANY device currently has a transfer in progress
    var isAnyTransferActive: Bool {
        connectedManagers.values.contains { $0.isTransferBusy }
    }

    // MARK: – USB Hotplug & Discovery
    private var usbMonitor: USBMonitor?
    private var deviceScanWorkItem: DispatchWorkItem?
    private var followUpScanWorkItem: DispatchWorkItem?
    private var recentlyRemovedByPhysicalKey: [String: (deviceId: String, timestamp: Date)] = [:]
    private var deferredRescanIds: Set<String> = []
    private var scanSnapshot: [String: (ObjectIdentifier, Int)] = [:]
    private var scanInFlight = false
    private var scanRequested = false
    private var scanDeferredForTransfer = false
    private var lastScanWasIncomplete = false
    private var manuallyDisconnected: Set<String> = []

    private let physicalMigrationWindow: TimeInterval = 15.0

    // MARK: – Device List Callback

    /// Static callback for device list results. Independent of any per-device manager.
    private static weak var sharedCoordinator: MultiDeviceCoordinator?

    private static let deviceListDone: GomtpOnCbResult = { jsonPtr in
        sharedCoordinator?.handleDeviceListDone(jsonPtr: jsonPtr)
    }

    // MARK: – Initialization

    init() {
        Self.sharedCoordinator = self

        // Initialize and start USB monitor
        self.usbMonitor = USBMonitor { [weak self] event in
            self?.handleUSBEvent(event)
        }
        self.usbMonitor?.startMonitoring()

        // Initial fetch
        fetchAvailableDevices()
    }

    deinit {
        deviceScanWorkItem?.cancel()
        followUpScanWorkItem?.cancel()
        usbMonitor?.stopMonitoring()
        usbMonitor = nil
    }

    // MARK: – Device Connection

    /// Connect a device — creates a new MTPManager or reconnects an existing one.
    func connectDevice(_ deviceId: String) {
        guard !deviceId.isEmpty else { return }
        manuallyDisconnected.remove(deviceId)

        if let existing = connectedManagers[deviceId] {
            // Manager already exists. If it's not connected, reconnect it.
            if !existing.connectionState.isConnected {
                existing.connectDevice()
            }
            return
        }

        let manager = MTPManager(deviceId: deviceId)
        manager.onUnexpectedDisconnect = { [weak self] id in
            self?.handleUnexpectedDisconnect(id)
        }
        observeConnectionState(for: manager, deviceId: deviceId)
        observeTransferState(for: manager, deviceId: deviceId)
        connectedManagers[deviceId] = manager
        manager.connectDevice()
    }

    private func observeConnectionState(for manager: MTPManager, deviceId: String) {
        managerConnectionCancellables[deviceId] = manager.$connectionState
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak manager] state in
                guard let self, let manager else { return }
                guard self.connectedManagers[deviceId] === manager else { return }

                // Notify observers (SidebarView, MainView) on every state transition
                self.sessionReadinessGeneration += 1

                switch state {
                case .connected:
                    self.handleSessionReady(deviceId)
                case .error:
                    self.handleSessionError(deviceId)
                case .disconnected, .connecting:
                    break
                }

                if self.deferredRescanIds.remove(deviceId) != nil, !manager.isConnectionBusy {
                    self.scheduleDeviceScan(delay: 0.3, withFollowUp: false)
                }
            }
    }

    private func observeTransferState(for manager: MTPManager, deviceId: String) {
        managerTransferCancellables[deviceId] = manager.$isTransferActive
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak manager] active in
                guard let self, let manager else { return }
                guard self.connectedManagers[deviceId] === manager else { return }
                if !active, !self.isAnyTransferActive, self.scanDeferredForTransfer {
                    self.scanDeferredForTransfer = false
                    self.scheduleDeviceScan(delay: 0.4, withFollowUp: false)
                }
            }
    }

    private func handleSessionReady(_ deviceId: String) {
        // Give existing unbound windows a turn to adopt the connected session
        // before creating another window for it via AppKit.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self else { return }
            guard self.canOpenNewSession(for: deviceId) else { return }
            guard let viewModeSettings = self.viewModeSettings else { return }
            AppKitWindowManager.shared.openWindow(
                for: deviceId,
                coordinator: self,
                viewModeSettings: viewModeSettings
            )
        }
    }

    /// When a device connection fails, create a window so the error is visible.
    private func handleSessionError(_ deviceId: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self else { return }
            guard self.connectedManagers[deviceId] != nil else { return }
            // Don't create a duplicate window if one already exists for this device
            guard !self.openSessionDeviceIds.contains(deviceId) else { return }
            guard let viewModeSettings = self.viewModeSettings else { return }
            AppKitWindowManager.shared.openWindow(
                for: deviceId,
                coordinator: self,
                viewModeSettings: viewModeSettings
            )
        }
    }

    /// Disconnect a specific device — disposes it but keeps the tab alive for reconnection.
    func disconnectDevice(_ deviceId: String) {
        guard let manager = connectedManagers[deviceId], !manager.isTransferBusy else { return }
        manuallyDisconnected.insert(deviceId)
        manager.disconnectDevice()

        pendingStorageSelection.removeValue(forKey: deviceId)
        // Keep openSessionDeviceIds and sessionWindows so the tab stays open
        // and can reconnect later.
    }

    private func handleUnexpectedDisconnect(_ deviceId: String) {
        scheduleDeviceScan(delay: 0.4, withFollowUp: true)
    }

    func requestSelectStorage(_ storage: MTPStorage, for deviceId: String) {
        guard let manager = connectedManagers[deviceId], !manager.isTransferBusy, manager.connectionState.isConnected else { return }
        pendingStorageSelection[deviceId] = storage
    }

    func consumePendingStorageSelection(for deviceId: String) -> MTPStorage? {
        guard !deviceId.isEmpty, let storage = pendingStorageSelection[deviceId] else { return nil }
        pendingStorageSelection.removeValue(forKey: deviceId)
        return storage
    }

    var firstSessionDeviceId: String? {
        availableDevices.map(\.id).first { connectedManagers[$0]?.connectionState.isConnected == true }
            ?? connectedManagers.keys.sorted().first { connectedManagers[$0]?.connectionState.isConnected == true }
    }

    func manager(for deviceId: String?) -> MTPManager {
        if let deviceId {
            return connectedManagers[deviceId] ?? placeholderManager
        }
        if let firstSessionDeviceId, let manager = connectedManagers[firstSessionDeviceId] {
            return manager
        }
        return placeholderManager
    }

    func nextUnopenedSessionDeviceId(excluding currentDeviceId: String? = nil) -> String? {
        availableDevices.map(\.id).first { deviceId in
            deviceId != currentDeviceId
                && connectedManagers[deviceId]?.connectionState.isConnected == true
                && !openSessionDeviceIds.contains(deviceId)
        }
    }

    func nextUnconnectedDeviceId() -> String? {
        availableDevices.map(\.id).first { connectedManagers[$0] == nil || (connectedManagers[$0]?.connectionState.isConnected == false && connectedManagers[$0]?.isConnectionBusy == false) }
    }

    /// Whether a device already has an open window/tab.
    func hasOpenSession(for deviceId: String) -> Bool {
        openSessionDeviceIds.contains(deviceId)
    }

    func canOpenNewSession(for deviceId: String) -> Bool {
        connectedManagers[deviceId]?.connectionState.isConnected == true
            && !openSessionDeviceIds.contains(deviceId)
    }

    @discardableResult
    func registerOpenSession(_ deviceId: String, window: NSWindow?) -> Bool {
        guard !deviceId.isEmpty else {
            // Empty tab — just configure tabbing but don't track in sessions
            window?.tabbingMode = .preferred
            window?.tabbingIdentifier = "SwiftMTPDeviceSession"
            return true
        }

        guard connectedManagers[deviceId] != nil else {
            return false
        }

        if let window, let existing = sessionWindows[deviceId], existing !== window {
            // This device already has a window; don't steal it.
            // Just return true so the caller doesn't close the window.
            return true
        }

        openSessionDeviceIds.insert(deviceId)
        if let window {
            sessionWindows[deviceId] = window
            window.tabbingMode = .preferred
            window.tabbingIdentifier = "SwiftMTPDeviceSession"
        }
        return true
    }

    func unregisterOpenSession(_ deviceId: String, window: NSWindow?) {
        guard !deviceId.isEmpty else { return }
        if let window, sessionWindows[deviceId] !== window {
            return
        }
        openSessionDeviceIds.remove(deviceId)
        sessionWindows.removeValue(forKey: deviceId)
    }

    func focusSession(_ deviceId: String) -> Bool {
        guard let window = sessionWindows[deviceId] else { return false }
        window.makeKeyAndOrderFront(nil)
        return true
    }

    // MARK: – Device Discovery

    func fetchAvailableDevices() {
        guard Thread.isMainThread else { DispatchQueue.main.async { self.fetchAvailableDevices() }; return }
        if isAnyTransferActive {
            scanDeferredForTransfer = true
            return
        }
        scanDeferredForTransfer = false
        guard !scanInFlight else { scanRequested = true; return }
        scanInFlight = true
        scanSnapshot = connectedManagers.mapValues { (ObjectIdentifier($0), $0.connectionRevision) }
        DispatchQueue.global(qos: .userInitiated).async {
            GomtpFetchAvailableDevices(Self.deviceListDone)
        }
    }

    // MARK: – USB Hotplug

    private func handleUSBEvent(_ event: USBEvent) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.handleUSBEvent(event) }
            return
        }

        let affectedIds = matchingManagedDeviceIds(for: event)

        switch event.kind {
        case .deviceDetached, .interfaceDetached:
            // Immediately invalidate matching sessions and dispose their Go backend containers
            // before the debounced scan runs. This guarantees that:
            // 1. A quick detach+attach with the same deviceId is not swallowed by debouncing.
            // 2. Switching MTP -> Charging Only does not resurrect a dead handle via gomtp's cache.
            for id in affectedIds {
                manuallyDisconnected.remove(id)
                connectedManagers[id]?.resetForUSBStateChange(disposeBackend: true)
            }

        case .deviceChanged:
            for id in affectedIds {
                guard let manager = connectedManagers[id] else { continue }
                if manager.isConnectionBusy {
                    // Avoid aborting an in-progress Initialize/FetchStorages (e.g. our own SetConfiguration);
                    // verify again once the busy step completes.
                    deferredRescanIds.insert(id)
                } else if !manager.isTransferBusy {
                    manuallyDisconnected.remove(id)
                    manager.resetForUSBStateChange(disposeBackend: true)
                }
            }

        case .deviceAttached, .interfaceAttached:
            for id in affectedIds {
                manuallyDisconnected.remove(id)
                if let manager = connectedManagers[id], case .error = manager.connectionState {
                    manager.resetForUSBStateChange(disposeBackend: true)
                }
            }
        }

        // Also clear any manager stuck in `.error` when the USB event matches its vendor or lacks VID metadata.
        for (id, manager) in connectedManagers {
            guard case .error = manager.connectionState else { continue }
            let vendorMatches: Bool = {
                guard let eventVendor = event.vendorId, let parsed = parseDeviceId(id) else { return true }
                return parsed.vendorId == eventVendor
            }()
            if vendorMatches {
                manuallyDisconnected.remove(id)
                manager.resetForUSBStateChange(disposeBackend: true)
            }
        }

        scheduleDeviceScan(delay: 0.6, withFollowUp: true)
    }

    private func scheduleDeviceScan(delay: TimeInterval, withFollowUp: Bool) {
        deviceScanWorkItem?.cancel()
        followUpScanWorkItem?.cancel()

        let workItem = DispatchWorkItem { [weak self] in
            self?.fetchAvailableDevices()
        }
        deviceScanWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)

        if withFollowUp {
            let followUp = DispatchWorkItem { [weak self] in
                guard let self else { return }
                guard !self.isAnyTransferActive else { return }
                let hasPendingEnumeration = self.availableDevices.isEmpty
                    || self.lastScanWasIncomplete
                    || self.availableDevices.contains { device in
                        guard !self.manuallyDisconnected.contains(device.id) else { return false }
                        let state = self.connectedManagers[device.id]?.connectionState
                        return state == nil || state == .disconnected
                    }
                if hasPendingEnumeration {
                    self.fetchAvailableDevices()
                }
            }
            followUpScanWorkItem = followUp
            DispatchQueue.main.asyncAfter(deadline: .now() + max(delay + 1.2, 1.8), execute: followUp)
        }
    }

    private func parseDeviceId(_ deviceId: String) -> (vendorId: UInt16, productId: UInt16, serialNumber: String)? {
        let parts = deviceId.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count >= 2,
              let vid = UInt16(parts[0]),
              let pid = UInt16(parts[1]) else { return nil }
        let serial = parts.count >= 3 ? String(parts[2]) : ""
        return (vid, pid, serial)
    }

    private func physicalKey(for deviceId: String) -> String? {
        guard let parsed = parseDeviceId(deviceId), !parsed.serialNumber.isEmpty else { return nil }
        return "\(parsed.vendorId)|\(parsed.serialNumber)"
    }

    private func matchingManagedDeviceIds(for event: USBEvent) -> [String] {
        guard let eventVendor = event.vendorId else {
            return Array(connectedManagers.keys)
        }
        let eventSerial = event.serialNumber?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return connectedManagers.keys.filter { id in
            guard let parsed = parseDeviceId(id), parsed.vendorId == eventVendor else { return false }
            if !eventSerial.isEmpty && !parsed.serialNumber.isEmpty {
                return parsed.serialNumber == eventSerial
            }
            if let eventProduct = event.productId {
                return parsed.productId == eventProduct
            }
            return true
        }
    }

    // MARK: – Device List Callback Handler

    private func handleDeviceListDone(jsonPtr: UnsafeMutablePointer<CChar>?) {
        guard let jsonPtr else { return }
        let jsonString = String(cString: jsonPtr)
        DispatchQueue.main.async { [weak self] in self?.applyDeviceList(jsonString) }
    }

    private func applyDeviceList(_ jsonString: String) {
        defer {
            scanInFlight = false
            if scanRequested { scanRequested = false; fetchAvailableDevices() }
        }
        let envelope = (try? JSONSerialization.jsonObject(with: Data(jsonString.utf8))) as? [String: Any]
        let complete = envelope?["complete"] as? Bool == true
        lastScanWasIncomplete = !complete

        if let errorString = parseEnvelopeErrorOnly(jsonString) {
            print("MultiDeviceCoordinator: Error fetching available devices: \(errorString)")
            return
        }

        let devices: [MTPDeviceInfo]
        if let dataAny = parseEnvelopeData(jsonString) {
            let d = dataFromAny(dataAny)
            if dataAny is NSNull {
                devices = []
            } else if let decoded = try? JSONDecoder().decode([MTPDeviceInfo].self, from: d) {
                devices = decoded
            } else {
                print("MultiDeviceCoordinator: Failed to decode available devices payload")
                return
            }
        } else {
            return
        }

        print("MultiDeviceCoordinator: Found \(devices.count) devices (complete=\(complete))")
        do {
            self.availableDevices = complete ? devices : devices + self.availableDevices.filter { old in !devices.contains(where: { $0.id == old.id }) }
            if !complete {
                if isAnyTransferActive {
                    scanDeferredForTransfer = true
                } else {
                    self.deviceScanWorkItem?.cancel()
                    let retry = DispatchWorkItem { [weak self] in self?.fetchAvailableDevices() }
                    self.deviceScanWorkItem = retry
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: retry)
                }
            }

            // A device can reappear with the same USB identity but a dead
            // MTP session. Invalidate only the session probed by gomtp.
            if let invalidated = envelope?["invalidatedSessions"] as? [String: String] {
                for (id, session) in invalidated {
                    connectedManagers[id]?.invalidateBackendSession(session)
                }
            }

            // Check if any managed device disappeared from the bus
            let deviceIds = Set(devices.map(\.id))
            var removedIds: [String] = []
            var needsDeferredRescan = false

            for connectedId in Array(self.connectedManagers.keys) {
                guard complete, !deviceIds.contains(connectedId) else { continue }
                guard let manager = self.connectedManagers[connectedId] else { continue }
                let snapshotMatches = self.scanSnapshot[connectedId].map {
                    $0.0 == ObjectIdentifier(manager) && $0.1 == manager.connectionRevision
                } ?? false

                if !manager.isConnectionBusy && snapshotMatches {
                    print("MultiDeviceCoordinator: Active device \(connectedId) no longer present — removing session")
                    removedIds.append(connectedId)
                } else {
                    // Device disappeared while busy or its state changed mid-scan; re-verify shortly.
                    needsDeferredRescan = true
                    self.deferredRescanIds.insert(connectedId)
                }
            }

            let now = Date()
            for id in removedIds {
                if let physKey = self.physicalKey(for: id) {
                    self.recentlyRemovedByPhysicalKey[physKey] = (id, now)
                }
                if let manager = self.connectedManagers[id] {
                    manager.resetForUSBStateChange(disposeBackend: true)
                }
                self.connectedManagers.removeValue(forKey: id)
                self.managerConnectionCancellables.removeValue(forKey: id)
                self.managerTransferCancellables.removeValue(forKey: id)
                self.manuallyDisconnected.remove(id)
                self.pendingStorageSelection.removeValue(forKey: id)
                self.openSessionDeviceIds.remove(id)
                self.sessionWindows.removeValue(forKey: id)
            }

            // Expire stale physical-device migration entries
            self.recentlyRemovedByPhysicalKey = self.recentlyRemovedByPhysicalKey.filter {
                now.timeIntervalSince($0.value.timestamp) <= self.physicalMigrationWindow
            }

            // Detect physical device re-enumeration with a new productId (e.g. MTP <-> PTP <-> MTP+ADB)
            var newlyMigratedPairs: [(oldId: String, newId: String)] = []
            for device in devices {
                // If a previously migrated deviceId reappears directly, clear any stale forward mapping from it.
                if self.migratedDeviceIds[device.id] != nil {
                    self.migratedDeviceIds.removeValue(forKey: device.id)
                }
                if let physKey = self.physicalKey(for: device.id),
                   let previous = self.recentlyRemovedByPhysicalKey[physKey],
                   previous.deviceId != device.id {
                    self.recentlyRemovedByPhysicalKey.removeValue(forKey: physKey)
                    self.migratedDeviceIds[previous.deviceId] = device.id
                    // Flatten any earlier migration chain pointing to previous.deviceId
                    for (k, v) in self.migratedDeviceIds where v == previous.deviceId {
                        self.migratedDeviceIds[k] = device.id
                    }
                    newlyMigratedPairs.append((previous.deviceId, device.id))
                }
            }

            // Auto-connect: for any available device not manually disconnected and currently unconnected.
            // Retrying after `.error` is driven strictly by USB state change events (which reset `.error` to `.disconnected`)
            // or explicit user action.
            for device in devices {
                if !self.manuallyDisconnected.contains(device.id),
                   self.connectedManagers[device.id] == nil || self.connectedManagers[device.id]?.connectionState == .disconnected {
                    print("MultiDeviceCoordinator: Auto-connecting to \(device.id)")
                    self.connectDevice(device.id)
                }
            }

            // Migrate any AppKit-owned device window to the replacement deviceId after connectDevice creates its manager.
            for pair in newlyMigratedPairs {
                AppKitWindowManager.shared.migrateWindow(from: pair.oldId, to: pair.newId, coordinator: self)
            }

            if needsDeferredRescan {
                self.scheduleDeviceScan(delay: 1.0, withFollowUp: false)
            }
        }
    }

    // MARK: – JSON Parsing Helpers (duplicated from MTPManager for independence)

    private func parseEnvelope(_ jsonString: String) -> (error: String?, data: Any?) {
        guard let data = jsonString.data(using: .utf8),
            let obj = try? JSONSerialization.jsonObject(with: data, options: []),
            let dict = obj as? [String: Any]
        else {
            return ("Invalid gomtp JSON", nil)
        }
        let errorString = (dict["error"] as? String) ?? ""
        let errorTypeString = (dict["errorType"] as? String) ?? ""
        let dataAny = dict["data"]
        if !errorString.isEmpty && !errorTypeString.isEmpty {
            return ("\(errorTypeString): \(errorString)", dataAny)
        }
        if !errorString.isEmpty { return (errorString, dataAny) }
        if !errorTypeString.isEmpty { return (errorTypeString, dataAny) }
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

    private func dataFromAny(_ any: Any) -> Data {
        guard JSONSerialization.isValidJSONObject(any) else { return Data() }
        return (try? JSONSerialization.data(withJSONObject: any, options: [])) ?? Data()
    }
}
