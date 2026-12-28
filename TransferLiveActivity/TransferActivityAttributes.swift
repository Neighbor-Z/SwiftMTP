import ActivityKit
import Foundation

/// Shared directly between SwiftMTP and the TransferLiveActivityExtension target.
@available(macOS 27.3, *)
struct TransferActivityAttributes: ActivityAttributes {
    struct SessionState: Codable, Hashable, Identifiable {
        var id: String { sessionID }
        let sessionID: String
        let deviceName: String
        var progress: Double?
        var sentSize: String
        var totalSize: String
    }

    struct ContentState: Codable, Hashable {
        /// Byte-weighted overall progress across all active sessions, or nil when any session is preparing or has unknown total size.
        var overallProgress: Double?
        /// Displayed rows for active transfer sessions.
        var sessions: [SessionState]
        /// Number of additional active sessions beyond the displayed row cap.
        var overflowCount: Int
    }

    let isMock: Bool

    static func cancellationURL(sessionID: String) -> URL? {
        var components = URLComponents()
        components.scheme = "swiftmtp"
        components.host = "cancel-transfer"
        components.queryItems = [URLQueryItem(name: "session", value: sessionID)]
        return components.url
    }

    static func sessionID(from url: URL) -> String? {
        guard url.scheme == "swiftmtp",
              url.host == "cancel-transfer",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let sessionID = components.queryItems?.first(where: { $0.name == "session" })?.value,
              !sessionID.isEmpty else {
            return nil
        }
        return sessionID
    }
}

/// Session-scoped callbacks prevent an old activity from cancelling a new transfer
/// or a different device's transfer.
/// macOS 27.3 does not expose LiveActivityIntent; the widget uses an app deep link.
@available(macOS 27.3, *)
@MainActor
enum TransferActivityCancellation {
    static var handlers: [String: () -> Void] = [:]

    static func cancel(sessionID: String) {
        handlers.removeValue(forKey: sessionID)?()
    }

    @discardableResult
    static func handleURL(_ url: URL) -> Bool {
        guard let sessionID = TransferActivityAttributes.sessionID(from: url) else {
            return false
        }
        cancel(sessionID: sessionID)
        return true
    }
}
