import ActivityKit
import Foundation
import Observation
import OSLog

@available(macOS 27.3, *)
@MainActor
@Observable
final class TransferLiveActivityController {
    static let shared = TransferLiveActivityController()
    nonisolated static let defaultMockOwnerID = "__mock__"
    nonisolated static let maxDisplayedSessions = 4

    struct SessionProgress: Sendable {
        var progress: Double?
        var sentBytes: Int64?
        var totalBytes: Int64?
        var sentSize: String
        var totalSize: String
        var isPreparing = false

        static let preparing = SessionProgress(
            progress: nil, sentBytes: nil, totalBytes: nil, sentSize: "—", totalSize: "—", isPreparing: true
        )
    }

    private struct SessionRecord {
        let ownerID: String
        let deviceID: String
        var deviceName: String
        let sessionID: String
        let isMock: Bool
        let order: UInt64
        var progress: SessionProgress
    }

    private(set) var lastError: String?
    private(set) var isRunning = false
    private(set) var activeSessionCount = 0

    private typealias TransferActivity = Activity<TransferActivityAttributes>
    private typealias Content = ActivityContent<TransferActivityAttributes.ContentState>
    private var activity: TransferActivity?
    private var updateTask: Task<Void, Never>?
    private var stateTask: Task<Void, Never>?
    private var pendingContent: Content?
    private var endingTasks: [String: Task<Void, Never>] = [:]
    private var retryOnActivation = false
    private var isTerminating = false

    private var realSessions: [String: SessionRecord] = [:]
    private var cancelledRealOwnerIDs: Set<String> = []
    private var mockSessions: [String: SessionRecord] = [:]
    private var nextOrder: UInt64 = 0
    private let logger = Logger(subsystem: "me.neighborz.swiftmtp", category: "LiveActivity")

    /// Progress callbacks update existing sessions without restarting a dismissed activity.
    func synchronize(
        ownerID: String,
        deviceID: String,
        deviceName: String,
        isActive: Bool,
        stats: TransferStatistics?,
        onCancel: @escaping () -> Void
    ) {
        guard !isTerminating, !ownerID.isEmpty else { return }
        guard isActive else {
            end(ownerID: ownerID, clearRealTransferTracking: true)
            return
        }
        // Ignore late progress until the manager reports this transfer inactive.
        guard !cancelledRealOwnerIDs.contains(ownerID) else { return }

        let snapshot = Self.sessionProgress(stats)
        if var existing = realSessions[ownerID] {
            existing.deviceName = Self.sanitizedDeviceName(deviceName)
            existing.progress = snapshot
            realSessions[ownerID] = existing
            if activity?.attributes.isMock == false {
                update(makeContent(from: realSessions))
            }
            return
        }

        clearMockSessions(endMockActivity: true)
        let sessionID = UUID().uuidString
        nextOrder += 1
        realSessions[ownerID] = SessionRecord(
            ownerID: ownerID,
            deviceID: deviceID,
            deviceName: Self.sanitizedDeviceName(deviceName),
            sessionID: sessionID,
            isMock: false,
            order: nextOrder,
            progress: snapshot
        )
        TransferActivityCancellation.handlers[sessionID] = { [weak self] in
            guard let self, self.realSessions[ownerID]?.sessionID == sessionID else { return }
            // Between Finder requests onCancel can synchronously report inactivity.
            // Install the marker first so that callback can clear it for the next transfer.
            self.cancelledRealOwnerIDs.insert(ownerID)
            self.end(ownerID: ownerID)
            onCancel()
        }
        refreshCounts()

        if activity == nil {
            startActivity(content: makeContent(from: realSessions), isMock: false)
        } else {
            update(makeContent(from: realSessions))
        }
    }

    /// Retry a failed request with the latest progress, never a user dismissal.
    func retryStartIfNeeded() {
        guard retryOnActivation, !isTerminating, activity == nil, !realSessions.isEmpty else { return }
        startActivity(content: makeContent(from: realSessions), isMock: false)
    }

    static func sessionProgress(_ stats: TransferStatistics?) -> SessionProgress {
        guard let stats else { return .preparing }
        let bulk = stats.progressData.bulkFileSize
        let totalKnown = bulk?.isTotalKnown == true
        let totalBytes = totalKnown ? bulk?.total : nil
        let sentBytes: Int64? = stats.progressData.status == "Completed" ? (totalBytes ?? bulk?.sent) : bulk?.sent
        return .init(
            progress: stats.overallProgress,
            sentBytes: sentBytes,
            totalBytes: totalBytes,
            sentSize: stats.totalSentSizeString,
            totalSize: stats.totalSizeString
        )
    }

