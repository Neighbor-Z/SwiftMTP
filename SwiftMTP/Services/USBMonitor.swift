import Foundation
import IOKit
import IOKit.usb

/// Structured USB state change event emitted by `USBMonitor`.
struct USBEvent {
    enum Kind: String {
        case deviceAttached
        case deviceDetached
        case interfaceAttached
        case interfaceDetached
        case deviceChanged
    }

    let kind: Kind
    let vendorId: UInt16?
    let productId: UInt16?
    let serialNumber: String?
    let locationId: UInt32?
    let interfaceClass: UInt8?
    let deviceName: String?

    /// Matches `MTPDeviceInfo.id` ("vendorId|productId|serialNumber") when VID/PID are known.
    var deviceId: String? {
        guard let vendorId, let productId else { return nil }
        return "\(vendorId)|\(productId)|\(serialNumber ?? "")"
    }

    var isAttached: Bool {
        kind == .deviceAttached || kind == .interfaceAttached
    }

    var isDetachOrChange: Bool {
        switch kind {
        case .deviceDetached, .interfaceDetached, .deviceChanged:
            return true
        case .deviceAttached, .interfaceAttached:
            return false
        }
    }
}

/// Monitors USB device and interface insertion, removal, and reconfiguration events using IOKit.
/// Also provides USB protocol version detection (USB 2.0/3.0/3.1/3.2).
class USBMonitor {
    
    // MARK: - Closure Types
    typealias USBEventCallback = (_ event: USBEvent) -> Void

    // MARK: - Internal Tracking Types
    private struct CachedUSBEntry {
        let vendorId: UInt16?
        let productId: UInt16?
        let serialNumber: String?
        let locationId: UInt32?
        let interfaceClass: UInt8?
        let deviceName: String?
    }

    private final class InterestContext {
        weak var monitor: USBMonitor?
        let entryId: UInt64
        let info: CachedUSBEntry

        init(monitor: USBMonitor, entryId: UInt64, info: CachedUSBEntry) {
            self.monitor = monitor
            self.entryId = entryId
            self.info = info
        }
    }

    private struct InterestRegistration {
        let notification: io_object_t
        let context: InterestContext
    }

    // IOKit USB bus/reconfiguration message constants (from IOKit/usb/USB.h & IOUSBHostFamilyDefinitions.h)
    private static let msgServiceIsTerminated: UInt32 = 0xe000_0010
    private static let msgUSBPortHasBeenReset: UInt32 = 0xe000_400a
    private static let msgUSBCompositeDriverReconfigured: UInt32 = 0xe000_4011
    private static let msgUSBConfigurationSetLegacy: UInt32 = 0xe000_4022
    private static let msgUSBHostConfigurationSet: UInt32 = 0xe000_5000
    private static let appleVendorID: UInt16 = 0x05ac // 1452

    // MARK: - Properties
    private var notificationPort: IONotificationPortRef?
    private var matchedIterator: io_iterator_t = IO_OBJECT_NULL
    private var terminatedIterator: io_iterator_t = IO_OBJECT_NULL
    private var interfaceMatchedIterator: io_iterator_t = IO_OBJECT_NULL
    private var interfaceTerminatedIterator: io_iterator_t = IO_OBJECT_NULL
    private var runLoopSource: CFRunLoopSource?
    private var eventCallback: USBEventCallback?
    private var isMonitoring = false
    private let monitoredServiceClass = "IOUSBHostDevice"
    private let monitoredInterfaceClass = "IOUSBHostInterface"

    /// Cached metadata keyed by IORegistryEntryID so termination events retain VID/PID/Serial
    /// even after the kernel unlinks the entry from `kIOServicePlane`.
    private var trackedEntries: [UInt64: CachedUSBEntry] = [:]
    private var deviceInterestRegistrations: [UInt64: InterestRegistration] = [:]

    // MARK: - Initialization
    init(eventCallback: USBEventCallback? = nil) {
        self.eventCallback = eventCallback
    }
    
    deinit {
        stopMonitoring()
    }
    
    // MARK: - Public Methods
    
