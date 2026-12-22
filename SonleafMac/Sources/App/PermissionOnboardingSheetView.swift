import MeetingRecorderCore
import Foundation
import AppKit
import SwiftUI
import MacRecorderCore

// MARK: - Native AppKit Drag Source (Identical to Finder Drag into System Settings)

final class DraggableAppBundleNSView: NSView, NSDraggingSource {
    var appURLProvider: () -> URL = { TCCPermissionSnapshot.canonicalDraggableAppBundleURL() }
    var onDraggingChanged: ((Bool) -> Void)?

    private var mouseDownPoint: NSPoint?
    private var isDraggingSessionActive = false

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        // Allows single-gesture drag even while macOS System Settings is the active foreground app.
        true
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: isDraggingSessionActive ? .closedHand : .openHand)
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownPoint = convert(event.locationInWindow, from: nil)
    }

    override func mouseUp(with event: NSEvent) {
        mouseDownPoint = nil
    }

    override func mouseDragged(with event: NSEvent) {
        guard !isDraggingSessionActive else { return }
        let current = convert(event.locationInWindow, from: nil)
        if let start = mouseDownPoint {
            let dx = current.x - start.x
            let dy = current.y - start.y
            guard (dx * dx + dy * dy) >= 9.0 else { return }
        }

        let appURL = appURLProvider()
        let item = NSDraggingItem(pasteboardWriter: appURL as NSURL)

        let rawIcon = NSWorkspace.shared.icon(forFile: appURL.path)
        let dragIcon: NSImage = (rawIcon.copy() as? NSImage) ?? rawIcon
        dragIcon.size = NSSize(width: 56, height: 56)

        let dragRect = NSRect(x: current.x - 28, y: current.y - 28, width: 56, height: 56)
        item.setDraggingFrame(dragRect, contents: dragIcon)

        isDraggingSessionActive = true
        window?.invalidateCursorRects(for: self)
        onDraggingChanged?(true)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? [.copy, .link, .generic] : .copy
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        isDraggingSessionActive = false
        mouseDownPoint = nil
        window?.invalidateCursorRects(for: self)
        onDraggingChanged?(false)
    }
}

struct NativeDraggableAppOverlay: NSViewRepresentable {
    var onDraggingChanged: (Bool) -> Void

    func makeNSView(context: Context) -> DraggableAppBundleNSView {
        let view = DraggableAppBundleNSView(frame: .zero)
        view.onDraggingChanged = onDraggingChanged
        return view
    }

    func updateNSView(_ nsView: DraggableAppBundleNSView, context: Context) {
        nsView.onDraggingChanged = onDraggingChanged
    }
}

// MARK: - Live Permission Companion ViewModel

@MainActor
final class PermissionOnboardingViewModel: ObservableObject {
    @Published var snapshot: TCCPermissionSnapshot = .current()
    @Published var freshScreenCaptureGranted: Bool = false
    @Published var isRequesting: Bool = false
    @Published var isDraggingApp: Bool = false
    @Published var copiedPathFeedback: Bool = false
    @Published var dockSide: SystemSettingsWindowTracker.CompanionDockSide = .right
    @Published var isSystemSettingsVisible: Bool = false
    @Published var focus: PermissionSetupFocus = .all
    @Published var autoStartRecording: Bool = false
    @Published var feedbackText: String = uiText("已自動開啟系統權限設定頁！請打開開關，或直接拖拉下方「Sonleaf.app」進去。")

    private var pollTimer: Timer?
    private var didComplete = false
    private var isProbingFreshPermission = false

    private weak var recorderViewModel: RecorderViewModel?
    private var onCompletedCallback: (@MainActor () -> Void)?
    private var onNeedsCleanRelaunchCallback: (@MainActor () -> Void)?

    var screenReady: Bool {
        snapshot.screenCaptureAuthorized || freshScreenCaptureGranted
    }

    var micReady: Bool {
        snapshot.microphoneAuthorized
    }

    var allBothGranted: Bool {
        screenReady && micReady
    }

    var grantedCount: Int {
        (screenReady ? 1 : 0) + (micReady ? 1 : 0)
    }

    var targetPermissionsSatisfied: Bool {
        if autoStartRecording, let vm = recorderViewModel {
            let source = vm.sourceState.activeSource
            let usingLoopback = source == .internalSystem && !(vm.sourceState.selectedLoopbackDeviceUID ?? "").isEmpty
            let needsScreen = source.includesInternal && !usingLoopback
            let needsMic = source.includesExternal || usingLoopback
            return (!needsScreen || screenReady) && (!needsMic || micReady)
        }
        switch focus {
        case .all:
            return screenReady && micReady
        case .screenCapture:
            return screenReady
        case .microphone:
            return micReady
        }
    }

    var dragDirectionHint: String {
        if isDraggingApp {
            return uiText("放開滑鼠，即可將「Sonleaf.app」加入系統權限列表！")
        }
        switch dockSide {
        case .right:
            return uiText("按住此卡片，直接往左拖進旁邊「系統設定」清單放開")
        case .left:
            return uiText("按住此卡片，直接往右拖進旁邊「系統設定」清單放開")
        case .floatingTopRight:
            return uiText("按住此卡片，直接拖進「系統設定」權限清單放開")
        }
    }

