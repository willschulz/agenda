// swift-tools-version:6.0
import PackageDescription

// Pure, dependency-free pieces of meeting transcripts: the document model,
// word-to-speaker alignment, speaker labelling from a voice profile, the
// Markdown rendering, and the CloudKit record codec that carries a meeting
// from iPhone to Mac. The audio pipeline (speech recognition, diarization
// models) lives in AgendaMeetingPipeline so the Mac app never links it.
let package = Package(
    name: "AgendaMeetingCore",
    platforms: [
        .macOS(.v13),
        .iOS(.v17),
    ],
    products: [
        .library(name: "AgendaMeetingCore", targets: ["AgendaMeetingCore"]),
    ],
    targets: [
        .target(name: "AgendaMeetingCore"),
        .testTarget(
            name: "AgendaMeetingCoreTests",
            dependencies: ["AgendaMeetingCore"]
        ),
    ],
    swiftLanguageModes: [.v5]
)