    /// Starts monitoring USB device and interface attach/detach/reconfiguration events.
    func startMonitoring() {
        guard !isMonitoring else { return }
        
        // Create notification port
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else {
            print("USBMonitor: Failed to create notification port")
            return
        }
        self.notificationPort = port
        
        // Add to main run loop
        let source = IONotificationPortGetRunLoopSource(port).takeUnretainedValue()
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        self.runLoopSource = source
        
        // 1. Device attachment notifications (IOUSBHostDevice)
        guard let matchingDict = IOServiceMatching(monitoredServiceClass) else {
            print("USBMonitor: Failed to create device matching dictionary")
            cleanupNotifications()
            return
        }
        let attachStatus = IOServiceAddMatchingNotification(
            port,
            kIOMatchedNotification,
            matchingDict as CFDictionary,
            { (refcon, iterator) in
                let monitor = Unmanaged<USBMonitor>.fromOpaque(refcon!).takeUnretainedValue()
                monitor.handleDeviceAttached(iterator: iterator)
            },
            Unmanaged.passUnretained(self).toOpaque(),
            &matchedIterator
        )
        if attachStatus != KERN_SUCCESS {
            print("USBMonitor: Failed to register device attachment notification")
            cleanupNotifications()
            return
        }
        drainInitialIterator(matchedIterator, isDevice: true, registerInterest: true)

        // 2. Device termination notifications (IOUSBHostDevice)
        guard let terminatedDict = IOServiceMatching(monitoredServiceClass) else {
            print("USBMonitor: Failed to create device termination dictionary")
            cleanupNotifications()
            return
        }
        let terminateStatus = IOServiceAddMatchingNotification(
            port,
            kIOTerminatedNotification,
            terminatedDict as CFDictionary,
            { (refcon, iterator) in
                let monitor = Unmanaged<USBMonitor>.fromOpaque(refcon!).takeUnretainedValue()
                monitor.handleDeviceDetached(iterator: iterator)
            },
            Unmanaged.passUnretained(self).toOpaque(),
            &terminatedIterator
        )
        if terminateStatus != KERN_SUCCESS {
            print("USBMonitor: Failed to register device termination notification")
            cleanupNotifications()
            return
        }
        drainAndReleaseIterator(terminatedIterator)

        // 3. Interface attachment notifications (IOUSBHostInterface)
        // Captures USB mode switches (Charging <-> MTP <-> PTP <-> ADB) where
        // the parent IOUSBHostDevice stays alive and only child interfaces change.
        if let ifaceMatchDict = IOServiceMatching(monitoredInterfaceClass) {
            let status = IOServiceAddMatchingNotification(
                port,
                kIOMatchedNotification,
                ifaceMatchDict as CFDictionary,
                { (refcon, iterator) in
                    let monitor = Unmanaged<USBMonitor>.fromOpaque(refcon!).takeUnretainedValue()
                    monitor.handleInterfaceAttached(iterator: iterator)
                },
                Unmanaged.passUnretained(self).toOpaque(),
                &interfaceMatchedIterator
            )
            if status == KERN_SUCCESS {
                drainInitialIterator(interfaceMatchedIterator, isDevice: false, registerInterest: false)
            } else {
                print("USBMonitor: Warning - failed to register interface attachment notification")
            }
        }

        // 4. Interface termination notifications (IOUSBHostInterface)
        if let ifaceTermDict = IOServiceMatching(monitoredInterfaceClass) {
            let status = IOServiceAddMatchingNotification(
                port,
                kIOTerminatedNotification,
                ifaceTermDict as CFDictionary,
                { (refcon, iterator) in
                    let monitor = Unmanaged<USBMonitor>.fromOpaque(refcon!).takeUnretainedValue()
                    monitor.handleInterfaceDetached(iterator: iterator)
                },
                Unmanaged.passUnretained(self).toOpaque(),
                &interfaceTerminatedIterator
            )
            if status == KERN_SUCCESS {
                drainAndReleaseIterator(interfaceTerminatedIterator)
            } else {
                print("USBMonitor: Warning - failed to register interface termination notification")
            }
        }

        isMonitoring = true
        print("USBMonitor: Started monitoring (IOUSBHostDevice + IOUSBHostInterface + GeneralInterest)")
    }
    
