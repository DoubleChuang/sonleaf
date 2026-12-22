import Foundation

/// Commands sent from Apple Watch to the companion iPhone app over WatchConnectivity.
public enum WatchRemoteCommand: String, Codable, Sendable, Equatable {
    case startPhoneRecording
    case stopPhoneRecording
    case requestStatus
}

/// Live status snapshot pushed from iPhone to Apple Watch via `applicationContext` and `sendMessage`.
public struct WatchPhoneStatusSnapshot: Codable, Sendable, Equatable {
    public var isRecording: Bool
    public var elapsedSeconds: TimeInterval
    public var meetingTitle: String
    public var lastStatusMessage: String
    public var updatedAtEpoch: TimeInterval

    public init(
        isRecording: Bool = false,
        elapsedSeconds: TimeInterval = 0,
        meetingTitle: String = "",
        lastStatusMessage: String = "",
        updatedAtEpoch: TimeInterval = Date().timeIntervalSince1970
    ) {
        self.isRecording = isRecording
        self.elapsedSeconds = elapsedSeconds
        self.meetingTitle = meetingTitle
        self.lastStatusMessage = lastStatusMessage
        self.updatedAtEpoch = updatedAtEpoch
    }

    public func toDictionary() -> [String: Any] {
        [
            WatchSyncKeys.isRecording: isRecording,
            WatchSyncKeys.elapsedSeconds: elapsedSeconds,
            WatchSyncKeys.meetingTitle: meetingTitle,
            WatchSyncKeys.lastStatusMessage: lastStatusMessage,
            WatchSyncKeys.updatedAtEpoch: updatedAtEpoch
        ]
    }

    public static func fromDictionary(_ dict: [String: Any]) -> WatchPhoneStatusSnapshot? {
        guard dict[WatchSyncKeys.isRecording] != nil || dict[WatchSyncKeys.updatedAtEpoch] != nil else {
            return nil
        }
        return WatchPhoneStatusSnapshot(
            isRecording: (dict[WatchSyncKeys.isRecording] as? Bool) ?? false,
            elapsedSeconds: (dict[WatchSyncKeys.elapsedSeconds] as? Double) ?? 0,
            meetingTitle: (dict[WatchSyncKeys.meetingTitle] as? String) ?? "",
            lastStatusMessage: (dict[WatchSyncKeys.lastStatusMessage] as? String) ?? "",
            updatedAtEpoch: (dict[WatchSyncKeys.updatedAtEpoch] as? Double) ?? Date().timeIntervalSince1970
        )
    }
}

/// Metadata attached to `WCSession.transferFile(_:metadata:)` when Apple Watch sends a recording
/// (or a rolling 3-minute segment of a long recording) to iPhone.
public struct WatchRecordingTransferMetadata: Codable, Sendable, Equatable {
    public var recordingID: String
    public var title: String
    public var recordedAtEpoch: TimeInterval
    public var durationSeconds: TimeInterval
    public var sourceDevice: String
    public var sessionID: String?
    public var segmentIndex: Int
    public var isFinalSegment: Bool
    public var totalSegments: Int

    public init(
        recordingID: String = UUID().uuidString,
        title: String,
        recordedAtEpoch: TimeInterval = Date().timeIntervalSince1970,
        durationSeconds: TimeInterval,
        sourceDevice: String = "AppleWatch",
        sessionID: String? = nil,
        segmentIndex: Int = 0,
        isFinalSegment: Bool = true,
        totalSegments: Int = 1
    ) {
        self.recordingID = recordingID
        self.title = title
        self.recordedAtEpoch = recordedAtEpoch
        self.durationSeconds = durationSeconds
        self.sourceDevice = sourceDevice
        self.sessionID = sessionID
        self.segmentIndex = max(0, segmentIndex)
        self.isFinalSegment = isFinalSegment
        self.totalSegments = max(1, totalSegments)
    }

    public var isMultiSegmentSession: Bool {
        guard let sid = sessionID, !sid.isEmpty else { return false }
        return totalSegments > 1 || segmentIndex > 0 || !isFinalSegment
    }

