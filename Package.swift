// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "UsageBar",
  platforms: [
    .macOS(.v14)
  ],
  products: [
    .library(name: "UsageBarCore", targets: ["UsageBarCore"]),
    .executable(name: "UsageBar", targets: ["UsageBar"]),
  ],
  targets: [
    .target(
      name: "UsageBarCore",
      swiftSettings: [
        .swiftLanguageMode(.v6)
      ]
    ),
    .executableTarget(
      name: "UsageBar",
      dependencies: ["UsageBarCore"],
      swiftSettings: [
        .swiftLanguageMode(.v6)
      ]
    ),
    .executableTarget(
      name: "UsageBarTestRunner",
      dependencies: ["UsageBarCore"],
      path: "Tests/UsageBarTests",
      swiftSettings: [
        .swiftLanguageMode(.v6)
      ]
    ),
  ]
)
