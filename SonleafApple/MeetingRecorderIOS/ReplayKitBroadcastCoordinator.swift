import Foundation
import MeetingRecorderCore
import ReplayKit
import SwiftUI

/// Wraps Apple's `RPSystemBroadcastPickerView` bound specifically to our
/// `MeetingRecorderBroadcastExtension` so the user can start/stop internal
/// screen/app audio capture (`ReplayKit`) in one tap.
public struct ReplayKitBroadcastPicker: UIViewRepresentable {
    public var includeMicrophone: Bool

    public init(includeMicrophone: Bool) {
        self.includeMicrophone = includeMicrophone
    }

    public func makeUIView(context: Context) -> UIView {
        let container = UIView(frame: CGRect(x: 0, y: 0, width: 64, height: 64))
        let picker = RPSystemBroadcastPickerView(frame: container.bounds)
        picker.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        picker.preferredExtension = AppGroupStorage.broadcastExtensionBundleIdentifier
        picker.showsMicrophoneButton = includeMicrophone

        // Style the internal button so it blends cleanly with SwiftUI controls.
        for subview in picker.subviews {
            if let button = subview as? UIButton {
                button.imageView?.tintColor = UIColor.systemRed
            }
        }

        container.addSubview(picker)
        return container
    }

    public func updateUIView(_ uiView: UIView, context: Context) {
        for subview in uiView.subviews {
            if let picker = subview as? RPSystemBroadcastPickerView {
                picker.preferredExtension = AppGroupStorage.broadcastExtensionBundleIdentifier
                picker.showsMicrophoneButton = includeMicrophone
            }
        }
    }
}

public enum ReplayKitGuidance {
    public static var steps: [String] {
        [
            uiText("1. 確認上方「目前音源」已切換至「手機內部的聲音 (Internal Screen/App Audio)」。"),
            uiText("2. 點擊下方紅色系統廣播按鈕，選擇「MeetingRecorderBroadcastExtension」並按「開始廣播」。"),
            uiText("3. 切換回 Teams / Zoom / 微信 / 騰訊會議進行會議（狀態列會顯示紅色錄製指示）。"),
            uiText("4. 會議結束後於控制中心或回到本 App 停止廣播，App 返回前景時會自動掃描錄音並依您的設定歸檔、生成會議紀要與多平台傳送。")
        ]
    }
}
