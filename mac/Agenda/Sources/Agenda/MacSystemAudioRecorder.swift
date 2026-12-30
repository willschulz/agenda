import AgendaMeetingCore
import AVFoundation
import CoreAudio
import Foundation

/// Whether this Mac can record its own audio output (macOS 14.2 added
/// Core Audio process taps).
enum MacSystemAudio {
    static var isSupported: Bool {
        if #available(macOS 14.2, *) { return true }
        return false
    }

    /// Seconds of recording after which a tap that has delivered nothing
    /// but digital silence is worth a hint. A refused permission looks
    /// exactly like that (macOS has no public way to ask), and so does a
    /// call that hasn't started yet, so the hint covers both.
    static let silenceHintAfter: TimeInterval = 20

    /// Privacy & Security in System Settings, where "Screen & System Audio
    /// Recording" lists Agenda once macOS has asked.
    static let privacySettingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security")!

    /// Shown after a recording whose Mac audio was silent from start to end.
    static let silentAfterStop =
        "This Mac’s audio was silent for the whole recording, so only the microphone will be transcribed. "
        + "If a call was playing, allow Agenda in System Settings → Privacy & Security → "
        + "Screen & System Audio Recording, then record again."
}

/// Records what this Mac plays (the far end of a Zoom, Meet or Teams call,
/// which never reaches the microphone when the user wears headphones) to a
/// 16 kHz mono 16-bit WAV beside the microphone's, on the microphone's
/// timeline: sample n of both files is the same moment.
///
/// It uses a Core Audio process tap on all output except Agenda's own, read
/// through a private aggregate device. That needs the user's "System Audio
/// Recording Only" permission (Privacy & Security → Screen & System Audio
/// Recording), which macOS asks for the first time the device starts, with
/// `NSAudioCaptureUsageDescription` as the explanation; not Screen
/// Recording. There is no public API to check that permission: without it
/// the tap delivers silence, so the recorder keeps the loudest sample it
/// heard (`peak`) for the transcript to say when nothing came through.
///
/// Timing: every buffer carries the host time of its first sample. The
/// frame it should land on is that time minus the moment the microphone
/// started (minus pauses); when the file is more than 50 ms off (startup
/// latency, dropped buffers, drift) it is padded with silence or skips
/// ahead. So the two files stay in step without sharing a device clock.
@available(macOS 14.2, *)
final class MacSystemAudioRecorder: @unchecked Sendable {
    static let sampleRate = 16_000.0
    /// Larger differences between where the file is and where the clock
    /// says it should be are corrected (frames).
    static let tolerance = 800
    /// The microphone's WAV format (`MacMicrophoneRecorder.settings`).
    static let fileSettings: [String: Any] = [
        AVFormatIDKey: Int(kAudioFormatLinearPCM),
        AVSampleRateKey: 16_000,
        AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 16,
        AVLinearPCMIsFloatKey: false,
        AVLinearPCMIsBigEndianKey: false,
    ]

    struct Failure: LocalizedError {
        var message: String
        var status: OSStatus
        var errorDescription: String? { "\(message) (\(status))" }
    }

    private let queue = DispatchQueue(label: "Agenda.SystemAudio", qos: .userInitiated)
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?

    // Used only on `queue` once started.
    private var file: AVAudioFile?
    private var converter: AVAudioConverter?
    private var inputFormat: AVAudioFormat?
    private var outputFormat: AVAudioFormat?
    private var referenceHostTime: UInt64 = 0
    private var pausedTicks: UInt64 = 0
    private var pausedAt: UInt64?
    private var framesWritten = 0
    private var pendingSkip = 0

    private let lock = NSLock()
    private var _peak: Float = 0
    private var _level: Float = 0

    /// Loudest sample so far (0...1). Zero after a whole call almost
    /// always means the permission was refused.
    var peak: Float { lock.withLock { _peak } }

    /// 0...1 for a level meter.
    func level() -> Double {
        let rms = lock.withLock { _level }
        let db = 20 * log10(Double(max(rms, 1e-6)))
        return min(1, max(0, (db + 55) / 45))
    }

    /// Starts recording to `url`. `referenceHostTime` is when the
    /// microphone started (`AudioGetCurrentHostTime()` just before it).
    func start(to url: URL, referenceHostTime: UInt64) throws {
        do {
            try setUp(url: url, referenceHostTime: referenceHostTime)
        } catch {
            tearDown()
            throw error
        }
    }

