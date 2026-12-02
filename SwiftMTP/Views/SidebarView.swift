import SwiftUI

struct SidebarView: View {
    @EnvironmentObject private var coordinator: MultiDeviceCoordinator
    @ObservedObject var manager: MTPManager
    @Binding var selectedStorage: MTPStorage?
    @Binding var selectedFavoriteID: UUID?
    @ObservedObject var favoritesManager: FavoritesManager
    var onFavoriteSelected: (FavoriteItem) -> Void
    var onOpenDeviceSession: (String) -> Void = { _ in }

    @State private var showFolderNotFoundAlert = false
    @State private var draggingItem: FavoriteItem?
    @State private var managerRefreshToken: UInt64 = 0

    var body: some View {
        let _ = managerRefreshToken
        List {
            if coordinator.availableDevices.isEmpty {
                noDeviceView
            } else {
                // MARK: – Favorites Section
                Section(String(localized: "Favorites")) {
                    ForEach(favoritesManager.favorites) { item in
                        favoriteRow(item)
                            .onDrag {
                                draggingItem = item
                                return NSItemProvider(object: item.id.uuidString as NSString)
                            }
                            .onDrop(of: [.text], delegate: FavoriteDropDelegate(
                                item: item,
                                draggingItem: $draggingItem,
                                favoritesManager: favoritesManager
                            ))
                    }
                }

                // MARK: – Devices Section
                Section(String(localized: "Devices")) {
                    ForEach(coordinator.availableDevices) { device in
                        deviceSection(device)
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .frame(minWidth: 200)
        .alert(String(localized: "Folder Not Found"), isPresented: $showFolderNotFoundAlert) {
            Button(String(localized: "OK"), role: .cancel) {}
        } message: {
            Text("The folder does not exist on this device.")
        }
        .onReceive(coordinator.$sessionReadinessGeneration) { _ in
            // sessionReadinessGeneration changes on connect;
            // force re-evaluation of isConnecting/isConnected/isErrored
            managerRefreshToken &+= 1
        }
        .onReceive(coordinator.$connectedManagers) { _ in
            managerRefreshToken &+= 1
        }
    }

    private func favoriteRow(_ item: FavoriteItem) -> some View {
        let currentPath = manager.currentPath
        let isActiveLocation = (item.path == currentPath)
        let isSelected = selectedFavoriteID == item.id && isActiveLocation
        
        return HStack(spacing: 8) {
            Image(systemName: item.icon)
                .font(.system(size: 14, weight: .medium))
                .frame(width: 20, alignment: .center)
                .foregroundStyle(isSelected ? .primary : .secondary)
            
            VStack(alignment: .leading, spacing: 0) {
                Text(item.displayName)
                    .font(.system(size: 13))
                    .fontWeight(isSelected ? .semibold : .regular)
                
                Text(item.path)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            
            Spacer()
        }
        .padding(.vertical, 2)
        .padding(.horizontal, 8)
        .contentShape(Rectangle())
        .onTapGesture {
            selectedFavoriteID = item.id
            handleFavoriteTap(item)
        }
        .onHover { isHovering in
            if isHovering {
                NSCursor.pointingHand.push()
            } else {
                NSCursor.pop()
            }
        }
        .listRowBackground(
            RoundedRectangle(cornerRadius: 6)
                .fill(isSelected ? Color.accentColor.opacity(0.15) : Color.clear)
                .padding(.horizontal, 4)
        )
        .contextMenu {
            Button(role: .destructive) {
                favoritesManager.removeFavorite(id: item.id)
            } label: {
                Label(String(localized: "Remove from Favorites"), systemImage: "star.slash")
            }
            .disabled(item.isBuiltIn)
            .help(item.isBuiltIn ? String(localized: "Built-in item cannot be removed.") : String(localized: "Remove item from Favorites list."))
        }
    }

    private func handleFavoriteTap(_ item: FavoriteItem) {
        guard manager.connectionState.isConnected else { return }
        guard manager.selectedStorage != nil else { return }
        onFavoriteSelected(item)
    }

    // MARK: – Device Section
    @ViewBuilder
    private func deviceSection(_ info: MTPDeviceInfo) -> some View {
        let deviceManager = coordinator.connectedManagers[info.id]
        let isConnected = isConnected(info)
        let isConnecting = isConnecting(info)
        let isErrored = isErrored(info)
        
        Group {
            HStack {
                Label(info.displayName, systemImage: "smartphone")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(isConnected ? .primary : .secondary)
                
                Spacer()
                
                if isConnecting {
                    ProgressView()
                        .controlSize(.small)
                } else if isErrored {
                    HStack(spacing: 4) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .font(.system(size: 12))
                            .help({
                                if case .error(let msg) = coordinator.connectedManagers[info.id]?.connectionState {
                                    return msg
                                }
                                return String(localized: "Connection Error")
                            }())
                        Button {
                            coordinator.connectDevice(info.id)
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 14, weight: .bold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 6)
                                .background(Color.accentColor.opacity(0.1))
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .help(String(localized: "Retry Connection"))
                    }
                } else if isConnected {
                    if coordinator.hasOpenSession(for: info.id) && info.id != manager.deviceId {
                        // Device has its own window — show jump-to button
                        Button {
                            _ = coordinator.focusSession(info.id)
                        } label: {
                            Image(systemName: "arrow.right.circle")
                                .font(.system(size: 14, weight: .bold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 6)
                                .background(Color.accentColor.opacity(0.1))
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .help(String(localized: "Switch to Device Window"))
                    } else if !coordinator.hasOpenSession(for: info.id) {
                        // Connected but no window yet — open in new tab
                        Button {
                            onOpenDeviceSession(info.id)
                        } label: {
                            Image(systemName: "cable.connector.horizontal")
                                .font(.system(size: 18, weight: .bold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 6)
                                .background(Color.accentColor.opacity(0.1))
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .help(String(localized: "Open Device in New Tab"))
                    }
                    // If info.id == manager.deviceId, this is the current device — no button needed
                } else {
                    // Not connected — show connect button
                    Button {
                        coordinator.connectDevice(info.id)
                    } label: {
                        Image(systemName: "cable.connector.horizontal")
                            .font(.system(size: 18, weight: .bold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 6)
                            .background(Color.accentColor.opacity(0.1))
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "Connect Device"))
                }
            }
            .padding(.vertical, 8)
            .contentShape(Rectangle())

            if isConnected, case .connected(let connectedDevice) = deviceManager?.connectionState {
                ForEach(connectedDevice.storages.map { DeviceStorageItem(deviceId: info.id, storage: $0) }) { item in
                    storageRow(item.storage, deviceId: item.deviceId)
                        .padding(.leading, 12)
                }
            }
        }
    }

    private func isConnected(_ info: MTPDeviceInfo) -> Bool {
        if case .connected = coordinator.connectedManagers[info.id]?.connectionState {
            return true
        }
        return false
    }

    private func isConnecting(_ info: MTPDeviceInfo) -> Bool {
        if case .connecting = coordinator.connectedManagers[info.id]?.connectionState {
            return true
        }
        return false
    }

    private func isErrored(_ info: MTPDeviceInfo) -> Bool {
        if case .error = coordinator.connectedManagers[info.id]?.connectionState {
            return true
        }
        return false
    }

    // MARK: – Storage Row
    private func storageRow(_ storage: MTPStorage, deviceId: String) -> some View {
        Button {
            if deviceId == manager.deviceId {
                // Same device — switch storage directly
                manager.selectStorage(storage.id)
            } else if coordinator.hasOpenSession(for: deviceId) {
                // Device has its own window — focus it and select storage
                coordinator.requestSelectStorage(storage, for: deviceId)
                _ = coordinator.focusSession(deviceId)
            } else {
                // Device has no window — open new tab
                coordinator.requestSelectStorage(storage, for: deviceId)
                onOpenDeviceSession(deviceId)
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "internaldrive")
                    .foregroundStyle(.secondary)
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 2) {
                    Text(storage.name)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                    if storage.hasCapacityInfo {
                        ProgressView(value: Double(storage.usedSpace), total: Double(storage.totalSpace))
                            .progressViewStyle(.linear)
                            .tint(storageColor(storage))
                        Text("\(storage.displayFreeSpace) free of \(storage.displayTotalSpace)")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    } else {
                        // A zero total would turn the linear bar into an
                        // indeterminate one that animates forever.
                        Text("Capacity unavailable")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.vertical, 4)
        }
        .buttonStyle(.plain)
        .listRowBackground(deviceId == manager.deviceId && selectedStorage?.id == storage.id ? Color.accentColor.opacity(0.15) : Color.clear)
    }

    private func storageColor(_ s: MTPStorage) -> Color {
        guard s.hasCapacityInfo else { return .secondary }
        let ratio = Double(s.usedSpace) / Double(s.totalSpace)
        if ratio > 0.9 { return .red }
        if ratio > 0.75 { return .orange }
        return .accentColor
    }

    // MARK: – No Device
    private var noDeviceView: some View {
        VStack(spacing: 12) {
            Image(systemName: "cable.connector")
                .font(.system(size: 36))
                .foregroundStyle(.quaternary)
            Text("No Device Connected")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
            Text("Connect an MTP device\nvia USB cable.")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 32)
        .listRowBackground(Color.clear)
        //.listRowSeparator(.hidden)
    }
}

private struct DeviceStorageItem: Identifiable {
    let deviceId: String
    let storage: MTPStorage

    var id: String { "\(deviceId)::\(storage.id)" }
}

// MARK: – Drag & Drop Delegate for Favorites Reordering

private struct FavoriteDropDelegate: DropDelegate {
    let item: FavoriteItem
    @Binding var draggingItem: FavoriteItem?
    let favoritesManager: FavoritesManager

    func performDrop(info: DropInfo) -> Bool {
        draggingItem = nil
        return true
    }
    
    func dropEntered(info: DropInfo) {
        guard let dragging = draggingItem,
              dragging.id != item.id,
              let fromIndex = favoritesManager.favorites.firstIndex(where: { $0.id == dragging.id }),
              let toIndex = favoritesManager.favorites.firstIndex(where: { $0.id == item.id })
        else { return }

        if fromIndex != toIndex {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
                favoritesManager.favorites.move(fromOffsets: IndexSet(integer: fromIndex), toOffset: toIndex > fromIndex ? toIndex + 1 : toIndex)
            }
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func validateDrop(info: DropInfo) -> Bool {
        draggingItem != nil
    }
}