    /// Stops monitoring USB device events.
    func stopMonitoring() {
        guard isMonitoring else { return }
        cleanupNotifications()
        isMonitoring = false
        print("USBMonitor: Stopped monitoring")
    }

    private func cleanupNotifications() {
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            self.runLoopSource = nil
        }

        for (_, registration) in deviceInterestRegistrations {
            if registration.notification != IO_OBJECT_NULL {
                IOObjectRelease(registration.notification)
            }
        }
        deviceInterestRegistrations.removeAll()
        trackedEntries.removeAll()

        if matchedIterator != IO_OBJECT_NULL {
            IOObjectRelease(matchedIterator)
            matchedIterator = IO_OBJECT_NULL
        }
        
        if terminatedIterator != IO_OBJECT_NULL {
            IOObjectRelease(terminatedIterator)
            terminatedIterator = IO_OBJECT_NULL
        }
        
        if interfaceMatchedIterator != IO_OBJECT_NULL {
            IOObjectRelease(interfaceMatchedIterator)
            interfaceMatchedIterator = IO_OBJECT_NULL
        }
        if interfaceTerminatedIterator != IO_OBJECT_NULL {
            IOObjectRelease(interfaceTerminatedIterator)
            interfaceTerminatedIterator = IO_OBJECT_NULL
        }

