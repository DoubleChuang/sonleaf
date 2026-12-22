import Foundation
import Testing
@testable import MeetingRecorderCore

@Test
func watchPhoneStatusSnapshotRoundTrip() {
    let snapshot = WatchPhoneStatusSnapshot(
        isRecording: true,
        elapsedSeconds: 142.5,
        meetingTitle: "客戶例會",
        lastStatusMessage: "正在錄音",
        updatedAtEpoch: 1_765_000_000
    )

    let dict = snapshot.toDictionary()
    let decoded = WatchPhoneStatusSnapshot.fromDictionary(dict)

    #expect(decoded == snapshot)
}

@Test
func watchRecordingMetadataRoundTripAndFallback() {
    let meta = WatchRecordingTransferMetadata(
        recordingID: "rec-001",
        title: "週會重點",
        recordedAtEpoch: 1_765_000_123,
        durationSeconds: 85.2,
        sourceDevice: "AppleWatch"
    )

    let decoded = WatchRecordingTransferMetadata.fromDictionary(meta.toDictionary())
    #expect(decoded == meta)

    let fallback = WatchRecordingTransferMetadata.fromDictionary(nil)
    #expect(fallback.title == "AppleWatch錄音")
    #expect(fallback.sourceDevice == "AppleWatch")
    #expect(fallback.durationSeconds == 0)
}

@Test
func watchFileNameDetection() {
    #expect(WatchSyncKeys.isWatchRecordingFileName("20261209_1500_AppleWatch_會議_external.m4a"))
    #expect(WatchSyncKeys.isWatchRecordingFileName("20261209_1500_客戶拜訪_Apple_Watch_iphone_external.m4a"))
    #expect(!WatchSyncKeys.isWatchRecordingFileName("20261209_1500_Teams_external.m4a"))
}

/// Regression guard for Swift 6 (`SE-0423`): non-`@Sendable` Objective-C callbacks (such as
/// `WCSession.sendMessage` `replyHandler` / `errorHandler`) invoked on a background `OperationQueue`
/// must be formed in a `nonisolated` helper so they never trap with `_swift_task_reportUnexpectedExecutor`.
@MainActor
private final class MockMainActorWatchCoordinator {
    var latestSnapshot: WatchPhoneStatusSnapshot?

    static nonisolated func simulateBackgroundObjCReply(
        queue: OperationQueue,
        payload: [String: Any],
        onReply: @escaping @Sendable (WatchPhoneStatusSnapshot?) -> Void
    ) {
        let nonSendableObjCCallback: ([String: Any]) -> Void = { raw in
            onReply(WatchPhoneStatusSnapshot.fromDictionary(raw))
        }
        nonisolated(unsafe) let callback = nonSendableObjCCallback
        nonisolated(unsafe) let box = payload
        queue.addOperation {
            callback(box)
        }
    }

    func requestStatusOverBackgroundQueue() async {
        let bgQueue = OperationQueue()
        bgQueue.qualityOfService = .utility
        let sample = WatchPhoneStatusSnapshot(
            isRecording: true,
            elapsedSeconds: 18,
            meetingTitle: "手錶測試",
            lastStatusMessage: "錄音中"
        ).toDictionary()

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            Self.simulateBackgroundObjCReply(queue: bgQueue, payload: sample) { [weak self] snapshot in
                Task { @MainActor [weak self] in
                    self?.latestSnapshot = snapshot
                    continuation.resume()
                }
            }
        }
    }
}

@Test
@MainActor
func backgroundOperationQueueReplyDoesNotTrapMainActorIsolation() async {
    let coordinator = MockMainActorWatchCoordinator()
    await coordinator.requestStatusOverBackgroundQueue()
    #expect(coordinator.latestSnapshot?.isRecording == true)
    #expect(coordinator.latestSnapshot?.meetingTitle == "手錶測試")
}
