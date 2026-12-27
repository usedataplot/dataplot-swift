// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "DataPlot",
  platforms: [.iOS(.v15), .macOS(.v12), .tvOS(.v15), .watchOS(.v8), .visionOS(.v1)],
  products: [.library(name: "DataPlot", targets: ["DataPlot"])],
  targets: [
    .target(name: "DataPlot", resources: [.copy("PrivacyInfo.xcprivacy")]),
    .testTarget(name: "DataPlotTests", dependencies: ["DataPlot"], exclude: ["Protocol"]),
  ]
)
