// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MacMeetingRecorder",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "MacRecorderCore",
            targets: ["MacRecorderCore"]
        ),
        .executable(
            name: "meeting-recorder-cli",
            targets: ["meeting-recorder-cli"]
        ),
        .executable(
            name: "meeting-speech-transcribe",
            targets: ["meeting-speech-transcribe"]
        ),
        .executable(
            name: "MeetingRecorderMac",
            targets: ["MeetingRecorderMac"]
        )
    ],
    dependencies: [
        .package(path: "../SonleafApple")
    ],
    targets: [
        .target(
            name: "MacRecorderCore",
            dependencies: [
                .product(name: "MeetingRecorderCore", package: "SonleafApple"),
                .product(name: "MeetingRecorderKit", package: "SonleafApple")
            ],
            path: "Sources/Core",
            linkerSettings: [
                .linkedFramework("AVFoundation"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreImage"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("ImageIO"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("Speech"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("AppKit")
            ]
        ),
        .executableTarget(
            name: "meeting-recorder-cli",
            dependencies: ["MacRecorderCore"],
            path: "Sources/CLI"
        ),
        .executableTarget(
            name: "meeting-speech-transcribe",
            dependencies: ["MacRecorderCore"],
            path: "Sources/SpeechTranscriber",
            linkerSettings: [
                .linkedFramework("AVFoundation"),
                .linkedFramework("Speech")
            ]
        ),
        .executableTarget(
            name: "MeetingRecorderMac",
            dependencies: [
                "MacRecorderCore",
                .product(name: "MeetingRecorderCore", package: "SonleafApple"),
                .product(name: "MeetingRecorderKit", package: "SonleafApple")
            ],
            path: "Sources/App",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreImage"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("Speech"),
                .linkedFramework("ServiceManagement")
            ]
        ),
        .testTarget(
            name: "MacRecorderCoreTests",
            dependencies: [
                "MeetingRecorderMac",
                "MacRecorderCore",
                .product(name: "MeetingRecorderCore", package: "SonleafApple"),
                .product(name: "MeetingRecorderKit", package: "SonleafApple")
            ],
            path: "Tests"
        )
    ],
    swiftLanguageModes: [.v5]
)
