import Foundation

/// Complete transfer progress data structure, corresponding to Go layer
struct TransferProgressData: Decodable {
    let fullPath: String?
    let name: String?
    let elapsedTime: Int64?              // milliseconds
    let speed: Double?                   // MB/s
    let totalFiles: Int64?
    let totalDirectories: Int64?
    let filesSent: Int64?
    let filesSentProgress: Float?
    let activeFileSize: TransferSizeInfo?
    let bulkFileSize: TransferSizeInfo?
    let status: String?                  // transfer status
    
    enum CodingKeys: String, CodingKey {
        case fullPath
        case name
        case elapsedTime
        case speed
        case totalFiles
        case totalDirectories
        case filesSent
        case filesSentProgress
        case activeFileSize
        case bulkFileSize
        case status
    }
}

/// Transfer size information
struct TransferSizeInfo: Decodable {
    let total: Int64?
    let sent: Int64?
    let progress: Float?
    var totalKnown: Bool? = nil

    // Older backends omit totalKnown; explicit false always wins over numeric fields.
    var isTotalKnown: Bool { totalKnown ?? (total != nil) }

    var fraction: Double? {
        guard isTotalKnown, let progress, progress.isFinite else { return nil }
        return min(1, max(0, Double(progress) / 100))
    }
}

/// The done envelope is also the authorization boundary for skipping preflight.
struct TransferResult: Decodable {
    let data: Bool?
    let canContinue: Bool?
    var filesSent: Int64?
    var bytesSent: Int64?
    let errorType: String?
    var error: String?
    var issues: [TransferIssue]?
    var completedSources: [String]? = nil
    var sessionInvalidated: Bool? = nil
    var backupPath: String? = nil
    var fileConflict: Bool? = nil
    var conflictingSources: [String]? = nil

    var isPartialEnumeration: Bool { errorType == "ErrorEnumerationIncomplete" && sessionInvalidated != true }
    var hasPartialResults: Bool { conflictingSources?.isEmpty == false || issues?.isEmpty == false }

    var requiresDownloadConfirmation: Bool {
        errorType == "ErrorDownloadPreflightIncomplete" && canContinue == true &&
        data == false && filesSent == 0 && bytesSent == 0
    }

    // A local filename can itself contain "cancelled" or a USB error string.
    var isLocalFailure: Bool {
        fileConflict == true || isPartialEnumeration || errorType == "ErrorFilePermission" ||
        errorType == "ErrorLocalFileRead" || errorType == "ErrorInvalidPath"
    }

    var issueDetails: String {
        var seen = Set<String>()
        let details = (issues ?? []).map(\.description).filter { seen.insert($0).inserted }.joined(separator: "\n")
        return details.isEmpty ? (error ?? "") : details
    }

    var failureSummary: String {
        let summary = String(format: String(localized: "Downloaded %lld files (%@)."),
                             filesSent ?? 0,
                             ByteCountFormatter.string(fromByteCount: bytesSent ?? 0, countStyle: .file))
        var lines = [String]()
        if let conflictingSources, !conflictingSources.isEmpty {
            lines.append(String(localized: "A file or folder with the same name already exists."))
            lines.append(contentsOf: conflictingSources)
        }
        // Go includes the first unreadable object in its summary as well as
        // in issues. Present structured details once, retaining separate fatal errors.
        let hasDetails = issues?.isEmpty == false
        if errorType == "ErrorFilePermission" {
            lines.append(String(localized: "Cannot write to the export folder. Choose another folder or check its permissions."))
        } else if let error, !error.isEmpty, !(fileConflict == true && !lines.isEmpty),
                  !(hasDetails && (isPartialEnumeration || requiresDownloadConfirmation)) {
            lines.append(error)
        }
        if hasDetails && !lines.contains(issueDetails) { lines.append(issueDetails) }
        return lines.isEmpty ? summary : summary + "\n\n" + lines.joined(separator: "\n")
    }
}