    var dragDirectionSymbol: String {
        switch dockSide {
        case .right:
            return "arrow.left.circle.fill"
        case .left:
            return "arrow.right.circle.fill"
        case .floatingTopRight:
            return "arrow.up.left.and.arrow.down.right"
        }
    }

    func configureAndStart(
        viewModel: RecorderViewModel,
        focus: PermissionSetupFocus,
        autoStartRecording: Bool,
        onCompleted: @escaping @MainActor () -> Void,
        onNeedsCleanRelaunch: @escaping @MainActor () -> Void
    ) {
        self.recorderViewModel = viewModel
        self.focus = focus
        self.autoStartRecording = autoStartRecording
        self.onCompletedCallback = onCompleted
        self.onNeedsCleanRelaunchCallback = onNeedsCleanRelaunch
        self.didComplete = false
        self.snapshot = .current()
        viewModel.permissions = self.snapshot

        startPolling()

        Task { @MainActor [weak self] in
            await self?.triggerInitialPrompts(for: focus)
        }
    }

    func stopMonitoring() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    private func startPolling() {
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.pollOnce()
            }
        }
    }

    private func pollOnce() async {
        guard !didComplete else { return }
        let latest = TCCPermissionSnapshot.current()
        self.snapshot = latest
        recorderViewModel?.permissions = latest

        let checkScreenNeeded: Bool
        if autoStartRecording, let vm = recorderViewModel {
            let source = vm.sourceState.activeSource
            let usingLoopback = source == .internalSystem && !(vm.sourceState.selectedLoopbackDeviceUID ?? "").isEmpty
            checkScreenNeeded = source.includesInternal && !usingLoopback
        } else {
            checkScreenNeeded = (focus == .all || focus == .screenCapture)
        }

        // Inside App Sandbox, avoid spawning child processes; rely on CGPreflightScreenCaptureAccess().
        if !AppSandboxEnvironment.isSandboxed && !latest.screenCaptureAuthorized && !isProbingFreshPermission {
            isProbingFreshPermission = true
            let grantedInFresh = await TCCPermissionSnapshot.probeFreshProcessScreenCaptureAuthorized()
            isProbingFreshPermission = false
            guard !didComplete else { return }
            if grantedInFresh {
                freshScreenCaptureGranted = true
            }
        }

        if autoStartRecording, let vm = recorderViewModel {
            let source = vm.sourceState.activeSource
            let usingLoopback = source == .internalSystem && !(vm.sourceState.selectedLoopbackDeviceUID ?? "").isEmpty
            if latest.isAuthorized(for: source, usingVirtualLoopback: usingLoopback) {
                didComplete = true
                stopMonitoring()
                feedbackText = uiText("🎉 權限已就緒！正在立即開始錄音…")
                onCompletedCallback?()
                return
            }
            if checkScreenNeeded && freshScreenCaptureGranted && !latest.screenCaptureAuthorized {
                let micSatisfied = !(source.includesExternal || usingLoopback) || latest.microphoneAuthorized
                if micSatisfied {
                    didComplete = true
                    stopMonitoring()
                    feedbackText = uiText("✅ 偵測到「螢幕與系統音訊錄製」已開通，請手動重新開啟「Sonleaf 聲箋」以套用權限並開始錄音。")
                    onNeedsCleanRelaunchCallback?()
                } else {
                    feedbackText = uiText("✅ 已偵測「螢幕與系統音訊錄製」已開啟，請再允許「麥克風」後重新啟動應用程式即可開始錄音。")
                }
            }
            return
        }

        // Pure setup mode (Settings / Onboarding Wizard / Menu Bar): never auto-start recording.
        if freshScreenCaptureGranted && !latest.screenCaptureAuthorized {
            let readyToReload = (focus == .screenCapture) || latest.microphoneAuthorized
            if readyToReload {
                didComplete = true
                stopMonitoring()
                feedbackText = uiText("✅ 偵測到「螢幕與系統音訊錄製」已開通，請手動結束並重新開啟應用程式以套用新權限。")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) { [weak self] in
                    self?.onNeedsCleanRelaunchCallback?()
                }
                return
            } else {
                feedbackText = uiText("✅ 「螢幕與系統音訊錄製」已開啟！再點擊下方「彈出允許麥克風」即可完成設定。")
            }
        } else if targetPermissionsSatisfied {
            if allBothGranted {
                feedbackText = uiText("🎉 兩項錄音權限都已開通！您現在隨時可以錄製電腦內部聲音與麥克風。")
            } else if focus == .microphone && micReady {
                feedbackText = uiText("✅ 麥克風權限已開通！如尚未開啟「螢幕與系統音訊錄製」，亦可在此一併設定。")
            } else if focus == .screenCapture && screenReady {
                feedbackText = uiText("✅ 螢幕與系統音訊錄製已開通！如尚未授權「麥克風」，亦可在此一併完成。")
            }
        }
    }

    private func triggerInitialPrompts(for requestedFocus: PermissionSetupFocus) async {
        isRequesting = true
        defer { isRequesting = false }

        snapshot = .current()
        recorderViewModel?.permissions = snapshot

        switch requestedFocus {
        case .microphone:
            if snapshot.microphoneAuthorized {
                feedbackText = uiText("✅ 麥克風目前已授權；已為您開啟「麥克風」系統設定頁供檢視或調整。")
                TCCPermissionSnapshot.openMicrophoneSettings()
            } else if snapshot.microphoneNotDetermined {
                feedbackText = uiText("正在彈出 macOS 原生「允許取用麥克風」視窗（點「允許」即可一步完成；系統設定內無 ＋ 號，需先觸發此視窗才會顯示「Sonleaf 聲箋」）…")
                let granted = await TCCPermissionSnapshot.requestMicrophoneWithSmartFallback(
                    forceResetPrompt: false,
                    openSettingsOnFallback: true
                )
                snapshot = .current()
                recorderViewModel?.permissions = snapshot
                if granted {
                    feedbackText = uiText("🎉 麥克風已授權完成！若「螢幕與系統音訊錄製」尚未設定，也可在此一併完成。")
                } else {
                    feedbackText = uiText("已將「Sonleaf 聲箋」加入系統設定的「麥克風」清單並打開設定頁！請打開旁邊的開關，或點「重新彈出授權」。")
                }
            } else {
                feedbackText = uiText("已開啟「系統設定 → 麥克風」！請打開清單中的「Sonleaf 聲箋」開關，或直接點下方「重新彈出系統授權」。")
                TCCPermissionSnapshot.openMicrophoneSettings()
            }

        case .screenCapture:
            if snapshot.screenCaptureAuthorized {
                feedbackText = uiText("✅ 「螢幕與系統音訊錄製」目前已授權；已為您打開系統設定頁並附上拖拉卡片。")
                TCCPermissionSnapshot.openScreenCaptureSettings()
            } else {
                feedbackText = uiText("正在向 macOS 註冊「Sonleaf 聲箋」並開啟「螢幕與系統音訊錄製」設定頁…")
                _ = await TCCPermissionSnapshot.requestScreenCaptureWithAutoRegistration(forceReset: false)
                snapshot = .current()
                recorderViewModel?.permissions = snapshot
                feedbackText = uiText("已打開「螢幕與系統音訊錄製」！請開啟清單中「Sonleaf 聲箋」開關，或直接按住下方圖示拖進清單放開。")
            }

        case .all:
            if !snapshot.microphoneAuthorized && snapshot.microphoneNotDetermined {
                feedbackText = uiText("步驟 1/2：正在彈出 macOS 原生「允許取用麥克風」對話框，請點擊「允許」…")
                _ = await TCCPermissionSnapshot.requestMicrophoneWithSmartFallback(
                    forceResetPrompt: false,
                    openSettingsOnFallback: false
                )
                snapshot = .current()
                recorderViewModel?.permissions = snapshot
            }

            if !snapshot.screenCaptureAuthorized {
                feedbackText = uiText("步驟 2/2：正在自動開啟「螢幕與系統音訊錄製」設定頁，請開啟開關或直接把下方「Sonleaf.app」拖進清單！")
                _ = await TCCPermissionSnapshot.requestScreenCaptureWithAutoRegistration(forceReset: false)
                snapshot = .current()
                recorderViewModel?.permissions = snapshot
            } else if !snapshot.microphoneAuthorized {
                feedbackText = uiText("「螢幕與系統音訊錄製」已就緒！正在開啟「麥克風」設定頁，請開啟「Sonleaf 聲箋」開關或點擊「重新彈出授權」。")
                TCCPermissionSnapshot.openMicrophoneSettings()
            } else {
                feedbackText = uiText("🎉 兩項系統錄音權限都已就緒！已開啟「螢幕與系統音訊錄製」供檢視。")
                TCCPermissionSnapshot.openScreenCaptureSettings()
            }
        }

        if autoStartRecording,
           !didComplete,
           let vm = recorderViewModel {
            let source = vm.sourceState.activeSource
            let usingLoopback = source == .internalSystem && !(vm.sourceState.selectedLoopbackDeviceUID ?? "").isEmpty
            if snapshot.isAuthorized(for: source, usingVirtualLoopback: usingLoopback) {
                didComplete = true
                stopMonitoring()
                onCompletedCallback?()
            }
        }
    }

    func openScreenCaptureSettings() {
        Task { @MainActor in
            isRequesting = true
            feedbackText = uiText("已開啟「螢幕與系統音訊錄製」設定頁！請直接打開開關，或把上方「Sonleaf.app」拖進清單。")
            if snapshot.screenCaptureAuthorized {
                TCCPermissionSnapshot.openScreenCaptureSettings()
            } else {
                _ = await TCCPermissionSnapshot.requestScreenCaptureWithAutoRegistration(forceReset: false)
            }
            snapshot = .current()
            recorderViewModel?.permissions = snapshot
            isRequesting = false
        }
    }

    func retriggerScreenCaptureRegistration() {
        Task { @MainActor in
            isRequesting = true
            feedbackText = uiText("正在重新向 macOS 註冊「Sonleaf 聲箋」並開啟「螢幕與系統音訊錄製」設定頁…")
            _ = await TCCPermissionSnapshot.requestScreenCaptureWithAutoRegistration(forceReset: true)
            snapshot = .current()
            recorderViewModel?.permissions = snapshot
            isRequesting = false
            feedbackText = uiText("已重新註冊並打開「螢幕與系統音訊錄製」！若未看到開關，直接把上方圖示拖進清單即可。")
        }
    }

    func triggerMicrophoneSetup(forceResetPrompt: Bool) {
        Task { @MainActor in
            isRequesting = true
            feedbackText = forceResetPrompt
                ? uiText("正在重置本機麥克風項目並重新彈出 macOS 原生「允許」視窗…")
                : uiText("正在請求麥克風權限（系統彈窗請按「允許」；若曾拒絕將自動開啟麥克風設定頁）…")
            let granted = await TCCPermissionSnapshot.requestMicrophoneWithSmartFallback(
                forceResetPrompt: forceResetPrompt,
                openSettingsOnFallback: true
            )
            snapshot = .current()
            recorderViewModel?.permissions = snapshot
            isRequesting = false
            if granted {
                feedbackText = uiText("🎉 麥克風權限已授權完成！")
            } else {
                feedbackText = uiText("已打開「系統設定 → 麥克風」並註冊「Sonleaf 聲箋」，請開啟旁邊的開關（或按「重新彈出授權」）。")
            }
        }
    }

    func openMicrophoneSettingsOnly() {
        TCCPermissionSnapshot.openMicrophoneSettings()
        feedbackText = uiText("已開啟「系統設定 → 麥克風」；請開啟清單中「Sonleaf 聲箋」的開關（若列表未顯示，請按「重新彈出授權」）。")
    }

    func revealAppInFinder() {
        let url = TCCPermissionSnapshot.canonicalDraggableAppBundleURL()
        NSWorkspace.shared.activateFileViewerSelecting([url])
        feedbackText = uiText("已在 Finder 標出「{0}」，也可從 Finder 直接拖入系統設定。", url.lastPathComponent)
    }

    func copyAppPath() {
        let url = TCCPermissionSnapshot.canonicalDraggableAppBundleURL()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.path, forType: .string)
        copiedPathFeedback = true
        feedbackText = uiText("已複製路徑 {0}（在系統設定點 ＋ 後按 ⌘⇧G 貼上亦可加入）。", url.path)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.copiedPathFeedback = false
        }
    }

    func handlePrimaryAction() {
        Task { @MainActor in
            let latest = TCCPermissionSnapshot.current()
            snapshot = latest
            recorderViewModel?.permissions = latest

            if autoStartRecording, let vm = recorderViewModel {
                let source = vm.sourceState.activeSource
                let usingLoopback = source == .internalSystem && !(vm.sourceState.selectedLoopbackDeviceUID ?? "").isEmpty
                if latest.isAuthorized(for: source, usingVirtualLoopback: usingLoopback) {
                    didComplete = true
                    stopMonitoring()
                    onCompletedCallback?()
                    return
                }
                let needsScreen = source.includesInternal && !usingLoopback
                if needsScreen && !latest.screenCaptureAuthorized {
                    let grantedInFresh = await TCCPermissionSnapshot.probeFreshProcessScreenCaptureAuthorized()
                    if grantedInFresh {
                        freshScreenCaptureGranted = true
                        let micOK = !(source.includesExternal || usingLoopback) || latest.microphoneAuthorized
                        if micOK {
                            didComplete = true
                            stopMonitoring()
                            onNeedsCleanRelaunchCallback?()
                            return
                        }
                    }
                    openScreenCaptureSettings()
                } else {
                    triggerMicrophoneSetup(forceResetPrompt: false)
                }
                return
            }

            // Pure setup mode
            if freshScreenCaptureGranted && !latest.screenCaptureAuthorized {
                didComplete = true
                stopMonitoring()
                onNeedsCleanRelaunchCallback?()
                return
            }

            if allBothGranted || targetPermissionsSatisfied {
                stopMonitoring()
                PermissionFloatingCompanionController.shared.dismiss()
                return
            }

            if !screenReady && (focus == .all || focus == .screenCapture) {
                openScreenCaptureSettings()
            } else {
                triggerMicrophoneSetup(forceResetPrompt: false)
            }
        }
    }
}

