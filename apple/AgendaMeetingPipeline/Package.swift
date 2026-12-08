// swift-tools-version:6.1
import PackageDescription

// The on-device audio pipeline behind iPhone meeting transcripts:
// Apple's speech recognizer for words and FluidAudio's offline
// (pyannote + WeSpeaker + VBx) diarizer for "who spoke when".
//
// Only the iOS app and the `meeting-harness` tool link this package. The
// Mac app needs just AgendaMeetingCore, so it never pulls in FluidAudio.
let package = Package(
    name: "AgendaMeetingPipeline",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
    ],
    products: [
        .library(name: "AgendaMeetingPipeline", targets: ["AgendaMeetingPipeline"]),
        .executable(name: "meeting-harness", targets: ["meeting-harness"]),
    ],
    dependencies: [
        .package(path: "../AgendaMeetingCore"),
        // Diarization only: no text-to-speech and no prebuilt NeMo binary.
        .package(
            url: "https://github.com/FluidInference/FluidAudio.git",
            exact: "0.18.6",
            traits: ["Diarizer"]
        ),
    ],
    targets: [
        .target(
            name: "AgendaMeetingPipeline",
            dependencies: [
                "AgendaMeetingCore",
                .product(name: "FluidAudio", package: "FluidAudio"),
            ]
        ),
        .executableTarget(
            name: "meeting-harness",
            dependencies: ["AgendaMeetingPipeline", "AgendaMeetingCore"]
        ),
    ],
    swiftLanguageModes: [.v5]
)