    private func setUp(url: URL, referenceHostTime: UInt64) throws {
        // 1. A tap on everything this Mac plays, except Agenda itself.
        let description = CATapDescription(monoGlobalTapButExcludeProcesses: Self.ownProcessObject().map { [$0] } ?? [])
        description.uuid = UUID()
        description.name = "Agenda meeting recorder"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        try check(AudioHardwareCreateProcessTap(description, &tapID), "The Mac's audio couldn't be tapped")

        // 2. A private aggregate device to read the tap, clocked by the
        //    output device the call plays on.
        let outputUID = try Self.defaultOutputDeviceUID()
        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Agenda meeting recorder",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapDriftCompensationKey: true,
                kAudioSubTapUIDKey: description.uuid.uuidString,
            ]],
        ]
        try check(
            AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID),
            "The Mac's audio couldn't be opened"
        )

        // 3. Formats: the tap's (usually 48 kHz float) in, the
        //    microphone's (16 kHz mono) out.
        var streamFormat = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        try check(AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &streamFormat), "The Mac's audio format couldn't be read")
        guard let input = AVAudioFormat(streamDescription: &streamFormat) else {
            throw Failure(message: "The Mac's audio format isn't supported", status: 0)
        }
        let file = try AVAudioFile(
            forWriting: url,
            settings: Self.fileSettings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        guard let converter = AVAudioConverter(from: input, to: file.processingFormat) else {
            throw Failure(message: "The Mac's audio can't be converted", status: 0)
        }
        converter.downmix = true
        self.file = file
        self.converter = converter
        inputFormat = input
        outputFormat = file.processingFormat
        self.referenceHostTime = referenceHostTime

        // 4. Read it. The block runs on `queue`, not the real-time thread,
        //    so converting and writing there is safe.
        try check(
            AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, queue) { [weak self] _, inputData, inputTime, _, _ in
                self?.receive(inputData, hostTime: inputTime.pointee.mHostTime)
            },
            "The Mac's audio couldn't be read"
        )
        // macOS asks for the permission here, the first time.
        try check(AudioDeviceStart(aggregateID, procID), "The Mac's audio couldn't start")
    }

    func pause(at hostTime: UInt64 = AudioGetCurrentHostTime()) {
        queue.async { if self.pausedAt == nil { self.pausedAt = hostTime } }
    }

    func resume(at hostTime: UInt64 = AudioGetCurrentHostTime()) {
        queue.async {
            guard let pausedAt = self.pausedAt else { return }
            self.pausedTicks += hostTime > pausedAt ? hostTime - pausedAt : 0
            self.pausedAt = nil
        }
    }

    /// Stops and closes the file, first padding it with silence to
    /// `seconds` (the microphone's duration) so both files end together.
    func stop(padTo seconds: Double?) {
        if aggregateID != kAudioObjectUnknown, let procID {
            AudioDeviceStop(aggregateID, procID)
        }
        tearDown()
        queue.sync {
            if let seconds, self.file != nil {
                let missing = Int(seconds * Self.sampleRate) - self.framesWritten
                if missing > 0 { self.writeSilence(missing) }
            }
            self.file = nil
            self.converter = nil
        }
    }

    private func tearDown() {
        if aggregateID != kAudioObjectUnknown {
            if let procID { AudioDeviceDestroyIOProcID(aggregateID, procID) }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        procID = nil
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)
    }

    // MARK: On `queue`

    private func receive(_ data: UnsafePointer<AudioBufferList>, hostTime: UInt64) {
        guard pausedAt == nil, file != nil, let inputFormat, let converter, let outputFormat,
              let buffer = AVAudioPCMBuffer(pcmFormat: inputFormat, bufferListNoCopy: data, deallocator: nil),
              buffer.frameLength > 0
        else { return }

        // Where this buffer belongs on the microphone's timeline.
        let elapsed = Int64(bitPattern: hostTime &- referenceHostTime &- pausedTicks)
        let seconds = Double(elapsed) * Self.secondsPerTick
        let expected = Int((seconds * Self.sampleRate).rounded())
        let adjustment = MeetingCallAudio.clockAdjustment(
            written: framesWritten - pendingSkip, expected: expected, tolerance: Self.tolerance
        )
        if adjustment > 0 {
            writeSilence(adjustment)
        } else if adjustment < 0 {
            pendingSkip += -adjustment
        }

        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * outputFormat.sampleRate / inputFormat.sampleRate) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return }
        var supplied = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if supplied {
                status.pointee = .noDataNow
                return nil
            }
            supplied = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, let channel = out.floatChannelData?[0] else { return }
        var samples = Array(UnsafeBufferPointer(start: channel, count: Int(out.frameLength)))
        if pendingSkip > 0 {
            let drop = min(pendingSkip, samples.count)
            samples.removeFirst(drop)
            pendingSkip -= drop
        }
        guard !samples.isEmpty else { return }
        var peak: Float = 0
        var sum: Float = 0
        for sample in samples {
            peak = max(peak, abs(sample))
            sum += sample * sample
        }
        let rms = (sum / Float(samples.count)).squareRoot()
        lock.withLock {
            _peak = max(_peak, peak)
            _level = rms
        }
        write(samples)
    }

    private func writeSilence(_ frames: Int) {
        var left = frames
        while left > 0 {
            let chunk = min(left, 16_000)
            write([Float](repeating: 0, count: chunk))
            left -= chunk
        }
    }

    private func write(_ samples: [Float]) {
        guard let file, let outputFormat,
              let buffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0]
        else { return }
        samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: samples.count) }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        do {
            try file.write(from: buffer)
            framesWritten += samples.count
        } catch {
            NSLog("Agenda meetings: couldn't write this Mac's audio: %@", error.localizedDescription)
        }
    }

    // MARK: Core Audio lookups

    private static let secondsPerTick: Double = {
        Double(AudioConvertHostTimeToNanos(1_000_000_000)) / 1e9 / 1e9
    }()

    /// Agenda's own audio process, if Core Audio knows it (only once it
    /// has used audio), so it is left out of the tap.
    private static func ownProcessObject() -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var pid = getpid()
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address,
            UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object
        )
        return status == noErr && object != kAudioObjectUnknown ? object : nil
    }

    private static func defaultOutputDeviceUID() throws -> String {
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
        guard status == noErr else { throw Failure(message: "No audio output device", status: status) }
        var uid: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        address.mSelector = kAudioDevicePropertyDeviceUID
        status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &uid)
        guard status == noErr, let uid else { throw Failure(message: "The audio output device has no ID", status: status) }
        return uid.takeRetainedValue() as String
    }

    private func check(_ status: OSStatus, _ message: String) throws {
        guard status == noErr else { throw Failure(message: message, status: status) }
    }
}
