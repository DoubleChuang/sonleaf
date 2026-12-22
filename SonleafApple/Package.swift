// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MeetingRecorderCore",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
        .watchOS(.v10)
    ],
    products: [
        .library(
            name: "MeetingRecorderCore",
            targets: ["MeetingRecorderCore"]
        ),
        .library(
            name: "MeetingRecorderKit",
            targets: ["MeetingRecorderKit"]
        )
    ],
    targets: [
        .target(
            name: "MeetingRecorderCore",
            path: "Sources/MeetingRecorderCore"
        ),
        .target(
            name: "MeetingRecorderKit",
            dependencies: ["MeetingRecorderCore"],
            path: "Sources/MeetingRecorderKit"
        ),
        .testTarget(
            name: "MeetingRecorderCoreTests",
            dependencies: ["MeetingRecorderCore"],
            path: "Tests/MeetingRecorderCoreTests"
        ),
        .testTarget(
            name: "MeetingRecorderKitTests",
            dependencies: ["MeetingRecorderKit"],
            path: "Tests/MeetingRecorderKitTests"
        )
    ]
)
