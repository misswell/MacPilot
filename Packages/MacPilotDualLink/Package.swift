// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "MacPilotDualLink",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [.library(name: "MacPilotDualLink", targets: ["MacPilotDualLink"])],
    targets: [
        .target(name: "CDualLinkCurl", linkerSettings: [.linkedLibrary("curl")]),
        .target(name: "MacPilotDualLink", dependencies: [
            .target(name: "CDualLinkCurl", condition: .when(platforms: [.macOS]))
        ]),
        .testTarget(name: "MacPilotDualLinkTests", dependencies: ["MacPilotDualLink"])
    ]
)