    @discardableResult
    func startMock(
        ownerID: String = defaultMockOwnerID,
        deviceName: String = "Mock Device",
        progress: SessionProgress,
        onCancel: @escaping () -> Void
    ) -> Bool {
        guard !isTerminating else { return false }
        guard realSessions.isEmpty else {
            lastError = String(localized: "Finish the real transfer before starting a mock.")
            return false
        }
        if let previous = mockSessions.removeValue(forKey: ownerID) {
            TransferActivityCancellation.handlers.removeValue(forKey: previous.sessionID)
        }

        let sessionID = UUID().uuidString
        nextOrder += 1
        mockSessions[ownerID] = SessionRecord(
            ownerID: ownerID,
            deviceID: ownerID,
            deviceName: Self.sanitizedDeviceName(deviceName),
            sessionID: sessionID,
            isMock: true,
            order: nextOrder,
            progress: progress
        )
        TransferActivityCancellation.handlers[sessionID] = { [weak self] in
            onCancel()
            self?.endMock(ownerID: ownerID)
        }
        refreshCounts()

        let content = makeContent(from: mockSessions)
        if activity?.attributes.isMock == true,
           activity?.activityState == .active || activity?.activityState == .stale {
            update(content)
            return true
        }

        endActivity()
        let started = startActivity(content: content, isMock: true)
        if !started {
            if let failed = mockSessions.removeValue(forKey: ownerID) {
                TransferActivityCancellation.handlers.removeValue(forKey: failed.sessionID)
            }
            refreshCounts()
        }
        return started
    }

    var isMockRunning: Bool {
        !mockSessions.isEmpty &&
            activity?.attributes.isMock == true &&
            (activity?.activityState == .active || activity?.activityState == .stale)
    }

    func isMockRunning(ownerID: String) -> Bool {
        mockSessions[ownerID] != nil && isMockRunning
    }

    func updateMock(_ progress: SessionProgress, ownerID: String = defaultMockOwnerID) -> Bool {
        guard isMockRunning(ownerID: ownerID), var existing = mockSessions[ownerID] else { return false }
        existing.progress = progress
        mockSessions[ownerID] = existing
        update(makeContent(from: mockSessions))
        return true
    }

    func endMock(ownerID: String = defaultMockOwnerID) {
        guard let removed = mockSessions.removeValue(forKey: ownerID) else { return }
        TransferActivityCancellation.handlers.removeValue(forKey: removed.sessionID)
        refreshCounts()

        guard activity?.attributes.isMock == true else { return }
        if mockSessions.isEmpty {
            endActivity()
        } else {
            update(makeContent(from: mockSessions))
        }
    }

    func endAllMocks() {
        clearMockSessions(endMockActivity: true)
    }

    func end(ownerID: String, clearRealTransferTracking: Bool = false) {
        if clearRealTransferTracking {
            cancelledRealOwnerIDs.remove(ownerID)
        }
        if let removed = realSessions.removeValue(forKey: ownerID) {
            TransferActivityCancellation.handlers.removeValue(forKey: removed.sessionID)
            refreshCounts()
            if realSessions.isEmpty { retryOnActivation = false }
            if activity?.attributes.isMock == false {
                if realSessions.isEmpty {
                    endActivity()
                } else {
                    update(makeContent(from: realSessions))
                }
            }
            return
        }
        if mockSessions[ownerID] != nil {
            endMock(ownerID: ownerID)
        }
    }

    /// Include activities already ending when Quit was requested. Late MTP callbacks
    /// must not recreate the activity while AppKit waits for these tasks.
    func prepareForTermination() -> [Task<Void, Never>] {
        isTerminating = true
        retryOnActivation = false
        cancelledRealOwnerIDs.removeAll()
        for session in realSessions.values {
            TransferActivityCancellation.handlers.removeValue(forKey: session.sessionID)
        }
        realSessions.removeAll()
        clearMockSessions(endMockActivity: false)
        endActivity()
        return Array(endingTasks.values)
    }

    /// Remove abandoned activities after a previous app process quit/crashed.
    func removeOrphanedActivities() {
        for oldActivity in TransferActivity.activities where oldActivity.id != activity?.id {
            scheduleEnd(oldActivity)
        }
    }

    // MARK: - Private

    private func clearMockSessions(endMockActivity: Bool) {
        for session in mockSessions.values {
            TransferActivityCancellation.handlers.removeValue(forKey: session.sessionID)
        }
        mockSessions.removeAll()
        refreshCounts()
        if endMockActivity, activity?.attributes.isMock == true {
            endActivity()
        }
    }

