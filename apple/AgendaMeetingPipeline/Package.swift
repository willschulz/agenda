// swift-tools-version:6.1
import PackageDescription

// The on-device audio pipeline behind iPhone meeting transcripts:
// Apple's speech recognizer for words and FluidAudio's offline
// (pyannote + WeSpeaker + VBx) diarizer for "who spoke when".
//
// The iOS app, the `meeting-harness` tool and `agenda-meeting-helper` link
// this package. Agenda for Mac links only AgendaMeetingCore and runs the
// helper (bundled in Contents/Resources/bin) to transcribe its recordings,
// so the app itself never pulls in FluidAudio.
let package = Package(
    name: "AgendaMeetingPipeline",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
    ],
    products: [
        .library(name: "AgendaMeetingPipeline", targets: ["AgendaMeetingPipeline"]),
        .executable(name: "meeting-harness", targets: ["meeting-harness"]),
        .executable(name: "agenda-meeting-helper", targets: ["agenda-meeting-helper"]),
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
        .executableTarget(
            name: "agenda-meeting-helper",
            dependencies: ["AgendaMeetingPipeline", "AgendaMeetingCore"]
        ),
        .testTarget(
            name: "AgendaMeetingPipelineTests",
            dependencies: ["AgendaMeetingPipeline", "AgendaMeetingCore"]
        ),
    ],
    swiftLanguageModes: [.v5]
)
