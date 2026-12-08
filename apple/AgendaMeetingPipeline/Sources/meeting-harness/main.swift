import AgendaMeetingCore
import AgendaMeetingPipeline
import Foundation

// Runs the iPhone meeting pipeline on a Mac, for testing and tuning:
//
//   swift run meeting-harness <audio> [--enroll <clip>] [--speakers N]
//       [--owner NAME] [--attendee NAME]... [--json out.json] [--md out.md]
//       [--truth truth.json]
//
// --truth takes [{"speaker": "A", "start": 0.0, "end": 4.2}, ...] and the
// owner's truth label via --owner-truth A; the harness then reports the
// share of recognized words given to the right speaker.

struct Arguments {
    var audio: URL?
    var enroll: URL?
    var speakers: Int?
    var owner = "Me"
    var attendees: [String] = []
    var jsonOut: URL?
    var mdOut: URL?
    var truth: URL?
    var ownerTruth: String?
    var dumpWords = false
    var refine = TwoSpeakerRefinement.auto
    var legacy = false
}

func parseArguments() -> Arguments {
    var args = Arguments()
    var iterator = CommandLine.arguments.dropFirst().makeIterator()
    while let arg = iterator.next() {
        switch arg {
        case "--enroll": args.enroll = iterator.next().map { URL(fileURLWithPath: $0) }
        case "--speakers": args.speakers = iterator.next().flatMap { Int($0) }
        case "--owner": args.owner = iterator.next() ?? "Me"
        case "--attendee": if let name = iterator.next() { args.attendees.append(name) }
        case "--json": args.jsonOut = iterator.next().map { URL(fileURLWithPath: $0) }
        case "--md": args.mdOut = iterator.next().map { URL(fileURLWithPath: $0) }
        case "--truth": args.truth = iterator.next().map { URL(fileURLWithPath: $0) }
        case "--owner-truth": args.ownerTruth = iterator.next()
        case "--words": args.dumpWords = true
        case "--legacy": args.legacy = true
        case "--refine": args.refine = iterator.next().flatMap(TwoSpeakerRefinement.init(rawValue:)) ?? .auto
        default: args.audio = URL(fileURLWithPath: arg)
        }
    }
    return args
}

struct TruthSegment: Codable {
    var speaker: String
    var start: Double
    var end: Double
}

func log(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

let args = parseArguments()
guard let audio = args.audio else {
    log("usage: meeting-harness <audio> [--enroll clip] [--speakers N] [--owner NAME] [--attendee NAME]")
    exit(2)
}

let diarizer = MeetingDiarizer()
let processor = MeetingProcessor(diarizer: diarizer)
var profile: MeetingVoiceProfile?
let clock = ContinuousClock()

if let enroll = args.enroll {
    let start = clock.now
    let sample = try await diarizer.voiceEmbedding(fileURL: enroll)
    profile = MeetingVoiceProfile(
        name: args.owner,
        embedding: sample.embedding,
        speechSeconds: sample.speechSeconds,
        engine: MeetingDiarizer.engineName
    )
    log("enrolled \(args.owner): \(String(format: "%.1f", sample.speechSeconds)) s of speech in \(clock.now - start)")
}

var request = MeetingProcessingRequest(
    meetingID: UUID().uuidString,
    audioURL: audio,
    title: audio.deletingPathExtension().lastPathComponent,
    startedAt: Date(),
    durationSeconds: 0,
    attendees: args.attendees,
    expectedSpeakers: args.speakers,
    ownerLabel: args.owner,
    ownerProfile: profile,
    twoSpeakerRefinement: args.refine
)
request.forceLegacyRecognizer = args.legacy

var start = clock.now
var artifacts = try await processor.transcribe(request) { stage, fraction in
    if fraction == 0 { log("… \(stage.rawValue)") }
}
log("transcribed \(artifacts.words.count) words in \(clock.now - start) with \(artifacts.transcriptionEngine)")
start = clock.now
artifacts = await processor.separateSpeakers(request, artifacts: artifacts)
if let error = artifacts.diarizationError { log("diarization error: \(error)") }
log("engine: \(artifacts.diarization?.engine ?? "-")")
log("diarized \(artifacts.diarization?.segments.count ?? 0) segments, \(artifacts.diarization?.clusterEmbeddings.count ?? 0) clusters in \(clock.now - start)")

if args.dumpWords {
    let segs = artifacts.diarization?.segments ?? []
    for seg in segs.sorted(by: { $0.start < $1.start }) {
        log(String(format: "seg %@ %.2f-%.2f", seg.speakerKey, seg.start, seg.end))
    }
    let assigned = MeetingAligner.assignSpeakers(words: artifacts.words, segments: segs)
    for (word, key) in zip(artifacts.words, assigned) {
        log(String(format: "word %.2f-%.2f %@ %@", word.start, word.end, key, word.text))
    }
}
var finalRequest = request
finalRequest.durationSeconds = artifacts.words.last?.end ?? 0
let transcript = MeetingProcessor.assemble(finalRequest, artifacts: artifacts)
for speaker in transcript.speakers {
    log(String(
        format: "speaker %@ → %@ owner=%@ similarity=%@ talk=%.1fs",
        speaker.key, speaker.label, speaker.isOwner ? "yes" : "no",
        speaker.ownerSimilarity.map { String(format: "%.3f", $0) } ?? "-",
        speaker.speakingSeconds
    ))
}
for warning in transcript.warnings { log("warning: \(warning)") }

let markdown = MeetingMarkdown.render(transcript)
if let mdOut = args.mdOut {
    try markdown.write(to: mdOut, atomically: true, encoding: .utf8)
} else {
    print(markdown)
}
if let jsonOut = args.jsonOut {
    try MeetingCloudRecord.encoder().encode(
        MeetingCloudRecord.Payload(transcript: transcript, markdown: markdown)
    ).write(to: jsonOut)
}

// Word-level speaker accuracy against ground truth, mapping each predicted
// cluster to the truth speaker it overlaps most.
if let truthURL = args.truth {
    let truth = try JSONDecoder().decode([TruthSegment].self, from: Data(contentsOf: truthURL))
    func truthSpeaker(at time: Double) -> String? {
        truth.first { $0.start <= time && time <= $0.end }?.speaker
    }
    let segments = artifacts.diarization?.segments ?? []
    let assigned = MeetingAligner.assignSpeakers(words: artifacts.words, segments: segments)
    var votes: [String: [String: Int]] = [:]
    for (word, cluster) in zip(artifacts.words, assigned) {
        if let t = truthSpeaker(at: (word.start + word.end) / 2) {
            votes[cluster, default: [:]][t, default: 0] += 1
        }
    }
    let mapping = votes.mapValues { $0.max { $0.value < $1.value }!.key }
    var correct = 0
    var total = 0
    for (word, cluster) in zip(artifacts.words, assigned) {
        guard let t = truthSpeaker(at: (word.start + word.end) / 2) else { continue }
        total += 1
        if mapping[cluster] == t { correct += 1 }
    }
    log(String(format: "speaker accuracy (best cluster mapping): %d/%d = %.1f%%", correct, total, total > 0 ? 100.0 * Double(correct) / Double(total) : 0))
    if let ownerTruth = args.ownerTruth {
        let ownerCluster = transcript.speakers.first(where: \.isOwner)?.key
        let ownerMapped = ownerCluster.flatMap { mapping[$0] }
        log("owner identified as cluster \(ownerCluster ?? "none") → truth \(ownerMapped ?? "none"); expected \(ownerTruth): \(ownerMapped == ownerTruth ? "CORRECT" : "WRONG")")
    }
}
