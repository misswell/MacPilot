// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MacPilot",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "MacPilot", targets: ["MacPilot"]),
        .executable(name: "MacPilotUpdater", targets: ["MacPilotUpdater"]),
        .executable(name: "MacPilotPowerHelper", targets: ["MacPilotPowerHelper"]),
        .library(name: "MacPilotPowerIPC", targets: ["MacPilotPowerIPC"]),
        .library(name: "MacPilotDisplayControlCore", targets: ["MacPilotDisplayControlCore"]),
        .executable(name: "MacPilotDisplayRecovery", targets: ["MacPilotDisplayRecovery"]),
        // Dock Groups：每个分组对应一个由 MacPilot 生成的 Helper App，
        // 复用同一个 binary，只靠 Bundle ID / 图标 / 名称区分。
        .executable(name: "MacPilotDockHelper", targets: ["MacPilotDockHelper"]),
        .library(name: "MacPilotOcclusionPatch", type: .dynamic, targets: ["MacPilotOcclusionPatch"])
    ],
    dependencies: [
        .package(path: "Packages/MacPilotDualLink"),
        // Shared wire protocol between the macOS app and the iOS remote app.
        .package(path: "Packages/MacPilotRemoteProtocol")
    ],
    targets: [
        // Dock Groups 的共享核心：主程序写配置、Helper 读配置、测试校验完整性，
        // 三方共用同一份模型，避免任何一方私自触碰第三方 App。
        .target(
            name: "MacPilotDockGroupsCore",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("Security"),
                .linkedFramework("CryptoKit"),
            ]
        ),
        // Local Ports is intentionally a plain Foundation/Darwin core.  It
        // contains the scanner and safety checks, but no SwiftUI or app-model
        // dependency, so a future CLI can reuse the same identity boundary.
        .target(name: "MacPilotLocalPortsCore"),
        .executableTarget(
            name: "MacPilot",
            dependencies: [
                "MacPilotDisplayControlCore",
                "MacPilotDisplayBridge",
                "MacPilotRightClickKit",
                "MacPilotPowerIPC",
                "MacPilotDockGroupsCore",
                "MacPilotLocalPortsCore",
                .product(name: "MacPilotDualLink", package: "MacPilotDualLink"),
                // The Version Manager shares the update success-token format
                // with MacPilotUpdater, so the record type comes from here.
                "MacPilotUpdaterSupport",
                .product(name: "MacPilotRemoteProtocol", package: "MacPilotRemoteProtocol"),
                .product(name: "MacPilotRemoteTransport", package: "MacPilotRemoteProtocol")
            ]
        ),
        // Minimal standalone recovery helper. Copied next to the downgrade
        // snapshots before a version switch; it can restore the previous app
        // bundle and its configuration even when the installed target predates
        // the Version Manager.
        .executableTarget(
            name: "MacPilotRecovery",
            dependencies: ["MacPilotUpdaterSupport", "MacPilotRightClickKit"],
            linkerSettings: [.linkedFramework("AppKit")]
        ),
        .target(
            name: "MacPilotDisplayControlCore",
            dependencies: ["MacPilotDisplayBridge"],
            linkerSettings: [.linkedFramework("CoreGraphics")]
        ),
        .target(
            name: "MacPilotDisplayBridge",
            path: "Sources/MacPilotDisplayBridge",
            publicHeadersPath: "include",
            cSettings: [.unsafeFlags(["-fobjc-arc"])],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("CoreGraphics")
            ]
        ),
        .executableTarget(
            name: "MacPilotDisplayRecovery",
            dependencies: ["MacPilotDisplayControlCore"],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Carbon"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("Security"),
                .linkedFramework("ServiceManagement")
            ]
        ),
        // Dock Groups 的 Helper：每个分组一个 App，复用同一个 binary。
        .executableTarget(
            name: "MacPilotDockHelper",
            dependencies: ["MacPilotDockGroupsCore"]
        ),
        // Wire protocol shared by the app and its privileged power helper.
        // Contains only types and pure logic, never privileged operations.
        .target(name: "MacPilotPowerIPC"),
        // Root LaunchDaemon providing the `pmset disablesleep` capability.
        .executableTarget(
            name: "MacPilotPowerHelper",
            dependencies: ["MacPilotPowerIPC"],
            linkerSettings: [.linkedFramework("Security")]
        ),
        .executableTarget(
            name: "MacPilotUpdater",
            dependencies: ["MacPilotUpdaterSupport"]
        ),
        .target(name: "MacPilotUpdaterSupport"),
        .target(
            name: "MacPilotRightClickKit",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("FinderSync"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("CryptoKit"),
            ]
        ),
        // FinderSync appex executable. The `_NSExtensionMain` entry point
        // replaces the usual `main`; Scripts/build-findersync.sh assembles the
        // resulting binary into the .appex bundle. SwiftUI is linked explicitly
        // so SwiftUICore reaches the linker through SwiftUI's re-export instead
        // of an autolink entry, which SwiftUICore's allowed-clients would reject.
        .executableTarget(
            name: "MacPilotFinderSync",
            dependencies: ["MacPilotRightClickKit"],
            linkerSettings: [
                .linkedFramework("SwiftUI"),
                .unsafeFlags(["-Xlinker", "-e", "-Xlinker", "_NSExtensionMain"])
            ]
        ),
        .target(
            name: "MacPilotOcclusionPatch",
            linkerSettings: [.linkedFramework("AppKit")]
        ),
        .testTarget(
            name: "MacPilotTests",
            dependencies: [
                "MacPilot",
                "MacPilotDisplayControlCore",
                "MacPilotPowerIPC",
                "MacPilotDockGroupsCore",
                "MacPilotUpdaterSupport",
                .product(name: "MacPilotRemoteProtocol", package: "MacPilotRemoteProtocol")
            ]
        ),
        .testTarget(
            name: "MacPilotDisplayControlCoreTests",
            dependencies: ["MacPilotDisplayControlCore"]
        ),
        .testTarget(
            name: "MacPilotLocalPortsCoreTests",
            dependencies: ["MacPilotLocalPortsCore"]
        ),
        .testTarget(
            name: "MacPilotRightClickKitTests",
            dependencies: ["MacPilotRightClickKit"]
        ),
        .testTarget(
            name: "MacPilotFinderSyncTests",
            dependencies: [
                "MacPilotFinderSync",
                "MacPilotRightClickKit"
            ]
        ),
        .testTarget(
            name: "MacPilotUpdaterSupportTests",
            dependencies: ["MacPilotUpdaterSupport"]
        )
    ]
)