    @discardableResult
    private func startActivity(content: Content, isMock: Bool) -> Bool {
        lastError = nil
        retryOnActivation = false
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            // Check again if the user returns from Settings with authorization enabled.
            retryOnActivation = !isMock
            lastError = String(localized: "ActivityKit reports Live Activities unavailable. This can mean disabled authorization or a failure to connect to the local system service. Check the Xcode console for ActivityKit or sandbox errors.")
            return false
        }
        do {
            // All progress comes from this app; never request a remote push token.
            let activity = try Activity.request(
                attributes: TransferActivityAttributes(isMock: isMock),
                content: content,
                pushType: nil
            )
            self.activity = activity
            isRunning = true
            stateTask?.cancel()
            stateTask = Task { [weak self] in
                for await activityState in activity.activityStateUpdates {
                    guard !Task.isCancelled else { return }
                    if activityState == .ended || activityState == .dismissed {
                        guard self?.activity?.id == activity.id else { return }
                        if activity.attributes.isMock {
                            self?.clearMockSessions(endMockActivity: true)
                        } else {
                            self?.endActivity()
                        }
                        return
                    }
                }
            }
            return true
        } catch {
            // Becoming active can resolve visibility and service errors, but not
            // an invalid request, a missing entitlement or an unsupported target.
            switch error as? ActivityAuthorizationError {
            case .attributesTooLarge, .malformedActivityIdentifier, .unentitled, .unsupported, .unsupportedTarget:
                break
            default:
                retryOnActivation = !isMock
            }
            lastError = error.localizedDescription
            logger.error("Could not start Live Activity: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// Coalesce high-frequency backend callbacks across all devices; keep at most one update in flight.
    private func update(_ content: Content) {
        guard let activity,
              activity.activityState == .active || activity.activityState == .stale else {
            return
        }
        pendingContent = content
        guard updateTask == nil else { return }
        updateTask = Task { [weak self] in
            while let self, !Task.isCancelled, self.activity?.id == activity.id {
                guard let next = self.pendingContent else {
                    self.updateTask = nil
                    return
                }
                self.pendingContent = nil
                await activity.update(next)
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            }
        }
    }

    private func endActivity() {
        guard let activity else { return }
        self.activity = nil
        isRunning = false
        pendingContent = nil
        let previousUpdate = updateTask
        previousUpdate?.cancel()
        updateTask = nil
        stateTask?.cancel()
        stateTask = nil
        scheduleEnd(activity, after: previousUpdate)
    }

    private func scheduleEnd(_ activity: TransferActivity, after previousUpdate: Task<Void, Never>? = nil) {
        guard endingTasks[activity.id] == nil else { return }
        endingTasks[activity.id] = Task { [weak self] in
            await previousUpdate?.value
            await activity.end(nil, dismissalPolicy: .immediate)
            self?.endingTasks.removeValue(forKey: activity.id)
        }
    }

    private func makeContent(from map: [String: SessionRecord]) -> Content {
        let ordered = map.values.sorted { $0.order < $1.order }
        let names = Dictionary(grouping: ordered, by: { $0.deviceName.lowercased() })
        let displayed = ordered.prefix(Self.maxDisplayedSessions).map { record in
            // Prefix the stable session number so truncation can't hide it. Never expose USB IDs.
            let duplicate = (names[record.deviceName.lowercased()]?.count ?? 0) > 1
            let label = duplicate ? "#\(record.order) \(record.deviceName)" : record.deviceName
            return TransferActivityAttributes.SessionState(
                sessionID: record.sessionID,
                deviceName: label,
                progress: record.progress.progress,
                sentSize: record.progress.sentSize,
                totalSize: record.progress.totalSize
            )
        }
        let overflowCount = max(0, ordered.count - Self.maxDisplayedSessions)
        let state = TransferActivityAttributes.ContentState(
            overallProgress: Self.combinedProgress(for: ordered),
            sessions: displayed,
            overflowCount: overflowCount
        )
        // Scans have no guaranteed byte callbacks. Resume the stale deadline once
        // every session (including overflow rows) has reported progress.
        let preparing = ordered.contains { $0.progress.isPreparing }
        return Content(state: state, staleDate: preparing ? nil : Date().addingTimeInterval(60))
    }

    /// Plan A: if any active session is preparing or has an unknown total size, overall progress is indeterminate (nil).
    /// Otherwise, compute byte-weighted progress across all active sessions.
    private static func combinedProgress(for records: [SessionRecord]) -> Double? {
        guard !records.isEmpty else { return nil }
        for record in records where record.progress.progress == nil {
            return nil
        }

        var weightedSent = 0.0
        var weightedTotal = 0.0
        var allHaveByteCounts = true

        for record in records {
            if let total = record.progress.totalBytes, let sent = record.progress.sentBytes, total >= 0 {
                let clampedSent = max(0, min(sent, total))
                weightedSent += Double(clampedSent)
                weightedTotal += Double(total)
            } else {
                allHaveByteCounts = false
                break
            }
        }

        if allHaveByteCounts && weightedTotal > 0 {
            return min(1, max(0, weightedSent / weightedTotal))
        }

        let fractions = records.compactMap { $0.progress.progress }
        guard !fractions.isEmpty else { return nil }
        let average = fractions.reduce(0, +) / Double(fractions.count)
        return min(1, max(0, average))
    }

    private static func sanitizedDeviceName(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 40 else { return trimmed }
        return String(trimmed.prefix(39)) + "…"
    }

    private func refreshCounts() {
        activeSessionCount = realSessions.count + mockSessions.count
    }
}