/// Per-item failure after the user chose to keep readable files. Other
/// providers from the same drag may still be waiting to deliver their URLs.
struct PartialDownloadError: LocalizedError {
    let message: String
    let conflicts: [String]
    var errorDescription: String? { message }
    func error(for path: String) -> Error {
        if conflicts.contains(where: { $0 == path || $0.hasPrefix(path + "/") }) {
            return CocoaError(.fileWriteFileExists)
        }
        return self
    }
}

/// One Finder drag can produce several sequential Go downloads. Only the
/// done envelope commits counts; progress callbacks are relative to a request.
final class PromiseTransfer {
    let batchID = UUID().uuidString
    var continueReadable = false
    private var skipped: [TransferIssue] = []
    private var hasSkippedItems: Bool { !skipped.isEmpty || !conflicts.isEmpty }
    let preparationTotal: Int?
    var ended = false
    var dragAccepted = false
    private var recordedMissing = false
    private var requestPaths: [String] = []
    private(set) var conflicts: [String] = []
    private let started = ProcessInfo.processInfo.systemUptime
    private var remaining: Int
    private var remainingFolders = 0
    private var unknownSizes = 0
    private var remainingBytes: Int64 = 0
    private var requestFiles: Int64?
    private var completedFiles: Int64 = 0
    private var completedBytes: Int64 = 0
    var requestCount: Int { requestPaths.count }
    var isLastRequest: Bool { remaining == 0 }

    init(files: [MTPFile]) {
        remaining = files.count
        preparationTotal = files.contains(where: \.isDirectory) ? nil : files.count
        for file in files { countRemaining(file, by: 1) }
    }

    private func countRemaining(_ file: MTPFile, by delta: Int) {
        if file.isDirectory { remainingFolders += delta }
        else if !file.sizeKnown { unknownSizes += delta }
        else { remainingBytes += Int64(delta) * file.size }
    }

    func begin(_ files: [MTPFile]) {
        requestPaths = files.map(\.path)
        remaining -= files.count
        for file in files { countRemaining(file, by: -1) }
        requestFiles = files.contains(where: \.isDirectory) ? nil : Int64(files.count)
    }

    // A rejected URL never enters begin(_:), but still resolves one promise.
    func reject(_ file: MTPFile, error: Error) {
        remaining -= 1
        countRemaining(file, by: -1)
        skipped.append(TransferIssue(objectId: nil, parentId: nil, parentPath: nil,
                                     operation: nil, reason: "\(file.path) — \(error.localizedDescription)"))
    }

    func recordCancelledPromises() {
        guard remaining > 0 else { return }
        let message = String(format: String(localized: "Cancelled items (%d)"), remaining)
        skipped.append(TransferIssue(objectId: nil, parentId: nil, parentPath: nil, operation: nil, reason: message))
    }

    func recordMissingPromises() {
        guard remaining > 0, !recordedMissing else { return }
        recordedMissing = true
        let message = String(format: String(localized: "Items Finder did not request (%d)"), remaining)
        skipped.append(TransferIssue(objectId: nil, parentId: nil, parentPath: nil, operation: nil, reason: message))
    }

    func recordPartialResults(_ result: TransferResult, completed: Set<String>) {
        if let paths = result.conflictingSources, !paths.isEmpty {
            conflicts.append(contentsOf: paths)
        } else if result.fileConflict == true {
            conflicts.append(contentsOf: requestPaths.filter { !completed.contains($0) })
        }
        if let issues = result.issues, !issues.isEmpty {
            skipped.append(contentsOf: issues)
        } else if result.isPartialEnumeration, let message = result.error {
            skipped.append(TransferIssue(objectId: nil, parentId: nil, parentPath: nil, operation: nil, reason: message))
        }
    }

    func stoppedSummary(preflight: TransferResult?) -> String? {
        if let preflight { recordPartialResults(preflight, completed: []) }
        let cancelled = remaining + (preflight == nil ? 0 : requestCount)
        guard hasSkippedItems || completedFiles > 0 || completedBytes > 0 else { return nil }
        let reason = !recordedMissing && cancelled > 0
            ? String(format: String(localized: "Cancelled items (%d)"), cancelled) : nil
        return TransferResult(data: false, canContinue: nil, filesSent: completedFiles,
                              bytesSent: completedBytes, errorType: nil, error: reason, issues: skipped,
                              conflictingSources: conflicts).failureSummary
    }

