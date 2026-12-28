// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "Audioflow",
  platforms: [.macOS(.v15)],
  products: [.executable(name: "audioflow", targets: ["Audioflow"])],
  targets: [
    .target(name: "Ring"),
    .executableTarget(name: "Audioflow", dependencies: ["Ring"]),
    .testTarget(name: "AudioflowTests", dependencies: ["Audioflow", "Ring"]),
  ],
  swiftLanguageModes: [.v5]
)
