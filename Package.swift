// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "AtoBar",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .library(name: "SMCKit", targets: ["SMCKit"]),
        .library(name: "SettingsKit", targets: ["SettingsKit"]),
        .library(name: "AtoCore", targets: ["AtoCore"]),
        .library(name: "TimeWeatherKit", targets: ["TimeWeatherKit"]),
        .library(name: "RulesKit", targets: ["RulesKit"]),
        .library(name: "MenubarKit", targets: ["MenubarKit"]),
        .library(name: "MenuUI", targets: ["MenuUI"]),
        .library(name: "AtoDemo", targets: ["AtoDemo"]),
        .executable(name: "AtoBar", targets: ["AtoBar"]),
        .executable(name: "atobar-fanctl", targets: ["AtoFanControl"])
    ],
    targets: [
        .target(
            name: "SMCKit",
            dependencies: []
        ),
        .target(
            name: "SettingsKit",
            dependencies: []
        ),
        .target(
            name: "AtoCore",
            dependencies: ["SMCKit", "SettingsKit"],
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .target(
            name: "TimeWeatherKit",
            dependencies: ["SettingsKit"]
        ),
        .target(
            name: "RulesKit",
            dependencies: ["SMCKit", "AtoCore", "TimeWeatherKit", "SettingsKit"]
        ),
        .target(
            name: "MenubarKit",
            dependencies: ["AtoCore", "TimeWeatherKit", "SettingsKit"]
        ),
        .target(
            name: "MenuUI",
            dependencies: ["AtoCore", "TimeWeatherKit", "RulesKit", "MenubarKit", "SettingsKit"]
        ),
        .target(
            name: "AtoDemo",
            dependencies: ["AtoCore", "SettingsKit", "TimeWeatherKit", "RulesKit"]
        ),
        .executableTarget(
            name: "AtoBar",
            dependencies: ["MenuUI", "MenubarKit", "RulesKit", "TimeWeatherKit", "AtoCore", "SettingsKit"]
        ),
        .executableTarget(
            name: "AtoBarPreview",
            dependencies: ["MenuUI", "MenubarKit", "AtoCore", "SettingsKit", "TimeWeatherKit", "RulesKit", "AtoDemo"]
        ),
        .target(
            name: "AtoFanControlKit",
            dependencies: ["SMCKit"]
        ),
        .executableTarget(
            name: "AtoFanControl",
            dependencies: ["AtoFanControlKit", "SMCKit"]
        ),
        .executableTarget(
            name: "BatterySessionTestHost",
            dependencies: ["AtoFanControlKit", "SMCKit"],
            path: "Tests/BatterySessionTestHost"
        ),
        .testTarget(
            name: "AtoCoreTests",
            dependencies: ["SMCKit", "AtoFanControlKit", "BatterySessionTestHost", "AtoCore", "TimeWeatherKit", "RulesKit", "SettingsKit", "MenubarKit", "MenuUI", "AtoDemo", "AtoBarPreview"],
            resources: [.copy("Fixtures")]
        )
    ]
)
