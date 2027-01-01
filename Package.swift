// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Debrief",
    // 14.2 is the floor for CoreAudio process taps (AudioHardwareCreateProcessTap),
    // which SystemAudioRecorder needs to hear Continuity/cellular call audio at all.
    platforms: [.macOS("14.2")],
    products: [
        .executable(name: "DebriefApp", targets: ["DebriefApp"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0"),
        .package(url: "https://github.com/argmaxinc/argmax-oss-swift.git", from: "1.2.0"),
    ],
    targets: [
        .target(name: "Store", dependencies: [.product(name: "GRDB", package: "GRDB.swift")]),
        .target(name: "Transcriber", dependencies: [.product(name: "WhisperKit", package: "argmax-oss-swift")]),
        .target(name: "CoachingEngine", dependencies: ["Store"]),
        .target(name: "CaptureKit", dependencies: []),
        .executableTarget(
            name: "DebriefApp",
            dependencies: ["Store", "Transcriber", "CoachingEngine", "CaptureKit"]
        ),
        // Model/prompt eval harness for the coaching call — see eval/README.md. Never touches
        // the app's database: every case runs against a fresh in-memory AppDatabase.
        .executableTarget(name: "DebriefEval", dependencies: ["Store", "CoachingEngine"]),
        .testTarget(name: "StoreTests", dependencies: ["Store"]),
        .testTarget(name: "TranscriberTests", dependencies: ["Transcriber"]),
        .testTarget(name: "CoachingEngineTests", dependencies: ["CoachingEngine", "Store"]),
        .testTarget(name: "CaptureKitTests", dependencies: ["CaptureKit"]),
        .testTarget(name: "DebriefAppTests", dependencies: ["DebriefApp"]),
        .testTarget(name: "DebriefEvalTests", dependencies: ["DebriefEval", "CoachingEngine", "Store"]),
    ]
)