    func progress(_ current: TransferProgressData?) -> TransferProgressData {
        let sent = completedFiles + (current?.filesSent ?? 0)
        // A retry without preflight reports zero for an unscanned folder.
        let scanned = current?.totalFiles.flatMap { $0 > 0 ? $0 : nil }
        let total = preparationTotal.map(Int64.init) ?? (remainingFolders == 0 ? (requestFiles ?? scanned).map {
            completedFiles + $0 + Int64(remaining)
        } : nil)
        let bulk = current?.bulkFileSize
        let bytes = completedBytes + (bulk?.sent ?? 0)
        // Prefer Go's validated sizes for the active request. Only future
        // items use the browser's estimates, never a directory's own size.
        let known = !hasSkippedItems && remainingFolders == 0 && unknownSizes == 0 && (current == nil || bulk?.isTotalKnown == true)
        let size = known ? completedBytes + (bulk?.total ?? 0) + remainingBytes : nil
        let filePercent = total.flatMap { $0 > 0 ? 100 * Float(sent) / Float($0) : nil }
        let percent = size.flatMap { $0 > 0 ? 100 * Float(bytes) / Float($0) : filePercent }
        return TransferProgressData(
            fullPath: current?.fullPath, name: current?.name,
            elapsedTime: Int64((ProcessInfo.processInfo.systemUptime - started) * 1000),
            speed: current?.speed, totalFiles: total, totalDirectories: current?.totalDirectories,
            filesSent: sent, filesSentProgress: filePercent, activeFileSize: current?.activeFileSize,
            bulkFileSize: TransferSizeInfo(total: size, sent: bytes, progress: percent, totalKnown: known),
            status: isLastRequest && !hasSkippedItems ? current?.status : "InProgress")
    }

    func commit(_ result: TransferResult, previous: TransferStatistics?) -> TransferStatistics {
        completedFiles += result.filesSent ?? requestFiles ?? 0
        completedBytes += result.bytesSent ?? 0
        requestFiles = 0
        // Keep the last filename and speed across the gap. A short download
        // may have completed without a final progress callback.
        if !hasSkippedItems, let previous, previous.progressData.filesSent == completedFiles,
           previous.progressData.bulkFileSize?.sent == completedBytes { return previous }
        return TransferStatistics(progressData: progress(nil))
    }

    func includePreviousResults(in result: inout TransferResult) {
        if !conflicts.isEmpty { result.conflictingSources = conflicts }
        if !skipped.isEmpty { result.issues = skipped }
        result.filesSent = completedFiles + (result.filesSent ?? 0)
        result.bytesSent = completedBytes + (result.bytesSent ?? 0)
    }
}

struct TransferIssue: Decodable {
    let objectId: UInt32?
    let parentId: UInt32?
    let parentPath: String?
    let operation: String?
    let reason: String?

    var description: String {
        if objectId == nil, operation == nil { return reason ?? "" }
        let location = parentPath ?? parentId.map { "parent #\($0)" } ?? ""
        let handle = objectId.map { "#\($0)" } ?? "?"
        return "\(location) [\(handle), \(operation ?? "")] \(reason ?? "")"
    }
}

/// Transfer statistics calculation and formatting
class TransferStatistics {
    let progressData: TransferProgressData
    
    init(progressData: TransferProgressData) {
        self.progressData = progressData
    }
    
    // MARK: - Base Computed Properties
    
    /// Elapsed time in seconds
    var elapsedTime: TimeInterval {
        TimeInterval(progressData.elapsedTime ?? 0) / 1000
    }
    
    /// Transfer speed in MB/s
    var speed: Double {
        progressData.speed.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 0
    }
    
    /// Remaining time in seconds
    var remainingTime: TimeInterval {
        guard progressData.bulkFileSize?.isTotalKnown == true, speed > 0,
              let totalSize = progressData.bulkFileSize?.total,
              let sentSize = progressData.bulkFileSize?.sent else {
            return -1
        }
        let remainingBytes = max(0, Double(totalSize) - Double(sentSize))
        let remainingMB = remainingBytes / (1024 * 1024)
        return remainingMB / speed
    }
    
