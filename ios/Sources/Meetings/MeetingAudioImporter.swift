import AVFoundation
import Foundation

/// Converts any audio file AVFoundation can read (Voice Memos .m4a, .wav,
/// .mp3, .caf, the audio track of a video) into the 16 kHz mono 16-bit WAV
/// the pipeline works on.
enum MeetingAudioImporter {
    static func convert(_ source: URL, to destination: URL) throws -> TimeInterval {
        let input = try AVAudioFile(forReading: source)
        guard let outputFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: 16_000,
            channels: 1,
            interleaved: true
        ) else { throw CocoaError(.fileReadCorruptFile) }
        try? FileManager.default.removeItem(at: destination)
        let output = try AVAudioFile(
            forWriting: destination,
            settings: MeetingRecorder.settings,
            commonFormat: .pcmFormatInt16,
            interleaved: true
        )
        guard let converter = AVAudioConverter(from: input.processingFormat, to: outputFormat) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let inputCapacity: AVAudioFrameCount = 32_768
        guard let inputBuffer = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: inputCapacity)
        else { throw CocoaError(.fileReadCorruptFile) }
        let ratio = 16_000 / input.processingFormat.sampleRate
        let outputCapacity = AVAudioFrameCount(Double(inputCapacity) * ratio) + 1024
        var finished = false
        var written: AVAudioFramePosition = 0
        while !finished {
            guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: outputCapacity) else { break }
            var conversionError: NSError?
            let status = converter.convert(to: outputBuffer, error: &conversionError) { _, inputStatus in
                do {
                    if input.framePosition >= input.length {
                        inputStatus.pointee = .endOfStream
                        return nil
                    }
                    try input.read(into: inputBuffer, frameCount: inputCapacity)
                    if inputBuffer.frameLength == 0 {
                        inputStatus.pointee = .endOfStream
                        return nil
                    }
                    inputStatus.pointee = .haveData
                    return inputBuffer
                } catch {
                    inputStatus.pointee = .endOfStream
                    return nil
                }
            }
            if let conversionError { throw conversionError }
            if outputBuffer.frameLength > 0 {
                try output.write(from: outputBuffer)
                written += AVAudioFramePosition(outputBuffer.frameLength)
            }
            if status == .endOfStream || status == .error { finished = true }
        }
        return Double(written) / 16_000
    }
}

extension MeetingLibrary {
    /// Adds an existing recording as a meeting and queues it.
    func importRecording(
        from source: URL,
        title: String,
        projectStableID: String?,
        moreProjectStableIDs: [String] = [],
        projectName: String?,
        attendees: [String],
        expectedSpeakers: Int?,
        sensitive: Bool = false
    ) throws -> String {
        let (meeting, url) = beginRecording(
            title: title,
            projectStableID: projectStableID,
            moreProjectStableIDs: moreProjectStableIDs,
            projectName: projectName,
            attendees: attendees,
            expectedSpeakers: expectedSpeakers,
            sensitive: sensitive
        )
        let accessed = source.startAccessingSecurityScopedResource()
        defer { if accessed { source.stopAccessingSecurityScopedResource() } }
        do {
            let duration = try MeetingAudioImporter.convert(source, to: url)
            let created = (try? source.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
            updateDraft(meeting.id) { $0.startedAt = created }
            finishRecording(meeting.id, duration: duration, bookmarks: [], notes: "")
            return meeting.id
        } catch {
            delete(meeting.id)
            throw error
        }
    }
}
