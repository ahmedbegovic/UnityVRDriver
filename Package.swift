// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "UnityDriverLibs",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "QuestTransport", targets: ["QuestTransport"]),
        .library(name: "VideoEncoder", targets: ["VideoEncoder"]),
        .library(name: "MetalRenderer", targets: ["MetalRenderer"]),
        .library(name: "TrackingSystem", targets: ["TrackingSystem"]),
        .library(name: "AudioPipeline", targets: ["AudioPipeline"]),
        .library(name: "SessionManager", targets: ["SessionManager"]),
        .library(name: "OpenXRRuntime", type: .dynamic, targets: ["OpenXRRuntime"]),
    ],
    targets: [
        .target(
            name: "CIOKitUSB",
            dependencies: [],
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("CoreFoundation"),
            ]
        ),
        .target(
            name: "QuestTransport",
            dependencies: ["CIOKitUSB"],
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("Network"),
            ]
        ),
        .target(
            name: "VideoEncoder",
            dependencies: ["QuestTransport"],
            linkerSettings: [
                .linkedFramework("VideoToolbox"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
            ]
        ),
        .target(
            name: "MetalRenderer",
            dependencies: ["TrackingSystem"],
            exclude: ["Shaders"],
            linkerSettings: [
                .linkedFramework("Metal"),
                .linkedFramework("MetalKit"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("IOSurface"),
            ]
        ),
        .target(name: "TrackingSystem", dependencies: []),
        .target(
            name: "AudioPipeline",
            dependencies: [],
            linkerSettings: [
                .linkedFramework("AVFoundation"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("CoreMedia"),
            ]
        ),
        .target(name: "SessionManager", dependencies: [
            "QuestTransport", "VideoEncoder", "MetalRenderer",
            "TrackingSystem", "AudioPipeline",
        ]),
        .target(
            name: "OpenXRRuntime",
            dependencies: [
                "TrackingSystem", "MetalRenderer",
                "VideoEncoder", "QuestTransport",
            ],
            exclude: ["openxr_runtime.json"],
            linkerSettings: [
                .linkedFramework("Metal"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreImage"),
            ]
        ),
        .executableTarget(
            name: "UnityDriverApp",
            dependencies: ["SessionManager"],
            path: "App",
            exclude: ["Info.plist", "UnityDriver.entitlements"]
        ),
        .testTarget(name: "SessionManagerTests", dependencies: ["SessionManager"]),
        .testTarget(name: "VideoEncoderTests", dependencies: ["VideoEncoder"]),
        .testTarget(name: "TransportTests", dependencies: ["QuestTransport"]),
        .testTarget(name: "TrackingTests", dependencies: ["TrackingSystem"]),
    ]
)