    /// nil means indeterminate, including mixed known/unknown downloads.
    var overallProgress: Double? {
        if progressData.status == "Completed" { return 1 }
        return progressData.bulkFileSize?.fraction
    }

    var progressPercentage: Double { overallProgress ?? 0 }
    var activeFileProgress: Double { progressData.activeFileSize?.fraction ?? 0 }

    // MARK: - Formatted Strings
    
    /// Formatted transfer speed string
    var speedString: String {
        if speed <= 0 {
            return "— MB/s"
        }
        return String(format: "%.2f MB/s", speed)
    }
    
    /// Formatted elapsed time string
    var elapsedTimeString: String {
        formatTime(elapsedTime)
    }
    
    /// Formatted remaining time string
    var remainingTimeString: String {
        let time = remainingTime
        guard time >= 0 else { 
            return String(localized: "Calculating...")
        }
        return formatTime(time)
    }
    
    /// Current file total size string
    var activeFileSizeString: String {
        guard progressData.activeFileSize?.isTotalKnown == true,
              let total = progressData.activeFileSize?.total else {
            return "—"
        }
        return formatFileSize(total)
    }
    
    /// Current file transferred size string
    var activeFileSentSizeString: String {
        guard let sent = progressData.activeFileSize?.sent else { 
            return "—"
        }
        return formatFileSize(sent)
    }
    
    /// Total file size string
    var totalSizeString: String {
        guard progressData.bulkFileSize?.isTotalKnown == true,
              let total = progressData.bulkFileSize?.total else {
            return "—"
        }
        return formatFileSize(total)
    }
    
    /// Total transferred size string
    var totalSentSizeString: String {
        guard let sent = progressData.bulkFileSize?.sent else { 
            return "—"
        }
        return formatFileSize(sent)
    }
    
    /// Current filename with truncation handling
    var currentFileName: String {
        if let name = progressData.name, !name.isEmpty {
            // Truncate long filenames to 50 characters
            if name.count > 50 {
                let index = name.index(name.startIndex, offsetBy: 47)
                return String(name[..<index]) + "..."
            }
            return name
        }
        return "—"
    }
    
    /// File transfer progress description (e.g., "120 of 500 files")
    var filesProgressString: String {
        let sent = progressData.filesSent ?? 0
        let total = progressData.totalFiles ?? 0
        if total > 0 {
            let format = String(localized: "%d of %d files")
            return String(format: format, sent, total)
        }
        return String(format: String(localized: "%lld files transferred"), sent)
    }
    
    /// Complete progress summary for notifications or logs
    var progressSummary: String {
        let elapsed = elapsedTimeString
        let speed = speedString
        let remaining = remainingTimeString
        let percentage = overallProgress?.formatted(.percent.precision(.fractionLength(1))) ?? "—"
        return "\(percentage) | \(elapsed) elapsed | \(remaining) remaining | \(speed)"
    }
    
    // MARK: - Private Helper Methods
    
    /// Format file size to human-readable format
    private func formatFileSize(_ bytes: Int64) -> String {
        let units = ["B", "KB", "MB", "GB", "TB"]
        var size = Double(bytes)
        var unitIndex = 0
        
        while size >= 1024 && unitIndex < units.count - 1 {
            size /= 1024
            unitIndex += 1
        }
        
        if unitIndex == 0 {
            return String(format: "%.0f %@", size, units[unitIndex])
        } else {
            return String(format: "%.1f %@", size, units[unitIndex])
        }
    }
    
    /// Format time interval to "Xh Ym Zs" format
    private func formatTime(_ interval: TimeInterval) -> String {
        guard interval >= 0 else { return "—" }
        
        let hours = Int(interval / 3600)
        let minutes = Int((interval.truncatingRemainder(dividingBy: 3600)) / 60)
        let seconds = Int(interval.truncatingRemainder(dividingBy: 60))
        
        if hours > 0 {
            return String(format: "%dh %dm %ds", hours, minutes, seconds)
        } else if minutes > 0 {
            return String(format: "%dm %ds", minutes, seconds)
        } else {
            return String(format: "%ds", seconds)
        }
    }
}

