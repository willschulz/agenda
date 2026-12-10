import AgendaMeetingCore
import FluidAudio
import Foundation

/// "Who spoke when", on device, with FluidAudio's offline pipeline
/// (pyannote segmentation, WeSpeaker embeddings, VBx clustering).
///
/// The Core ML models (a few tens of MB) download once from Hugging Face
/// (`FluidInference/speaker-diarization-coreml`) on first use and stay in
/// Application Support. No audio ever leaves the device: the download is
/// the only network request, and it carries none of the user's data.
public actor MeetingDiarizer {
    public static let engineName = "FluidAudio offline diarizer (pyannote + WeSpeaker + VBx)"

    private var manager: OfflineDiarizerManager?
    private var managerSpeakerCount: Int?
    private let modelsDirectory: URL?

    public init(modelsDirectory: URL? = nil) {
        self.modelsDirectory = modelsDirectory
    }

    /// True once the models are on disk (so no download is needed).
    public nonisolated static func modelsLookInstalled(in directory: URL? = nil) -> Bool {
        let base = directory ?? OfflineDiarizerModels.defaultModelsDirectory()
        guard let enumerator = FileManager.default.enumerator(
            at: base,
            includingPropertiesForKeys: nil
        ) else { return false }
        var found = 0
        for case let url as URL in enumerator where url.pathExtension == "mlmodelc" {
            found += 1
            if found >= 3 { return true }
        }
        return false
    }

    /// Downloads (first time) and loads the models.
    public func prepare() async throws {
        _ = try await managerFor(expectedSpeakers: nil)
    }

    private func managerFor(expectedSpeakers: Int?) async throws -> OfflineDiarizerManager {
        if let manager, managerSpeakerCount == expectedSpeakers {
            return manager
        }
        var config = OfflineDiarizerConfig()
        if let expectedSpeakers, expectedSpeakers > 0 {
            config.clustering.numSpeakers = expectedSpeakers
        }
        let manager = OfflineDiarizerManager(config: config)
        do {
            try await manager.prepareModels(directory: modelsDirectory)
        } catch {
            throw MeetingPipelineError.diarizerUnavailable(
                "the speaker models couldn't be downloaded or loaded (\(error.localizedDescription)). "
                    + "They download once, so try again with a network connection."
            )
        }
        self.manager = manager
        self.managerSpeakerCount = expectedSpeakers
        return manager
    }

    /// Diarizes a recorded file.
    ///
    /// - Parameter expectedSpeakers: the number of people, when known (2 for
    ///   a one-on-one). `nil` lets the clustering decide.
    public func diarize(
        fileURL: URL,
        expectedSpeakers: Int?,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> MeetingDiarization {
        let manager = try await managerFor(expectedSpeakers: expectedSpeakers)
        let result: DiarizationResult
        do {
            result = try await manager.process(fileURL) { done, total in
                if total > 0 { progress?(Double(done) / Double(total)) }
            }
        } catch {
            throw MeetingPipelineError.diarizerUnavailable(error.localizedDescription)
        }
        let segments = result.segments.map {
            MeetingSpeakerSegment(
                speakerKey: $0.speakerId,
                start: Double($0.startTimeSeconds),
                end: Double($0.endTimeSeconds)
            )
        }
        var embeddings = result.speakerDatabase ?? [:]
        if embeddings.isEmpty {
            embeddings = Self.meanEmbeddings(result.segments)
        }
        var engine = Self.engineName
        if let expectedSpeakers { engine += ", \(expectedSpeakers) speakers requested" }
        return MeetingDiarization(
            segments: segments,
            clusterEmbeddings: embeddings,
            engine: engine
        )
    }

    /// A voice embedding for a clip of one person talking (enrolment).
    ///
    /// Returns the embedding of the clip's dominant speaker and how many
    /// seconds of their speech it rests on.
    public func voiceEmbedding(fileURL: URL) async throws -> (embedding: [Float], speechSeconds: Double) {
        let diarization = try await diarize(fileURL: fileURL, expectedSpeakers: nil)
        let seconds = diarization.speakingSeconds
        guard
            let dominant = seconds.max(by: { $0.value < $1.value }),
            let embedding = diarization.clusterEmbeddings[dominant.key],
            dominant.value >= 4
        else {
            throw MeetingPipelineError.diarizerUnavailable(
                "not enough clear speech in the sample. Record again somewhere quiet, speaking normally for the whole passage."
            )
        }
        return (MeetingVectorMath.normalized(embedding), dominant.value)
    }

    /// Re-splits a two-person meeting using the owner's voice profile.
    ///
    /// Clustering alone can merge two people whose voices the embedding
    /// model finds similar. With a profile there's an anchor: embed short
    /// windows of speech, then run a two-means split in which one centre
    /// stays tied to the owner's profile. Returns nil when almost all
    /// speech matches the owner (likely a monologue).
    public func refineTwoSpeakers(
        fileURL: URL,
        diarization: MeetingDiarization,
        ownerProfile: MeetingVoiceProfile,
        windowSeconds: Double = 1.5,
        hopSeconds: Double = 0.75
    ) async throws -> MeetingDiarization? {
        let manager = try await managerFor(expectedSpeakers: managerSpeakerCount)
        let regions = Self.speechRegions(diarization.segments)
        var spans: [Range<TimeInterval>] = []
        for region in regions where region.upperBound - region.lowerBound >= 0.5 {
            let length = region.upperBound - region.lowerBound
            if length <= windowSeconds {
                spans.append(region)
                continue
            }
            var start = region.lowerBound
            while start < region.upperBound - 0.5 {
                spans.append(start..<min(start + windowSeconds, region.upperBound))
                start += hopSeconds
            }
        }
        guard spans.count >= 4 else { return nil }
        let factory = AudioSourceFactory()
        let (source, _) = try factory.makeDiskBackedSource(from: fileURL, targetSampleRate: 16_000)
        defer { source.cleanup() }
        let raw = try await manager.embedSpans(audioSource: source, spans: spans)
        let vectors = raw.map(MeetingVectorMath.normalized)
        let profile = MeetingVectorMath.normalized(ownerProfile.embedding)
        guard vectors.first?.count == profile.count else { return nil }

        let labels = Self.anchoredTwoMeans(vectors: vectors, anchor: profile)
        let otherShare = Double(labels.filter { !$0 }.count) / Double(labels.count)
        guard otherShare >= 0.05 else { return nil }
        let smoothed = Self.medianSmooth(labels, spans: spans)

        // Window centres decide; a boundary falls midway between centres.
        var segments: [MeetingSpeakerSegment] = []
        for region in regions {
            let inside = spans.indices.filter {
                spans[$0].lowerBound >= region.lowerBound - 0.001
                    && spans[$0].upperBound <= region.upperBound + 0.001
            }
            guard !inside.isEmpty else { continue }
            var segmentStart = region.lowerBound
            var current = smoothed[inside[0]]
            for (position, index) in inside.enumerated().dropFirst() where smoothed[index] != current {
                let previous = inside[position - 1]
                let boundary = (Self.center(spans[previous]) + Self.center(spans[index])) / 2
                segments.append(MeetingSpeakerSegment(
                    speakerKey: current ? "OWNER" : "OTHER", start: segmentStart, end: boundary
                ))
                segmentStart = boundary
                current = smoothed[index]
            }
            segments.append(MeetingSpeakerSegment(
                speakerKey: current ? "OWNER" : "OTHER", start: segmentStart, end: region.upperBound
            ))
        }
        var centroids: [String: [Float]] = [:]
        for key in ["OWNER", "OTHER"] {
            let members = vectors.indices.filter { smoothed[$0] == (key == "OWNER") }.map { vectors[$0] }
            if let mean = Self.mean(members) { centroids[key] = mean }
        }
        return MeetingDiarization(
            segments: segments,
            clusterEmbeddings: centroids,
            engine: diarization.engine + ", refined for two speakers with the voice profile"
        )
    }

    /// Re-checks short turns by their own voice (`MeetingSentenceRecheck`):
    /// embeds each sentence-sized unit of the transcript and moves the ones
    /// that clearly sound like another speaker. Returns the diarization with
    /// those units' time given to their new speaker, and how many moved.
    public func recheckSentences(
        fileURL: URL,
        words: [MeetingWord],
        diarization: MeetingDiarization,
        options: MeetingSentenceRecheck.Options = .standard
    ) async throws -> (diarization: MeetingDiarization, moved: Int) {
        let ordered = words.sorted { $0.start < $1.start }
        let speakers = MeetingAligner.wordSpeakers(words: ordered, segments: diarization.segments)
        let units = MeetingSentenceRecheck.units(words: ordered, speakers: speakers, options: options)
        let embeddable = units.indices.filter { units[$0].duration >= options.minUnitSeconds }
        guard Set(units.map(\.speakerKey)).count >= 2, embeddable.count >= 4 else {
            return (diarization, 0)
        }
        let manager = try await managerFor(expectedSpeakers: managerSpeakerCount)
        let factory = AudioSourceFactory()
        let (source, _) = try factory.makeDiskBackedSource(from: fileURL, targetSampleRate: 16_000)
        defer { source.cleanup() }
        let raw = try await manager.embedSpans(
            audioSource: source,
            spans: embeddable.map { units[$0].start..<units[$0].end }
        )
        guard raw.count == embeddable.count else { return (diarization, 0) }
        var embeddings = [[Float]?](repeating: nil, count: units.count)
        for (position, index) in embeddable.enumerated() { embeddings[index] = raw[position] }
        let keys = MeetingSentenceRecheck.decide(units: units, embeddings: embeddings, options: options)
        let moved = zip(units, keys).filter { $0.speakerKey != $1 }.count
        guard moved > 0 else { return (diarization, 0) }
        var result = diarization
        result.segments = MeetingSentenceRecheck.repaint(segments: diarization.segments, units: units, keys: keys)
        result.engine += ", short turns re-checked by voice"
        return (result, moved)
    }

    /// Whether clustering failed to separate a two-person meeting: one
    /// voice has under 12% of the talk, or the two centroids are close.
    public nonisolated static func needsTwoSpeakerRefinement(_ diarization: MeetingDiarization) -> Bool {
        let seconds = diarization.speakingSeconds.sorted { $0.value > $1.value }
        let total = seconds.reduce(0) { $0 + $1.value }
        guard seconds.count >= 2, total > 0 else { return true }
        if seconds[1].value / total < 0.12 { return true }
        if let a = diarization.clusterEmbeddings[seconds[0].key],
           let b = diarization.clusterEmbeddings[seconds[1].key],
           let similarity = MeetingVectorMath.cosine(a, b),
           similarity > 0.6 {
            return true
        }
        return false
    }

    /// true = owner. The owner centre is pulled halfway back to the profile
    /// on every step so it can't drift onto the other voice.
    static func anchoredTwoMeans(vectors: [[Float]], anchor: [Float], iterations: Int = 12) -> [Bool] {
        let scores = vectors.map { MeetingVectorMath.cosine($0, anchor) ?? 0 }
        let order = scores.indices.sorted { scores[$0] < scores[$1] }
        let seedCount = max(1, order.count / 4)
        var other = mean(order.prefix(seedCount).map { vectors[$0] }) ?? anchor
        var owner = anchor
        var labels = [Bool](repeating: true, count: vectors.count)
        for _ in 0..<iterations {
            var changed = false
            for index in vectors.indices {
                let isOwner = (MeetingVectorMath.cosine(vectors[index], owner) ?? 0)
                    >= (MeetingVectorMath.cosine(vectors[index], other) ?? 0)
                if labels[index] != isOwner { changed = true }
                labels[index] = isOwner
            }
            let ownerMembers = vectors.indices.filter { labels[$0] }.map { vectors[$0] }
            let otherMembers = vectors.indices.filter { !labels[$0] }.map { vectors[$0] }
            if let m = mean(ownerMembers) {
                owner = MeetingVectorMath.normalized(zip(m, anchor).map { ($0 + $1) / 2 })
            }
            if let m = mean(otherMembers) { other = m }
            if !changed { break }
        }
        return labels
    }

    /// Majority vote over each window and its neighbours (within 2 s) so a
    /// single odd window doesn't flip the speaker.
    static func medianSmooth(_ labels: [Bool], spans: [Range<TimeInterval>]) -> [Bool] {
        labels.indices.map { index in
            let c = center(spans[index])
            var votes = 0
            var total = 0
            var j = max(0, index - 2)
            while j <= min(labels.count - 1, index + 2) {
                if abs(center(spans[j]) - c) <= 2.0 {
                    total += 1
                    if labels[j] { votes += 1 }
                }
                j += 1
            }
            return votes * 2 == total ? labels[index] : votes * 2 > total
        }
    }

    static func center(_ span: Range<TimeInterval>) -> Double {
        (span.lowerBound + span.upperBound) / 2
    }

    static func mean(_ vectors: [[Float]]) -> [Float]? {
        guard let first = vectors.first else { return nil }
        var sum = [Float](repeating: 0, count: first.count)
        for vector in vectors where vector.count == sum.count {
            for i in sum.indices { sum[i] += vector[i] }
        }
        return MeetingVectorMath.normalized(sum)
    }

    /// Union of segments, with gaps under 0.3 s bridged.
    static func speechRegions(_ segments: [MeetingSpeakerSegment]) -> [Range<TimeInterval>] {
        var regions: [Range<TimeInterval>] = []
        for segment in segments.sorted(by: { $0.start < $1.start }) where segment.end > segment.start {
            if let last = regions.last, segment.start <= last.upperBound + 0.3 {
                regions[regions.count - 1] = last.lowerBound..<max(last.upperBound, segment.end)
            } else {
                regions.append(segment.start..<segment.end)
            }
        }
        return regions
    }

    static func meanEmbeddings(_ segments: [TimedSpeakerSegment]) -> [String: [Float]] {
        var sums: [String: [Float]] = [:]
        for segment in segments where !segment.embedding.isEmpty {
            let weight = max(0.1, segment.durationSeconds)
            var sum = sums[segment.speakerId] ?? [Float](repeating: 0, count: segment.embedding.count)
            guard sum.count == segment.embedding.count else { continue }
            for index in sum.indices {
                sum[index] += segment.embedding[index] * weight
            }
            sums[segment.speakerId] = sum
        }
        return sums.mapValues(MeetingVectorMath.normalized)
    }
}