        if let port = notificationPort {
            IONotificationPortDestroy(port)
            self.notificationPort = nil
        }
    }

    // MARK: - Private Event Handlers

    private func drainInitialIterator(_ iterator: io_iterator_t, isDevice: Bool, registerInterest: Bool) {
        var entry = IOIteratorNext(iterator)
        while entry != IO_OBJECT_NULL {
            defer {
                IOObjectRelease(entry)
                entry = IOIteratorNext(iterator)
            }
            let info = readEntryInfo(entry, includeParentLookup: !isDevice)
            if let entryId = registryEntryID(entry) {
                trackedEntries[entryId] = info
                if registerInterest {
                    registerGeneralInterest(for: entry, entryId: entryId, info: info)
                }
            }
        }
    }

    private func drainAndReleaseIterator(_ iterator: io_iterator_t) {
        var entry = IOIteratorNext(iterator)
        while entry != IO_OBJECT_NULL {
            IOObjectRelease(entry)
            entry = IOIteratorNext(iterator)
        }
    }

    /// Handles device attachment notification
    private func handleDeviceAttached(iterator: io_iterator_t) {
        var device = IOIteratorNext(iterator)
        while device != IO_OBJECT_NULL {
            defer {
                IOObjectRelease(device)
                device = IOIteratorNext(iterator)
            }

            let info = readEntryInfo(device, includeParentLookup: false)
            if let entryId = registryEntryID(device) {
                trackedEntries[entryId] = info
                registerGeneralInterest(for: device, entryId: entryId, info: info)
            }

            // Skip built-in Apple USB peripherals/hubs to avoid unnecessary rescans.
            if info.vendorId == Self.appleVendorID { continue }

            if let name = info.deviceName {
                print("USBMonitor: Device attached - \(name) (vid=\(info.vendorId.map(String.init) ?? "?"), pid=\(info.productId.map(String.init) ?? "?"))")
            }

            emitEvent(makeEvent(kind: .deviceAttached, info: info))
        }
    }
    
    /// Handles device detachment notification
    private func handleDeviceDetached(iterator: io_iterator_t) {
        var device = IOIteratorNext(iterator)
        while device != IO_OBJECT_NULL {
            defer {
                IOObjectRelease(device)
                device = IOIteratorNext(iterator)
            }

            let entryId = registryEntryID(device)
            let cached = entryId.flatMap { trackedEntries.removeValue(forKey: $0) }
            if let entryId {
                unregisterGeneralInterest(for: entryId)
            }
            let info = mergeEntryInfo(primary: readEntryInfo(device, includeParentLookup: false), fallback: cached)

            if info.vendorId == Self.appleVendorID { continue }

            if let name = info.deviceName {
                print("USBMonitor: Device detached - \(name) (vid=\(info.vendorId.map(String.init) ?? "?"), pid=\(info.productId.map(String.init) ?? "?"))")
            }

            emitEvent(makeEvent(kind: .deviceDetached, info: info))
        }
    }

    /// Handles USB interface attachment notification
    private func handleInterfaceAttached(iterator: io_iterator_t) {
        var iface = IOIteratorNext(iterator)
        while iface != IO_OBJECT_NULL {
            defer {
                IOObjectRelease(iface)
                iface = IOIteratorNext(iterator)
            }

            let info = readEntryInfo(iface, includeParentLookup: true)
            if let entryId = registryEntryID(iface) {
                trackedEntries[entryId] = info
            }

            if info.vendorId == Self.appleVendorID { continue }

            print("USBMonitor: Interface attached - \(info.deviceName ?? "unknown") (vid=\(info.vendorId.map(String.init) ?? "?"), pid=\(info.productId.map(String.init) ?? "?"), class=\(info.interfaceClass.map(String.init) ?? "?"))")
            emitEvent(makeEvent(kind: .interfaceAttached, info: info))
        }
    }

    /// Handles USB interface termination notification
    private func handleInterfaceDetached(iterator: io_iterator_t) {
        var iface = IOIteratorNext(iterator)
        while iface != IO_OBJECT_NULL {
            defer {
                IOObjectRelease(iface)
                iface = IOIteratorNext(iterator)
            }

            let entryId = registryEntryID(iface)
            let cached = entryId.flatMap { trackedEntries.removeValue(forKey: $0) }
            let info = mergeEntryInfo(primary: readEntryInfo(iface, includeParentLookup: true), fallback: cached)

            if info.vendorId == Self.appleVendorID { continue }

            print("USBMonitor: Interface detached - \(info.deviceName ?? "unknown") (vid=\(info.vendorId.map(String.init) ?? "?"), pid=\(info.productId.map(String.init) ?? "?"), class=\(info.interfaceClass.map(String.init) ?? "?"))")
            emitEvent(makeEvent(kind: .interfaceDetached, info: info))
        }
    }

    /// Registers `kIOGeneralInterest` on external USB devices to catch USB port resets and reconfigurations.
    private func registerGeneralInterest(for device: io_object_t, entryId: UInt64, info: CachedUSBEntry) {
        guard let port = notificationPort else { return }
        guard info.vendorId != Self.appleVendorID else { return }
        guard deviceInterestRegistrations[entryId] == nil else { return }

        let context = InterestContext(monitor: self, entryId: entryId, info: info)
        var notification: io_object_t = IO_OBJECT_NULL
        let status = IOServiceAddInterestNotification(
            port,
            device,
            kIOGeneralInterest,
            { (refcon, _, messageType, _) in
                guard let refcon else { return }
                let ctx = Unmanaged<InterestContext>.fromOpaque(refcon).takeUnretainedValue()
                ctx.monitor?.handleDeviceInterestMessage(
                    messageType: UInt32(bitPattern: Int32(bitPattern: messageType)),
                    context: ctx
                )
            },
            Unmanaged.passUnretained(context).toOpaque(),
            &notification
        )

        if status == KERN_SUCCESS, notification != IO_OBJECT_NULL {
            deviceInterestRegistrations[entryId] = InterestRegistration(notification: notification, context: context)
        }
    }

    private func unregisterGeneralInterest(for entryId: UInt64) {
        guard let reg = deviceInterestRegistrations.removeValue(forKey: entryId) else { return }
        if reg.notification != IO_OBJECT_NULL {
            IOObjectRelease(reg.notification)
        }
    }

    private func handleDeviceInterestMessage(messageType: UInt32, context: InterestContext) {
        switch messageType {
        case Self.msgServiceIsTerminated:
            unregisterGeneralInterest(for: context.entryId)
        case Self.msgUSBPortHasBeenReset,
             Self.msgUSBCompositeDriverReconfigured,
             Self.msgUSBConfigurationSetLegacy,
             Self.msgUSBHostConfigurationSet:
            print("USBMonitor: Device USB state changed (msg=0x\(String(messageType, radix: 16)), vid=\(context.info.vendorId.map(String.init) ?? "?"), pid=\(context.info.productId.map(String.init) ?? "?"))")
            emitEvent(makeEvent(kind: .deviceChanged, info: context.info))
        default:
            break
        }
    }

    private func emitEvent(_ event: USBEvent) {
        DispatchQueue.main.async { [weak self] in
            self?.eventCallback?(event)
        }
    }

    private func makeEvent(kind: USBEvent.Kind, info: CachedUSBEntry) -> USBEvent {
        USBEvent(
            kind: kind,
            vendorId: info.vendorId,
            productId: info.productId,
            serialNumber: info.serialNumber,
            locationId: info.locationId,
            interfaceClass: info.interfaceClass,
            deviceName: info.deviceName
        )
    }

    private func registryEntryID(_ entry: io_object_t) -> UInt64? {
        var entryID: UInt64 = 0
        let status = IORegistryEntryGetRegistryEntryID(entry, &entryID)
        return status == KERN_SUCCESS ? entryID : nil
    }

    private func readEntryInfo(_ entry: io_object_t, includeParentLookup: Bool) -> CachedUSBEntry {
        var vendorId = numericProperty(from: entry, keys: ["idVendor"]).flatMap { UInt16(exactly: $0) }
        var productId = numericProperty(from: entry, keys: ["idProduct"]).flatMap { UInt16(exactly: $0) }
        var serialNumber = stringProperty(from: entry, keys: ["USB Serial Number", "kUSBSerialNumberString"])
        var locationId = numericProperty(from: entry, keys: ["locationID"]).map { UInt32(truncatingIfNeeded: $0) }
        let interfaceClass = numericProperty(from: entry, keys: ["bInterfaceClass"]).flatMap { UInt8(exactly: $0) }
        var deviceName = stringProperty(from: entry, keys: ["USB Product Name", "kUSBProductString"]) ?? getDeviceName(entry)

        if includeParentLookup && (vendorId == nil || productId == nil || serialNumber == nil || locationId == nil) {
            var current = entry
            var ownedParents: [io_object_t] = []
            defer {
                for parent in ownedParents { IOObjectRelease(parent) }
            }
            for _ in 0..<2 {
                guard let parent = getParentEntry(current) else { break }
                ownedParents.append(parent)
                if vendorId == nil {
                    vendorId = numericProperty(from: parent, keys: ["idVendor"]).flatMap { UInt16(exactly: $0) }
                }
                if productId == nil {
                    productId = numericProperty(from: parent, keys: ["idProduct"]).flatMap { UInt16(exactly: $0) }
                }
                if serialNumber == nil {
                    serialNumber = stringProperty(from: parent, keys: ["USB Serial Number", "kUSBSerialNumberString"])
                }
                if locationId == nil {
                    locationId = numericProperty(from: parent, keys: ["locationID"]).map { UInt32(truncatingIfNeeded: $0) }
                }
                if deviceName == nil || deviceName == getDeviceName(entry) {
                    if let parentName = stringProperty(from: parent, keys: ["USB Product Name", "kUSBProductString"]) ?? getDeviceName(parent) {
                        deviceName = parentName
                    }
                }
                if vendorId != nil && productId != nil && serialNumber != nil && locationId != nil {
                    break
                }
                current = parent
            }
        }

        return CachedUSBEntry(
            vendorId: vendorId,
            productId: productId,
            serialNumber: serialNumber,
            locationId: locationId,
            interfaceClass: interfaceClass,
            deviceName: deviceName
        )
    }

    private func mergeEntryInfo(primary: CachedUSBEntry, fallback: CachedUSBEntry?) -> CachedUSBEntry {
        guard let fallback else { return primary }
        return CachedUSBEntry(
            vendorId: primary.vendorId ?? fallback.vendorId,
            productId: primary.productId ?? fallback.productId,
            serialNumber: primary.serialNumber ?? fallback.serialNumber,
            locationId: primary.locationId ?? fallback.locationId,
            interfaceClass: primary.interfaceClass ?? fallback.interfaceClass,
            deviceName: primary.deviceName ?? fallback.deviceName
        )
    }

    /// Gets the device name from IOKit device object
    private func getDeviceName(_ device: io_object_t) -> String? {
        var name = [CChar](repeating: 0, count: 128)
        let result = IORegistryEntryGetName(device, &name)
        
        if result == KERN_SUCCESS {
            return String(cString: name)
        }
        return nil
    }
    
    // MARK: - USB Protocol Detection

    typealias USBDetectionResult = (protocolName: String, speedMbps: Int, maxSpeedBytesPerSecond: Double)
    
    /// Detects the USB protocol version for a given device
    /// Returns tuple of (USBProtocol, speedInMbps)
    func detectUSBProtocol(for device: io_object_t) -> USBDetectionResult {
        guard device != IO_OBJECT_NULL else {
            return ("Unknown", 0, 42_000_000)
        }

        if let detected = detectUSBProtocolDirectly(for: device) {
            print("USBMonitor: Detected protocol - \(detected.protocolName), \(detected.speedMbps) Mbps")
            return detected
        }

        if let parent = getParentEntry(device) {
            defer { IOObjectRelease(parent) }
            if let detected = detectUSBProtocolDirectly(for: parent) {
                print("USBMonitor: Detected parent protocol - \(detected.protocolName), \(detected.speedMbps) Mbps")
                return detected
            }
        }

        return ("Unknown", 0, 42_000_000)
    }

    /// Scans currently connected USB devices and returns the fastest detected protocol.
    /// This is used when creating an MTP device model after a successful connect.
    func detectCurrentUSBProtocol(productHint: String? = nil, manufacturerHint: String? = nil) -> USBDetectionResult {
        if let hostResult = detectCurrentUSBProtocol(
            serviceClasses: [monitoredServiceClass],
            productHint: productHint,
            manufacturerHint: manufacturerHint
        ) {
            return hostResult
        }

        if let legacyResult = detectCurrentUSBProtocol(
            serviceClasses: ["IOUSBDevice"],
            productHint: productHint,
            manufacturerHint: manufacturerHint
        ) {
            return legacyResult
        }

        return ("Unknown", 0, 42_000_000)
    }

    private func detectCurrentUSBProtocol(
        serviceClasses: [String],
        productHint: String?,
        manufacturerHint: String?
    ) -> USBDetectionResult? {
        var bestMatch: (score: Int, result: USBDetectionResult)? = nil

        for serviceClass in serviceClasses {
            guard let matchingDict = IOServiceMatching(serviceClass) else { continue }

            var iterator: io_iterator_t = IO_OBJECT_NULL
            let result = IOServiceGetMatchingServices(kIOMainPortDefault, matchingDict, &iterator)
            guard result == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(iterator) }

            var device = IOIteratorNext(iterator)
            while device != IO_OBJECT_NULL {
                let detected = detectUSBProtocol(for: device)
                let score = scoreCandidateDevice(
                    device,
                    detected: detected,
                    productHint: productHint,
                    manufacturerHint: manufacturerHint
                )

                if let currentBest = bestMatch {
                    if score > currentBest.score || (score == currentBest.score && detected.speedMbps > currentBest.result.speedMbps) {
                        bestMatch = (score, detected)
                    }
                } else {
                    bestMatch = (score, detected)
                }

                IOObjectRelease(device)
                device = IOIteratorNext(iterator)
            }
        }

        return bestMatch?.result
    }

    private func detectUSBProtocolDirectly(for entry: io_object_t) -> USBDetectionResult? {
        if let linkSpeed = numericProperty(from: entry, keys: ["UsbLinkSpeed", "USBLinkSpeed", "LinkSpeed"]) {
            let speedMbps = normalizeLinkSpeedToMbps(linkSpeed)
            let protocolName = protocolName(forSpeedMbps: speedMbps)
            return detectionResult(protocolName: protocolName, speedMbps: speedMbps)
        }

        if let speedString = stringProperty(from: entry, keys: ["USBDeviceSpeed", "DeviceSpeed", "Speed"]) {
            return parseSpeed(speedString)
        }

        if let deviceSpeed = numericProperty(from: entry, keys: ["Device Speed"]),
           let detected = parseDeviceSpeedCode(deviceSpeed) {
            return detected
        }

        if let protocolName = controllerProtocolName(for: entry) {
            return detectionResult(protocolName: protocolName, speedMbps: speedMbps(forProtocolName: protocolName))
        }

        return nil
    }

    /// Parses speed string and returns protocol version and Mbps
    private func parseSpeed(_ speed: String) -> USBDetectionResult {
        let lowercased = speed.lowercased().replacingOccurrences(of: " ", with: "")
        switch lowercased {
        case "low", "lowspeed":
            return ("USB 2.0", 1, 42_000_000)
        case "full", "fullspeed":
            return ("USB 2.0", 12, 42_000_000)
        case "high", "highspeed":
            return ("USB 2.0", 480, 42_000_000)
        case "superspeed", "ss":
            return ("USB 3.0", 5_000, 437_500_000)
        case let s where s.contains("superspeedplus") || s.contains("ssp"):
            if lowercased.contains("10") {
                return ("USB 3.1", 10_000, 875_000_000)
            } else if lowercased.contains("20") {
                return ("USB 3.2", 20_000, 1_750_000_000)
            }
            return ("USB 3.1", 10_000, 875_000_000)
        default:
            if let numericSpeed = parseNumericSpeed(lowercased) {
                switch numericSpeed {
                case 20_000...:
                    return ("USB 3.2", numericSpeed, 1_750_000_000)
                case 10_000...:
                    return ("USB 3.1", numericSpeed, 875_000_000)
                case 5_000...:
                    return ("USB 3.0", numericSpeed, 437_500_000)
                case 480...:
                    return ("USB 2.0", numericSpeed, 42_000_000)
                case 12...:
                    return ("USB 2.0", numericSpeed, 42_000_000)
                case 1...:
                    return ("USB 2.0", numericSpeed, 42_000_000)
                default:
                    break
                }
            }

            // Keep unknown speed conservative to avoid false protocol/speed display.
            return ("Unknown", 0, 42_000_000)
        }
    }

    private func parseNumericSpeed(_ rawValue: String) -> Int? {
        let digits = rawValue.filter(\.isNumber)
        guard let value = Int(digits), value > 0 else { return nil }

        if rawValue.contains("gbps") || rawValue.contains("gbit") {
            return value * 1_000
        }

        return value
    }

    private func parseDeviceSpeedCode(_ value: Int) -> USBDetectionResult? {
        switch value {
        case 0:
            return ("USB 2.0", 1, 42_000_000)
        case 1:
            return ("USB 2.0", 12, 42_000_000)
        case 2:
            return ("USB 2.0", 480, 42_000_000)
        case 3:
            return ("USB 3.0", 5_000, 437_500_000)
        case 4:
            return ("USB 3.1", 10_000, 875_000_000)
        case 5:
            return ("USB 3.2", 20_000, 1_750_000_000)
        default:
            return nil
        }
    }

    private func numericProperty(from entry: io_object_t, keys: [String]) -> Int? {
        for key in keys {
            if let value = getProperty(entry, key: key as CFString) {
                switch value {
                case let number as NSNumber:
                    return number.intValue
                case let string as String:
                    let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let decimal = Int(trimmed) {
                        return decimal
                    }
                    if trimmed.hasPrefix("0x"), let hex = Int(trimmed.dropFirst(2), radix: 16) {
                        return hex
                    }
                default:
                    break
                }
            }
        }
        return nil
    }

    private func stringProperty(from entry: io_object_t, keys: [String]) -> String? {
        for key in keys {
            if let value = getProperty(entry, key: key as CFString) {
                switch value {
                case let string as String:
                    if !string.isEmpty { return string }
                case let number as NSNumber:
                    return number.stringValue
                default:
                    break
                }
            }
        }
        return nil
    }

    private func protocolName(forSpeedMbps speedMbps: Int) -> String {
        switch speedMbps {
        case 20_000...:
            return "USB 3.2"
        case 10_000...:
            return "USB 3.1"
        case 5_000...:
            return "USB 3.0"
        case 1...:
            return "USB 2.0"
        default:
            return "Unknown"
        }
    }

    private func controllerProtocolName(for entry: io_object_t) -> String? {
        if let revision = stringProperty(from: entry, keys: ["UsbHostControllerProtocolRevision"]) {
            return parseControllerProtocolRevision(revision)
        }

        if let parent = getParentEntry(entry) {
            defer { IOObjectRelease(parent) }
            return controllerProtocolName(for: parent)
        }

        return nil
    }

    private func parseControllerProtocolRevision(_ rawValue: String) -> String? {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        switch trimmed {
        case "2", "2.0":
            return "USB 2.0"
        case "3", "3.0":
            return "USB 3.0"
        case "3.1":
            return "USB 3.1"
        case "3.2":
            return "USB 3.2"
        default:
            return nil
        }
    }

    private func speedMbps(forProtocolName protocolName: String) -> Int {
        switch protocolName {
        case "USB 3.2":
            return 20_000
        case "USB 3.1":
            return 10_000
        case "USB 3.0":
            return 5_000
        case "USB 2.0":
            return 480
        default:
            return 0
        }
    }

    private func detectionResult(protocolName: String, speedMbps: Int) -> USBDetectionResult {
        switch protocolName {
        case "USB 3.2":
            return (protocolName, max(speedMbps, 20_000), 1_750_000_000)
        case "USB 3.1":
            return (protocolName, max(speedMbps, 10_000), 875_000_000)
        case "USB 3.0":
            return (protocolName, max(speedMbps, 5_000), 437_500_000)
        case "USB 2.0":
            return (protocolName, max(speedMbps, 1), 42_000_000)
        default:
            return ("Unknown", 0, 42_000_000)
        }
    }

    private func normalizeLinkSpeedToMbps(_ rawValue: Int) -> Int {
        if rawValue >= 1_000_000 {
            return max(1, Int(round(Double(rawValue) / 1_000_000.0)))
        }
        return rawValue
    }

    private func scoreCandidateDevice(
        _ device: io_object_t,
        detected: USBDetectionResult,
        productHint: String?,
        manufacturerHint: String?
    ) -> Int {
        let texts = [
            stringProperty(from: device, keys: ["USB Product Name", "kUSBProductString"]),
            stringProperty(from: device, keys: ["USB Vendor Name", "kUSBVendorString"]),
            getDeviceName(device)
        ]
        .compactMap { $0?.lowercased() }

        let productHint = productHint?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let manufacturerHint = manufacturerHint?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        var score = detected.speedMbps
        var matchedHint = false

        if let productHint, !productHint.isEmpty {
            if texts.contains(where: { $0.contains(productHint) || productHint.contains($0) }) {
                score += 50_000
                matchedHint = true
            }
        }

        if let manufacturerHint, !manufacturerHint.isEmpty {
            if texts.contains(where: { $0.contains(manufacturerHint) || manufacturerHint.contains($0) }) {
                score += 20_000
                matchedHint = true
            }
        }

        if numericProperty(from: device, keys: ["UsbLinkSpeed", "USBLinkSpeed", "LinkSpeed"]) != nil {
            // Prefer the node that reports the negotiated link speed directly.
            score += 100_000
        }

        if (productHint?.isEmpty == false || manufacturerHint?.isEmpty == false), !matchedHint {
            score -= 25_000
        }

        if let vendorId = numericProperty(from: device, keys: ["idVendor"]), vendorId != 1452 {
            score += 5_000
        }

        return score
    }
    
    /// Gets a property value from an IOKit registry entry
    private func getProperty(_ entry: io_object_t, key: CFString) -> Any? {
        guard let property = IORegistryEntryCreateCFProperty(entry, key, kCFAllocatorDefault, 0) else {
            return nil
        }
        return property.takeRetainedValue()
    }
    
    /// Gets the parent entry in the IORegistry
    private func getParentEntry(_ entry: io_object_t) -> io_object_t? {
        var parent: io_registry_entry_t = IO_OBJECT_NULL
        let result = IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent)
        guard result == KERN_SUCCESS, parent != IO_OBJECT_NULL else {
            return nil
        }
        return parent
    }
    
}
