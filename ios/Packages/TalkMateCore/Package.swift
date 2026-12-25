// swift-tools-version: 6.2
import PackageDescription

// `Generated/` holds the shared text rules (core/) built for Swift. `Scripts/build-bridge.sh` makes it.
let package = Package(
    name: "TalkMateCore",
    platforms: [.iOS(.v26), .macOS(.v15)],
    products: [.library(name: "TalkMateCore", targets: ["TalkMateCore"])],
    targets: [
        .binaryTarget(name: "talkmate_bridgeFFI", path: "Generated/talkmate_bridgeFFI.xcframework"),
        // The generated code that lets Rust call Swift back is written for Swift 5's concurrency checks.
        .target(name: "TalkMateBridge", dependencies: ["talkmate_bridgeFFI"], path: "Generated/TalkMateBridge",
                swiftSettings: [.swiftLanguageMode(.v5)]),
        .target(name: "TalkMateCore", dependencies: ["TalkMateBridge"], resources: [.process("Resources")]),
        .testTarget(name: "TalkMateCoreTests", dependencies: ["TalkMateCore"])
    ]
)