// MARK: - Always-On-Top Floating Companion Panel Controller (PermissionFlow Pattern)

@MainActor
final class PermissionFloatingCompanionController: NSObject, NSWindowDelegate {
    static let shared = PermissionFloatingCompanionController()

    private var panel: NSPanel?
    private let onboarding = PermissionOnboardingViewModel()
    private var trackingTimer: Timer?
    private var isProgrammaticMove = false
    private var userManuallyMoved = false
    private weak var activeRecorderViewModel: RecorderViewModel?

    private override init() {
        super.init()
    }

    var isVisible: Bool {
        panel?.isVisible ?? false
    }

    func present(
        viewModel: RecorderViewModel,
        focus: PermissionSetupFocus,
        autoStartRecording: Bool
    ) {
        self.activeRecorderViewModel = viewModel
        self.userManuallyMoved = false

        let targetPanel = ensurePanel(viewModel: viewModel)
        resizePanelToFit(targetPanel)
        snapBesideSystemSettingsIfNeeded(animated: false)
        targetPanel.orderFrontRegardless()

        onboarding.configureAndStart(
            viewModel: viewModel,
            focus: focus,
            autoStartRecording: autoStartRecording,
            onCompleted: { [weak self, weak viewModel] in
                self?.dismiss()
                if autoStartRecording {
                    viewModel?.completePermissionOnboardingAndStart()
                }
            },
            onNeedsCleanRelaunch: { [weak self, weak viewModel] in
                self?.dismiss()
                viewModel?.relaunchForNewlyGrantedPermission(autoStartRecording: autoStartRecording)
            }
        )

        startWindowTrackingTimer()
    }