    public func toDictionary() -> [String: Any] {
        var dict: [String: Any] = [
            WatchSyncKeys.recordingID: recordingID,
            WatchSyncKeys.title: title,
            WatchSyncKeys.recordedAtEpoch: recordedAtEpoch,
            WatchSyncKeys.durationSeconds: durationSeconds,
            WatchSyncKeys.sourceDevice: sourceDevice,
            WatchSyncKeys.segmentIndex: segmentIndex,
            WatchSyncKeys.isFinalSegment: isFinalSegment,
            WatchSyncKeys.totalSegments: totalSegments
        ]
        if let sessionID, !sessionID.isEmpty {
            dict[WatchSyncKeys.sessionID] = sessionID
        }
        return dict
    }

    public static func fromDictionary(_ dict: [String: Any]?) -> WatchRecordingTransferMetadata {
        let recordingID = (dict?[WatchSyncKeys.recordingID] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (dict?[WatchSyncKeys.title] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let recordedAt = (dict?[WatchSyncKeys.recordedAtEpoch] as? Double) ?? Date().timeIntervalSince1970
        let duration = (dict?[WatchSyncKeys.durationSeconds] as? Double) ?? 0
        let source = (dict?[WatchSyncKeys.sourceDevice] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawSessionID = (dict?[WatchSyncKeys.sessionID] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let segIdx = (dict?[WatchSyncKeys.segmentIndex] as? Int)
            ?? (dict?[WatchSyncKeys.segmentIndex] as? NSNumber)?.intValue
            ?? 0
        let isFinal = (dict?[WatchSyncKeys.isFinalSegment] as? Bool) ?? true
        let totalSegs = (dict?[WatchSyncKeys.totalSegments] as? Int)
            ?? (dict?[WatchSyncKeys.totalSegments] as? NSNumber)?.intValue
            ?? max(1, segIdx + 1)

        return WatchRecordingTransferMetadata(
            recordingID: (recordingID?.isEmpty == false ? recordingID! : UUID().uuidString),
            title: (title?.isEmpty == false ? title! : "AppleWatch錄音"),
            recordedAtEpoch: recordedAt,
            durationSeconds: max(0, duration),
            sourceDevice: (source?.isEmpty == false ? source! : "AppleWatch"),
            sessionID: (rawSessionID?.isEmpty == false ? rawSessionID : nil),
            segmentIndex: max(0, segIdx),
            isFinalSegment: isFinal,
            totalSegments: max(1, totalSegs)
        )
    }
}

/// Shared dictionary keys for WatchConnectivity messages, contexts, and file transfer metadata.
public enum WatchSyncKeys {
    public static let command = "mmp_watch_command"
    public static let commandTitle = "mmp_watch_command_title"

    public static let isRecording = "mmp_phone_is_recording"
    public static let elapsedSeconds = "mmp_phone_elapsed_seconds"
    public static let meetingTitle = "mmp_phone_meeting_title"
    public static let lastStatusMessage = "mmp_phone_last_status"
    public static let updatedAtEpoch = "mmp_phone_updated_at"

    public static let recordingID = "mmp_watch_recording_id"
    public static let title = "mmp_watch_title"
    public static let recordedAtEpoch = "mmp_watch_recorded_at"
    public static let durationSeconds = "mmp_watch_duration_seconds"
    public static let sourceDevice = "mmp_watch_source_device"
    public static let sessionID = "mmp_watch_session_id"
    public static let segmentIndex = "mmp_watch_segment_index"
    public static let isFinalSegment = "mmp_watch_is_final_segment"
    public static let totalSegments = "mmp_watch_total_segments"

    /// Helper to detect whether a recording filename originated from Apple Watch.
    public static func isWatchRecordingFileName(_ fileName: String) -> Bool {
        let lower = fileName.lowercased()
        return lower.contains("applewatch") || lower.contains("apple_watch") || lower.contains("_watch_")
    }
}
