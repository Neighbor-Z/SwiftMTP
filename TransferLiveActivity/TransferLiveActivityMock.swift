#if DEBUG
import Foundation
import Observation
import SwiftUI
import AppKit

/// Temporary debug harness. Never changes MTPManager or calls the USB backend.
@available(macOS 27.3, *)
@MainActor
@Observable
final class TransferLiveActivityMock {
    static let shared = TransferLiveActivityMock()

    @MainActor
    @Observable
    final class MockSession: Identifiable {
        let id: String
        let deviceName: String
        let totalBytes: Int64
        var progress = 0.0
        fileprivate var task: Task<Void, Never>?

        init(id: String, deviceName: String, totalBytes: Int64) {
            self.id = id
            self.deviceName = deviceName
            self.totalBytes = totalBytes
        }

        var sessionProgress: TransferLiveActivityController.SessionProgress {
            let sent = Int64(Double(totalBytes) * progress)
            return .init(
                progress: progress,
                sentBytes: sent,
                totalBytes: totalBytes,
                sentSize: ByteCountFormatter.string(fromByteCount: sent, countStyle: .file),
                totalSize: ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
            )
        }
    }

    var automaticallyAdvance = true
    private(set) var sessions: [MockSession] = []
    private var nextDeviceIndex = 1
    private var window: NSWindow?

    var isRunning: Bool { !sessions.isEmpty }

    func show() {
        if let window {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 340),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false
        )
        window.title = "Live Activity Mock"
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: TransferLiveActivityMockView())
        window.center()
        window.makeKeyAndOrderFront(nil)
        self.window = window
    }

    func start() {
        if sessions.isEmpty {
            nextDeviceIndex = 1
        }
        let ownerID = "mock-\(UUID().uuidString)"
        let deviceName = "Mock Device \(nextDeviceIndex)"
        // Vary simulated total sizes across sessions so byte-weighted overall progress can be verified.
        let sizePresets: [Int64] = [1_000_000_000, 500_000_000, 2_000_000_000]
        let totalBytes = sizePresets[(nextDeviceIndex - 1) % sizePresets.count]
        let session = MockSession(id: ownerID, deviceName: deviceName, totalBytes: totalBytes)
        let controller = TransferLiveActivityController.shared
        let started = controller.startMock(
            ownerID: ownerID,
            deviceName: deviceName,
            progress: .preparing,
            onCancel: { [weak self] in self?.stop(id: ownerID) }
        )
        guard started else { return }
        nextDeviceIndex += 1
        sessions.append(session)
        session.task = Task { [weak self, weak session] in
            do {
                try await Task.sleep(for: .seconds(2))
                while let self, let session, !Task.isCancelled, session.progress < 1 {
                    guard controller.isMockRunning(ownerID: ownerID) else {
                        self.stop(id: ownerID)
                        return
                    }
                    if self.automaticallyAdvance {
                        session.progress = min(1, session.progress + 0.05)
                        _ = controller.updateMock(session.sessionProgress, ownerID: ownerID)
                    }
                    try await Task.sleep(for: .seconds(1))
                }
                self?.stop(id: ownerID)
            } catch { }
        }
    }

    func stop(id: String) {
        if let index = sessions.firstIndex(where: { $0.id == id }) {
            let session = sessions.remove(at: index)
            session.task?.cancel()
            session.task = nil
        }
        TransferLiveActivityController.shared.endMock(ownerID: id)
    }

    func stopAll() {
        let ids = sessions.map(\.id)
        for id in ids {
            stop(id: id)
        }
    }
}

@available(macOS 27.3, *)
private struct TransferLiveActivityMockView: View {
    @State private var mock = TransferLiveActivityMock.shared
    @State private var controller = TransferLiveActivityController.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Live Activity Mock").font(.headline)
            Text("No device required. Start one or more mock sessions to verify the merged Live Activity (overall compact progress + expanded session list).")
                .font(.callout)
                .foregroundStyle(.secondary)
            Toggle("Automatically advance progress", isOn: $mock.automaticallyAdvance)
            HStack {
                Button(mock.isRunning ? "Add Mock Session" : "Start") { mock.start() }
                Button("End All") { mock.stopAll() }.disabled(!mock.isRunning)
            }
            if !mock.sessions.isEmpty {
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(mock.sessions) { session in
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(session.deviceName).font(.subheadline.weight(.medium))
                                    ProgressView(value: session.progress)
                                }
                                Button("End") { mock.stop(id: session.id) }
                            }
                        }
                    }
                }
                .frame(maxHeight: 140)
            }
            if let error = controller.lastError {
                Text(error).foregroundStyle(.red).textSelection(.enabled)
            }
        }
        .padding(20)
        .frame(minWidth: 440)
    }
}
#endif
