import MeetingRecorderCore
import SwiftUI

/// Root coordinator owned by the Watch App lifecycle so `WCSession` activates immediately
/// (including background wakes) and recorder segment callbacks never disconnect across view redraws.
@MainActor
final class WatchAppCoordinator: ObservableObject {
    let recorder: WatchAudioRecorder
    let sessionManager: WatchSessionManager

    init() {
        let rec = WatchAudioRecorder()
        let sess = WatchSessionManager()
        self.recorder = rec
        self.sessionManager = sess

        rec.onSegmentReadyForTransfer = { [weak sess] fileURL, metadata in
            sess?.enqueueRecordingTransfer(fileURL: fileURL, metadata: metadata)
        }

        // Rescue any segments left in Staging/ after a previous crash or battery drain
        let rescued = rec.recoverInterruptedStagingRecordings()
        for (url, meta) in rescued {
            sess.enqueueRecordingTransfer(fileURL: url, metadata: meta)
        }
        sess.refreshPendingCount()
    }
}

@main
struct MeetingRecorderWatchApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var coordinator = WatchAppCoordinator()

    var body: some Scene {
        WindowGroup {
            WatchContentView(
                recorder: coordinator.recorder,
                sessionManager: coordinator.sessionManager
            )
            .environment(\.locale, InterfacePreferences.shared.language.locale)
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .active {
                    coordinator.recorder.resumeIfInterrupted()
                    coordinator.sessionManager.refreshPendingCount()
                    if coordinator.sessionManager.pendingLocalFileCount > 0 {
                        coordinator.sessionManager.retryPendingTransfers()
                    }
                }
            }
        }
    }
}