    func dismiss() {
        trackingTimer?.invalidate()
        trackingTimer = nil
        onboarding.stopMonitoring()
        panel?.orderOut(nil)
    }

    private func ensurePanel(viewModel: RecorderViewModel) -> NSPanel {
        if let existing = panel {
            return existing
        }
        let created = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: 530),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        created.title = uiText("會議錄音 — 權限設定小幫手")
        created.titleVisibility = .hidden
        created.titlebarAppearsTransparent = true
        created.isFloatingPanel = true
        created.level = .floating
        // CRITICAL: NSPanel defaults hidesOnDeactivate to true! Must stay visible while System Settings is frontmost.
        created.hidesOnDeactivate = false
        created.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        // CRITICAL: Keep false so dragging the DraggableAppBundleNSView never drags the panel window instead!
        created.isMovableByWindowBackground = false
        created.isReleasedWhenClosed = false
        created.delegate = self

        let rootView = PermissionFloatingCompanionView(
            viewModel: viewModel,
            onboarding: onboarding,
            onClose: { [weak self] in
                self?.activeRecorderViewModel?.clearPendingPermissionState()
                self?.dismiss()
            }
        )
        created.contentViewController = NSHostingController(rootView: rootView)
        self.panel = created
        return created
    }

    private func resizePanelToFit(_ panel: NSPanel) {
        guard let contentView = panel.contentViewController?.view else { return }
        contentView.layoutSubtreeIfNeeded()
        let fitting = contentView.fittingSize
        let targetWidth = max(440, fitting.width)
        let targetHeight = min(max(460, fitting.height), 680)
        panel.setContentSize(NSSize(width: targetWidth, height: targetHeight))
    }

    private func startWindowTrackingTimer() {
        trackingTimer?.invalidate()
        trackingTimer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.snapBesideSystemSettingsIfNeeded(animated: true)
            }
        }
    }

    private func snapBesideSystemSettingsIfNeeded(animated: Bool) {
        guard let panel else { return }
        let settingsFrame = SystemSettingsWindowTracker.frontmostSystemSettingsAppKitFrame()
        onboarding.isSystemSettingsVisible = (settingsFrame != nil)

        guard !userManuallyMoved else { return }

        let targetScreen: NSScreen?
        if let settingsFrame {
            let center = NSPoint(x: settingsFrame.midX, y: settingsFrame.midY)
            targetScreen = NSScreen.screens.first(where: { $0.frame.contains(center) }) ?? NSScreen.main
        } else {
            let mouseLoc = NSEvent.mouseLocation
            targetScreen = NSScreen.screens.first(where: { NSMouseInRect(mouseLoc, $0.frame, false) }) ?? NSScreen.main
        }
        guard let visibleFrame = targetScreen?.visibleFrame else { return }

        let placement = SystemSettingsWindowTracker.computeCompanionPlacement(
            panelSize: panel.frame.size,
            settingsFrame: settingsFrame,
            visibleFrame: visibleFrame,
            gap: 14
        )
        onboarding.dockSide = placement.side

        let currentOrigin = panel.frame.origin
        let delta = hypot(currentOrigin.x - placement.origin.x, currentOrigin.y - placement.origin.y)
        guard delta > 2.0 else { return }

        isProgrammaticMove = true
        let newFrame = NSRect(origin: placement.origin, size: panel.frame.size)
        if animated && panel.isVisible {
            panel.setFrame(newFrame, display: true, animate: true)
        } else {
            panel.setFrameOrigin(placement.origin)
        }
        DispatchQueue.main.async { [weak self] in
            self?.isProgrammaticMove = false
        }
    }

    func windowDidMove(_ notification: Notification) {
        if !isProgrammaticMove {
            userManuallyMoved = true
        }
    }

    func windowWillClose(_ notification: Notification) {
        trackingTimer?.invalidate()
        trackingTimer = nil
        onboarding.stopMonitoring()
        activeRecorderViewModel?.clearPendingPermissionState()
    }
}

