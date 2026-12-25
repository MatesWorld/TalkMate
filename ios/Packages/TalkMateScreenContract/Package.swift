// swift-tools-version: 6.2
import PackageDescription

// The Swift side of `ios/AppScreens/contract/bridge.ts`: the messages between the screens written
// in React Native and the app. Foundation only, so its tests also run on Linux.
let package = Package(
    name: "TalkMateScreenContract",
    platforms: [.iOS(.v26), .macOS(.v15)],
    products: [.library(name: "TalkMateScreenContract", targets: ["TalkMateScreenContract"])],
    targets: [
        .target(name: "TalkMateScreenContract"),
        .testTarget(name: "TalkMateScreenContractTests", dependencies: ["TalkMateScreenContract"])
    ]
)
