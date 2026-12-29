// swift-tools-version: 6.0
import PackageDescription

// One package, no third-party dependencies. Each target is a boundary that matters:
//
//   WindletCore         decisions only: no I/O, no clocks, no global state
//   WindletHardware     SMC codec, fan adapter and the read-only IOKit transport
//   WindletService      the control service: ownership, sessions, handoff, status
//   WindletXPC          authenticated transport between the app, the CLI and the service
//   WindletPrivileged   the IOKit write transport; linked into windletd and nothing else
//   WindletSimulation   a simulated Mac that speaks the same 80-byte SMC messages
//   WindletClient       what the app and the CLI share: monitoring, connecting, diagnostics
//
// Scripts/check-package.sh fails if the app or the CLI ever links WindletPrivileged.
let package = Package(
    name: "Windlet",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "windlet", targets: ["windlet"]),
        .executable(name: "WindletApp", targets: ["WindletApp"]),
        .executable(name: "windletd", targets: ["windletd"]),
    ],
    targets: [
        .target(name: "WindletCore"),
        .target(name: "WindletHardware", dependencies: ["WindletCore"]),
        .target(name: "WindletService", dependencies: ["WindletCore"]),
        .target(name: "WindletXPC", dependencies: ["WindletCore", "WindletService"]),
        .target(name: "WindletPrivileged", dependencies: ["WindletCore", "WindletHardware", "WindletService", "WindletXPC"]),
        .target(name: "WindletSimulation", dependencies: ["WindletCore", "WindletHardware", "WindletService"]),
        .target(name: "WindletClient", dependencies: ["WindletCore", "WindletHardware", "WindletService", "WindletXPC"]),
        .target(
            name: "WindletCommandLine",
            dependencies: ["WindletCore", "WindletService", "WindletXPC", "WindletClient", "WindletSimulation"]
        ),
        .target(
            name: "WindletInterface",
            dependencies: ["WindletCore", "WindletService", "WindletXPC", "WindletClient", "WindletSimulation"]
        ),

        .executableTarget(name: "windlet", dependencies: ["WindletCommandLine", "WindletHardware"]),
        .executableTarget(name: "WindletApp", dependencies: ["WindletInterface"]),
        .executableTarget(name: "windletd", dependencies: ["WindletPrivileged"]),

        // C declarations the Swift code has to agree with. Compiled only for tests.
        .target(name: "CReference", path: "Tests/CReference"),
        .testTarget(name: "WindletCoreTests", dependencies: ["WindletCore"]),
        .testTarget(
            name: "WindletHardwareTests",
            dependencies: ["WindletCore", "WindletHardware", "WindletSimulation", "CReference"]
        ),
        .testTarget(
            name: "WindletServiceTests",
            dependencies: ["WindletCore", "WindletHardware", "WindletService", "WindletSimulation"]
        ),
        .testTarget(
            name: "WindletPrivilegedTests",
            dependencies: ["WindletCore", "WindletService", "WindletXPC", "WindletPrivileged", "CReference"]
        ),
        .testTarget(name: "WindletXPCTests", dependencies: ["WindletCore", "WindletService", "WindletXPC", "WindletSimulation"]),
        .testTarget(
            name: "WindletCommandLineTests",
            dependencies: ["WindletCommandLine", "WindletClient", "WindletCore", "WindletService", "WindletXPC", "WindletSimulation"]
        ),
        .testTarget(
            name: "WindletInterfaceTests",
            dependencies: ["WindletInterface", "WindletCore", "WindletService", "WindletSimulation"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
