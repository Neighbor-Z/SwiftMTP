import ActivityKit
import SwiftUI
import WidgetKit

struct TransferLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: TransferActivityAttributes.self) { context in
            TransferActivityExpandedView(state: context.state)
                .padding(.horizontal)
                .padding(.vertical, 6)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.center) {
                    TransferActivityExpandedView(state: context.state)
                }
            } compactLeading: {
                Image("TransferAppIcon")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 20, height: 20)
                    .accessibilityLabel("SwiftMTP")
            } compactTrailing: {
                TransferActivityRing(progress: context.state.overallProgress)
                    .frame(width: 20, height: 20)
            } minimal: {
                TransferActivityRing(progress: context.state.overallProgress)
                    .frame(width: 20, height: 20)
            }
        }
    }
}

private struct TransferActivityExpandedView: View {
    let state: TransferActivityAttributes.ContentState

    private var isMultiSession: Bool {
        state.sessions.count > 1 || state.overflowCount > 0
    }

    private var singleLineRows: Bool {
        state.sessions.count >= 3 || state.overflowCount > 0
    }

    var body: some View {
        VStack(alignment: .leading, spacing: singleLineRows ? 4 : 8) {
            ForEach(Array(state.sessions.enumerated()), id: \.element.id) { index, session in
                if index > 0 && !singleLineRows {
                    Divider()
                }
                TransferActivitySessionRow(session: session, compact: isMultiSession, singleLine: singleLineRows)
            }
            if state.overflowCount > 0 {
                Text("+\(state.overflowCount) more")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .minimumScaleFactor(1)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private struct TransferActivitySessionRow: View {
    let session: TransferActivityAttributes.SessionState
    let compact: Bool
    let singleLine: Bool

    private var ringSize: CGFloat { singleLine ? 26 : (compact ? 32 : 44) }

    private var deviceName: some View {
        Text(verbatim: session.deviceName)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.tail)
    }

    private var sizes: some View {
        Text("\(session.sentSize) / \(session.totalSize)")
            .font(singleLine ? .caption.weight(.semibold) : (compact ? .subheadline.weight(.semibold) : .headline))
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.7)
    }

    var body: some View {
        HStack(spacing: singleLine ? 8 : (compact ? 12 : 16)) {
            if singleLine {
                deviceName
                Spacer(minLength: 0)
                sizes.layoutPriority(1)
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    if !session.deviceName.isEmpty { deviceName }
                    sizes
                }
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
            }
            ZStack {
                TransferActivityRing(progress: session.progress)
                    .frame(width: ringSize, height: ringSize)
                if let url = TransferActivityAttributes.cancellationURL(sessionID: session.sessionID) {
                    Link(destination: url) {
                        Image(systemName: "xmark")
                            .font((compact ? Font.caption : Font.body).weight(.semibold))
                            .frame(width: compact ? 24 : 32, height: compact ? 24 : 32)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Cancel Transfer")
                    .accessibilityValue(Text(verbatim: session.deviceName))
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct TransferActivityRing: View {
    let progress: Double?

    var body: some View {
        ProgressView(value: progress.map { min(1, max(0, $0)) }, total: 1)
            .progressViewStyle(.circular)
            .tint(.blue)
            .accessibilityLabel("Transfer progress")
    }
}

// Activity-specific PreviewActivityBuilder is unavailable on macOS in this SDK.
// Plain SwiftUI previews exercise the same content views; the mock exercises system chrome.
#Preview("Compact content") {
    HStack {
        Image("TransferAppIcon").resizable().scaledToFit().frame(width: 20, height: 20)
        TransferActivityRing(progress: 0.35).frame(width: 20, height: 20)
    }
    .padding()
}

#Preview("Expanded single session") {
    TransferActivityExpandedView(
        state: .init(
            overallProgress: 0.35,
            sessions: [
                .init(sessionID: "preview-1", deviceName: "Pixel 9", progress: 0.35, sentSize: "350 MB", totalSize: "1 GB")
            ],
            overflowCount: 0
        )
    )
    .padding()
    .frame(width: 320)
}

#Preview("Expanded multiple sessions") {
    TransferActivityExpandedView(
        state: .init(
            overallProgress: 0.45,
            sessions: [
                .init(sessionID: "preview-1", deviceName: "Pixel 9", progress: 0.35, sentSize: "350 MB", totalSize: "1 GB"),
                .init(sessionID: "preview-2", deviceName: "Galaxy S25", progress: 0.65, sentSize: "325 MB", totalSize: "500 MB")
            ],
            overflowCount: 0
        )
    )
    .padding()
    .frame(width: 320)
}

#Preview("Four sessions and overflow") {
    TransferActivityExpandedView(
        state: .init(
            overallProgress: nil,
            sessions: [
                .init(sessionID: "preview-1", deviceName: "#1 Pixel 9", progress: 0.35, sentSize: "350 MB", totalSize: "1 GB"),
                .init(sessionID: "preview-2", deviceName: "#2 Pixel 9", progress: nil, sentSize: "—", totalSize: "—"),
                .init(sessionID: "preview-3", deviceName: "Galaxy S25", progress: 0.65, sentSize: "325 MB", totalSize: "500 MB"),
                .init(sessionID: "preview-4", deviceName: "A very long Android device name", progress: 0.5, sentSize: "512.0 GB", totalSize: "1.0 TB")
            ],
            overflowCount: 1
        )
    )
    .padding(.horizontal)
    .padding(.vertical, 6)
    .frame(width: 320, height: 160)
}