// MARK: - Floating Companion UI

struct PermissionFloatingCompanionView: View {
    @ObservedObject var viewModel: RecorderViewModel
    @ObservedObject var onboarding: PermissionOnboardingViewModel
    var onClose: () -> Void

    private var canonicalAppName: String {
        TCCPermissionSnapshot.canonicalDraggableAppBundleURL().lastPathComponent
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Compact Top Header
            HStack(spacing: 12) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 44, height: 44)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .shadow(color: .black.opacity(0.14), radius: 3, y: 1)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(uiText("權限設定小幫手"))
                            .font(.headline.weight(.bold))
                        Text(uiText("{0}/2 已就緒", onboarding.grantedCount))
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background((onboarding.allBothGranted ? Color.green : Color.accentColor).opacity(0.15))
                            .foregroundStyle(onboarding.allBothGranted ? Color.green : Color.accentColor)
                            .clipShape(Capsule())
                    }
                    Text(uiText("常駐於「系統設定」旁 · 無需手動前往 Finder 尋找 App"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.top, 4)

            // Prominent Native Draggable App Card (Top & Center!)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: onboarding.dragDirectionSymbol)
                        .foregroundStyle(onboarding.isDraggingApp ? Color.green : Color.accentColor)
                    Text(uiText("直接拖拉 App 進旁邊「系統設定」權限列表"))
                        .font(.caption.weight(.semibold))
                    Spacer()
                }

                ZStack {
                    HStack(spacing: 12) {
                        Image(nsImage: NSApp.applicationIconImage)
                            .resizable()
                            .frame(width: 44, height: 44)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .shadow(color: .black.opacity(0.16), radius: 3, y: 1)

                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 5) {
                                Text(uiText("Sonleaf 聲箋"))
                                    .font(.subheadline.weight(.bold))
                                Text("(\(canonicalAppName))")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            Text(onboarding.dragDirectionHint)
                                .font(.caption)
                                .foregroundStyle(onboarding.isDraggingApp ? Color.green : Color.accentColor)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        Image(systemName: "hand.draw.fill")
                            .font(.title3)
                            .foregroundStyle(onboarding.isDraggingApp ? Color.green : Color.accentColor)
                    }
                    .padding(11)
                    .background(
                        (onboarding.isDraggingApp ? Color.green : Color.accentColor)
                            .opacity(onboarding.isDraggingApp ? 0.14 : 0.08)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .strokeBorder(
                                style: StrokeStyle(lineWidth: onboarding.isDraggingApp ? 2.0 : 1.3, dash: onboarding.isDraggingApp ? [] : [5, 3])
                            )
                            .foregroundStyle(onboarding.isDraggingApp ? Color.green : Color.accentColor.opacity(0.65))
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))

                    // Transparent native AppKit NSDraggingSource overlay so 1-gesture drag works
                    // even when macOS System Settings is the focused foreground app.
                    NativeDraggableAppOverlay { dragging in
                        onboarding.isDraggingApp = dragging
                    }
                }
                .frame(minHeight: 68)

                HStack(spacing: 8) {
                    Button {
                        onboarding.revealAppInFinder()
                    } label: {
                        Label(uiText("在 Finder 標出 App"), systemImage: "folder")
                            .font(.caption)
                    }
                    .controlSize(.small)

                    Button {
                        onboarding.copyAppPath()
                    } label: {
                        Label(onboarding.copiedPathFeedback ? uiText("已複製路徑") : uiText("複製 App 路徑"), systemImage: onboarding.copiedPathFeedback ? "checkmark" : "doc.on.doc")
                            .font(.caption)
                    }
                    .controlSize(.small)

                    Spacer()

                    if onboarding.isSystemSettingsVisible {
                        Label(uiText("已跟隨系統設定"), systemImage: "link")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(11)
            .background(Color(nsColor: .controlBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

            // Live Guidance Banner
            HStack(alignment: .top, spacing: 8) {
                if onboarding.isRequesting {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: onboarding.allBothGranted ? "checkmark.seal.fill" : "sparkles")
                        .foregroundStyle(onboarding.allBothGranted ? Color.green : Color.accentColor)
                }
                Text(onboarding.feedbackText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background((onboarding.allBothGranted ? Color.green : Color.accentColor).opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

            // Two Permission Cards (Screen & System Audio + Microphone)
            VStack(spacing: 9) {
                permissionRowCard(
                    title: uiText("螢幕與系統音訊錄製"),
                    subtitle: uiText("錄製電腦內部聲音（Teams / Zoom / WeChat / 騰訊會議）· 支援直接拖拉加入"),
                    granted: onboarding.screenReady,
                    statusLabel: onboarding.snapshot.screenCaptureAuthorized
                        ? uiText("已授權")
                        : (onboarding.freshScreenCaptureGranted ? uiText("已開通，載入中") : uiText("待開啟")),
                    highlighted: onboarding.focus == .screenCapture && !onboarding.screenReady,
                    primaryLabel: onboarding.screenReady ? uiText("檢視設定頁") : uiText("打開「螢幕錄製」設定"),
                    primaryAction: { onboarding.openScreenCaptureSettings() },
                    secondaryLabel: onboarding.screenReady ? nil : uiText("重新加入清單"),
                    secondaryAction: onboarding.screenReady ? nil : { onboarding.retriggerScreenCaptureRegistration() }
                )

                permissionRowCard(
                    title: uiText("麥克風權限"),
                    subtitle: uiText("錄製您本人的發言與現場會議 · macOS 需先點「允許」彈窗才會出現在列表"),
                    granted: onboarding.micReady,
                    statusLabel: onboarding.snapshot.microphoneStatusLabel,
                    highlighted: onboarding.focus == .microphone && !onboarding.micReady,
                    primaryLabel: onboarding.micReady
                        ? uiText("檢視設定頁")
                        : (onboarding.snapshot.microphoneNotDetermined ? uiText("一鍵彈出「允許」") : uiText("打開「麥克風」設定")),
                    primaryAction: {
                        if onboarding.micReady {
                            onboarding.openMicrophoneSettingsOnly()
                        } else if onboarding.snapshot.microphoneNotDetermined {
                            onboarding.triggerMicrophoneSetup(forceResetPrompt: false)
                        } else {
                            onboarding.openMicrophoneSettingsOnly()
                        }
                    },
                    secondaryLabel: (!onboarding.micReady && !onboarding.snapshot.microphoneNotDetermined) ? uiText("重新彈出授權") : nil,
                    secondaryAction: (!onboarding.micReady && !onboarding.snapshot.microphoneNotDetermined)
                        ? { onboarding.triggerMicrophoneSetup(forceResetPrompt: true) }
                        : nil
                )
            }

            Text(uiText("提示：開啟「螢幕與系統音訊錄製」後若 macOS 提示「結束並重新開啟」，請直接點擊，或手動重新開啟應用程式以套用新權限。"))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()

            HStack {
                Button(uiText("關閉小幫手")) {
                    onClose()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button {
                    onboarding.handlePrimaryAction()
                } label: {
                    Text(primaryFooterButtonTitle)
                        .fontWeight(.semibold)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(18)
        .frame(width: 440)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var primaryFooterButtonTitle: String {
        if onboarding.autoStartRecording {
            if onboarding.targetPermissionsSatisfied {
                return onboarding.freshScreenCaptureGranted && !onboarding.snapshot.screenCaptureAuthorized
                    ? uiText("已開通，重新載入並錄音")
                    : uiText("權限已就緒，立即開始錄音")
            }
            return uiText("前往「系統設定」開啟權限")
        }
        if onboarding.freshScreenCaptureGranted && !onboarding.snapshot.screenCaptureAuthorized {
            return uiText("已開通，重新載入套用權限")
        }
        if onboarding.allBothGranted || onboarding.targetPermissionsSatisfied {
            return uiText("完成設定")
        }
        return uiText("開啟對應系統設定")
    }

    private func permissionRowCard(
        title: String,
        subtitle: String,
        granted: Bool,
        statusLabel: String,
        highlighted: Bool,
        primaryLabel: String,
        primaryAction: @escaping () -> Void,
        secondaryLabel: String?,
        secondaryAction: (() -> Void)?
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                    .font(.title3)
                    .foregroundStyle(granted ? Color.green : Color.orange)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(title)
                            .font(.subheadline.weight(.semibold))
                        Text(statusLabel)
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background((granted ? Color.green : Color.orange).opacity(0.15))
                            .foregroundStyle(granted ? Color.green : Color.orange)
                            .clipShape(Capsule())
                    }
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
            }

            HStack(spacing: 8) {
                Spacer()
                if let secondaryLabel, let secondaryAction {
                    Button(secondaryLabel, action: secondaryAction)
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                }
                if granted {
                    Button(primaryLabel, action: primaryAction)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                } else {
                    Button(primaryLabel, action: primaryAction)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
            }
        }
        .padding(11)
        .background(Color(nsColor: .controlBackgroundColor))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(highlighted ? Color.accentColor.opacity(0.55) : Color.clear, lineWidth: 1.2)
        )
        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
    }
}

// MARK: - First-Install Welcome Wizard (Non-Modal Overlay inside Main Window)

struct FirstInstallWelcomeCardView: View {
    @ObservedObject var viewModel: RecorderViewModel
    var onOpenStorageSettings: () -> Void

    private var allPermissionsReady: Bool {
        viewModel.permissions.screenCaptureAuthorized && viewModel.permissions.microphoneAuthorized
    }

    private var nextMissingFocus: PermissionSetupFocus {
        if !viewModel.permissions.screenCaptureAuthorized && !viewModel.permissions.microphoneAuthorized {
            return .all
        }
        if !viewModel.permissions.screenCaptureAuthorized {
            return .screenCapture
        }
        return .microphone
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            // Welcome Header
            HStack(spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 56, height: 56)
                    .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                    .shadow(color: .black.opacity(0.16), radius: 5, y: 2)

                VStack(alignment: .leading, spacing: 4) {
                    Text(uiText("歡迎使用「Sonleaf 聲箋」— 首次安裝快速設定"))
                        .font(.title3.weight(.bold))
                    Text(uiText("只需 30 秒完成一次設定，設定權限時會自動在「系統設定」旁彈出浮動拖拉小視窗，免去資料夾找檔。"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
            }

            VStack(spacing: 10) {
                // Step 1: Applications Folder Check
                checklistRow(
                    step: "1",
                    title: uiText("標準安裝於「應用程式」資料夾"),
                    subtitle: viewModel.isInstalledInApplications
                        ? uiText("已安裝於「應用程式」資料夾。")
                        : uiText("目前從外部路徑執行（建議先移至 /Applications，避免退出磁碟映像後權限失效）。"),
                    completed: viewModel.isInstalledInApplications,
                    badgeText: viewModel.isInstalledInApplications ? uiText("已就緒") : uiText("建議移入"),
                    actionLabel: nil,
                    action: {}
                )

                // Step 2: Screen & System Audio Recording
                checklistRow(
                    step: "2",
                    title: uiText("螢幕與系統音訊錄製（電腦內部聲音）"),
                    subtitle: uiText("擷取 Teams、Zoom、WeChat、騰訊會議聲音；點擊後自動打開設定並彈出浮動拖拉小視窗。"),
                    completed: viewModel.permissions.screenCaptureAuthorized,
                    badgeText: viewModel.permissions.screenCaptureStatusLabel,
                    actionLabel: viewModel.permissions.screenCaptureAuthorized ? uiText("檢視") : uiText("設定（彈出拖拉助手）"),
                    action: {
                        viewModel.startGuidedPermissionSetup(focus: .screenCapture, autoStartRecording: false)
                    }
                )

                // Step 3: Microphone Permission
                checklistRow(
                    step: "3",
                    title: uiText("麥克風權限（本人發言與現場會議）"),
                    subtitle: uiText("點擊後直接彈出 macOS 原生「允許」視窗；若曾拒絕將自動開啟麥克風設定與浮動小幫手。"),
                    completed: viewModel.permissions.microphoneAuthorized,
                    badgeText: viewModel.permissions.microphoneStatusLabel,
                    actionLabel: viewModel.permissions.microphoneAuthorized
                        ? uiText("檢視")
                        : (viewModel.permissions.microphoneNotDetermined ? uiText("立即授權麥克風") : uiText("設定（彈出拖拉助手）")),
                    action: {
                        viewModel.startGuidedPermissionSetup(focus: .microphone, autoStartRecording: false)
                    }
                )

                // Step 4: Menu Bar Login Standby + iPhone Sync
                HStack(spacing: 12) {
                    ZStack {
                        Circle()
                            .fill((viewModel.isLoginLaunchAgentEnabled ? Color.green : Color.secondary).opacity(0.16))
                            .frame(width: 26, height: 26)
                        Text("4")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(viewModel.isLoginLaunchAgentEnabled ? Color.green : Color.secondary)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text(uiText("選配：開機常駐選單列 & 雲端資料夾同步"))
                            .font(.subheadline.weight(.semibold))
                        Text(uiText("開機自動在右上角選單列待命，並可選擇 iCloud Drive 或 Google Drive 資料夾與 iPhone 共享錄音。"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()

                    HStack(spacing: 8) {
                        Button(viewModel.isLoginLaunchAgentEnabled ? uiText("已啟用常駐") : uiText("啟用選單列常駐")) {
                            viewModel.setLoginLaunchAgent(enabled: !viewModel.isLoginLaunchAgentEnabled)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button(uiText("儲存設定")) {
                            viewModel.dismissFirstInstallWelcome(remember: true)
                            onOpenStorageSettings()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                .padding(12)
                .background(Color(nsColor: .controlBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            if let installErrorText = viewModel.firstInstallErrorText {
                Label(installErrorText, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            Divider()

            HStack {
                Button(uiText("稍後再設定，先進主畫面")) {
                    viewModel.dismissFirstInstallWelcome(remember: true)
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                if allPermissionsReady {
                    Button {
                        viewModel.dismissFirstInstallWelcome(remember: true)
                    } label: {
                        Text(uiText("全部就緒，開始使用「Sonleaf 聲箋」"))
                            .fontWeight(.semibold)
                    }
                    .buttonStyle(.borderedProminent)
                } else {
                    Button {
                        viewModel.startGuidedPermissionSetup(focus: nextMissingFocus, autoStartRecording: false)
                    } label: {
                        Label(uiText("一鍵設定權限（彈出浮動拖拉小視窗）"), systemImage: "hand.draw")
                            .fontWeight(.semibold)
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(24)
        .frame(width: 620)
        .background(Color(nsColor: .windowBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.24), radius: 26, y: 12)
    }

    private func checklistRow(
        step: String,
        title: String,
        subtitle: String,
        completed: Bool,
        badgeText: String,
        actionLabel: String?,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill((completed ? Color.green : Color.orange).opacity(0.16))
                    .frame(width: 26, height: 26)
                if completed {
                    Image(systemName: "checkmark")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.green)
                } else {
                    Text(step)
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.orange)
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                    Text(badgeText)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background((completed ? Color.green : Color.orange).opacity(0.15))
                        .foregroundStyle(completed ? Color.green : Color.orange)
                        .clipShape(Capsule())
                }
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()

            if let actionLabel {
                if completed {
                    Button(actionLabel, action: action)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                } else {
                    Button(actionLabel, action: action)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
            }
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}
