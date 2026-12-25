// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "TalkMateStorage", platforms: [.iOS(.v26), .macOS(.v15)],
    products: [.library(name: "TalkMateStorage", targets: ["TalkMateStorage"])],
    dependencies: [.package(path: "../TalkMateCore")],
    targets: [
        .systemLibrary(name: "CSQLite"),
        .target(name: "TalkMateStorage", dependencies: ["TalkMateCore", "CSQLite"]),
        .testTarget(name: "TalkMateStorageTests", dependencies: ["TalkMateStorage", "TalkMateCore"])
    ]
)
