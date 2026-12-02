import Cocoa
import Combine
import SwiftUI

class AppKitWindowManager: NSObject, NSWindowDelegate {
    static let shared = AppKitWindowManager()

    // A nil key owns the unbound window used for sharing or Dock reopen.
    private var windows: [String?: NSWindow] = [:]
    private weak var coordinator: MultiDeviceCoordinator?
    private var titleObservers: [String: AnyCancellable] = [:]

    func openWindow(for deviceId: String?, coordinator: MultiDeviceCoordinator, viewModeSettings: ViewModeSettings) {
        self.coordinator = coordinator

        if let existing = windows[deviceId] {
            if existing.isMiniaturized { existing.deminiaturize(nil) }
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let rootView = MainView(deviceId: deviceId)
            .environmentObject(coordinator)
            .environmentObject(viewModeSettings)

        let hostingController = NSHostingController(rootView: rootView)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )

        window.title = deviceId.flatMap { coordinator.connectedManagers[$0]?.deviceDisplayName } ?? "SwiftMTP"
        window.contentViewController = hostingController
        window.center()
        window.isReleasedWhenClosed = false
        window.delegate = self

        // Native tabbing
        window.tabbingMode = .preferred
        window.tabbingIdentifier = "SwiftMTPDeviceSession"

        // If there's an existing window with same tabbing identifier, add as tab
        if let firstWindow = NSApplication.shared.windows.first(where: {
            $0.tabbingIdentifier == "SwiftMTPDeviceSession" && $0 != window && $0.isVisible
        }) {
            firstWindow.addTabbedWindow(window, ordered: .above)
        }

        windows[deviceId] = window

        // Observe connection state to update window title when device name becomes available
        if let deviceId, let manager = coordinator.connectedManagers[deviceId] {
            titleObservers[deviceId] = manager.$connectionState
                .receive(on: DispatchQueue.main)
                .sink { [weak self, weak window] state in
                    guard let window else {
                        self?.titleObservers.removeValue(forKey: deviceId)
                        return
                    }
                    if case .connected(let device) = state {
                        window.title = device.name
                    }
                }
        }

        window.makeKeyAndOrderFront(nil)
    }

    /// Migrates an open device window when the same physical device re-enumerates with a new productId/deviceId
    /// (for example after switching between MTP / PTP / MTP+ADB on the device).
    func migrateWindow(from oldDeviceId: String, to newDeviceId: String, coordinator: MultiDeviceCoordinator) {
        guard oldDeviceId != newDeviceId, let window = windows.removeValue(forKey: oldDeviceId) else { return }
        titleObservers.removeValue(forKey: oldDeviceId)
        windows[newDeviceId] = window

        if let manager = coordinator.connectedManagers[newDeviceId] {
            window.title = manager.deviceDisplayName
            titleObservers[newDeviceId] = manager.$connectionState
                .receive(on: DispatchQueue.main)
                .sink { [weak self, weak window] state in
                    guard let window else {
                        self?.titleObservers.removeValue(forKey: newDeviceId)
                        return
                    }
                    if case .connected(let device) = state {
                        window.title = device.name
                    }
                }
        }
    }

    // NSWindowDelegate
    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if let entry = windows.first(where: { $0.value === window }) {
            if let deviceId = entry.key {
                coordinator?.unregisterOpenSession(deviceId, window: window)
                titleObservers.removeValue(forKey: deviceId)
            }
            // MainView unregisters any session adopted by an unbound window.
            windows.removeValue(forKey: entry.key)
        }
    }
}
