import MeetingRecorderKit
import MeetingRecorderCore
import SwiftUI

@main
public struct MeetingRecorderIOSApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var viewModel = RecorderViewModel()

    public init() {}

    public var body: some Scene {
        WindowGroup {
            ContentView(viewModel: viewModel)
                .environment(\.locale, InterfacePreferences.shared.language.locale)
                .onChange(of: scenePhase) { _, newPhase in
                    if newPhase == .active {
                        viewModel.handleSceneBecameActive()
                    }
                }
        }
    }
}
