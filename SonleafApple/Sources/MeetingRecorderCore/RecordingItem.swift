import Foundation

public enum RecordingExportStatus: Codable, Equatable, Sendable {
    case pending
    case exported(destinationName: String, exportedAt: Date)
    case failed(message: String)

    public var isExported: Bool {
        if case .exported = self { return true }
        return false
    }

    public var badgeText: String {
        switch self {
        case .pending:
            return uiText("待匯出")
        case .exported(let destinationName, _):
            return uiText("已匯出至 {0}", destinationName)
        case .failed:
            return uiText("匯出失敗")
        }
    }
}

public struct RecordingItem: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let fileName: String
    public let filePath: String
    public let sourceMode: AudioSourceMode
    public let createdAt: Date
    public let fileSizeBytes: Int64
    public var durationSeconds: TimeInterval
    public var exportStatus: RecordingExportStatus
    public let isFromAppGroup: Bool

    public init(
        id: String? = nil,
        fileName: String,
        filePath: String,
        sourceMode: AudioSourceMode,
        createdAt: Date,
        fileSizeBytes: Int64,
        durationSeconds: TimeInterval = 0,
        exportStatus: RecordingExportStatus = .pending,
        isFromAppGroup: Bool = false
    ) {
        self.id = id ?? filePath
        self.fileName = fileName
        self.filePath = filePath
        self.sourceMode = sourceMode
        self.createdAt = createdAt
        self.fileSizeBytes = fileSizeBytes
        self.durationSeconds = durationSeconds
        self.exportStatus = exportStatus
        self.isFromAppGroup = isFromAppGroup
    }

    public var fileURL: URL {
        URL(fileURLWithPath: filePath)
    }

    public var formattedSize: String {
        let kb = Double(fileSizeBytes) / 1024.0
        if kb < 1024.0 {
            return String(format: "%.0f KB", max(1, kb))
        }
        return String(format: "%.1f MB", kb / 1024.0)
    }

    public var formattedDuration: String {
        let total = max(0, Int(durationSeconds.rounded()))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%02d:%02d", minutes, seconds)
    }

    public static func inferSourceMode(from fileName: String) -> AudioSourceMode {
        let lower = fileName.lowercased()
        if lower.contains("_internal") || lower.contains("replaykit") {
            return .internalReplayKit
        }
        return .externalMic
    }
}
