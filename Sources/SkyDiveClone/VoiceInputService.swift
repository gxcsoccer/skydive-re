import Foundation
import AVFoundation

enum PCM16WAV {
    static func encode(samples: [Float], sampleRate: Int) -> Data {
        let clamped = samples.map { max(-1.0, min(1.0, $0)) }
        let dataSize = clamped.count * 2
        var data = Data(capacity: 44 + dataSize)
        func appendASCII(_ text: String) { data.append(text.data(using: .ascii)!) }
        func appendUInt32LE(_ value: UInt32) {
            var v = value.littleEndian
            withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
        }
        func appendUInt16LE(_ value: UInt16) {
            var v = value.littleEndian
            withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
        }
        appendASCII("RIFF")
        appendUInt32LE(UInt32(36 + dataSize))
        appendASCII("WAVE")
        appendASCII("fmt ")
        appendUInt32LE(16)
        appendUInt16LE(1) // PCM
        appendUInt16LE(1) // mono
        appendUInt32LE(UInt32(sampleRate))
        appendUInt32LE(UInt32(sampleRate * 2))
        appendUInt16LE(2)
        appendUInt16LE(16)
        appendASCII("data")
        appendUInt32LE(UInt32(dataSize))
        for sample in clamped {
            let scaled = sample < 0 ? sample * 32768.0 : sample * 32767.0
            let value = Int16(max(-32768.0, min(32767.0, scaled.rounded())))
            var v = value.littleEndian
            withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
        }
        return data
    }
}

/// Energy-based voice activity detector that emits one 16-bit mono WAV per spoken segment.
final class VoiceActivityDetector {
    private let sampleRate: Double
    private let threshold: Float
    private let silenceDuration: Double
    private let minSpeechDuration: Double
    private let maxSegmentDuration: Double
    private let preRollBufferCount = 3

    private var preRoll: [[Float]] = []
    private var active = false
    private var segment: [Float] = []
    private var speechStartedAt: Double = 0
    private var lastSpeechAt: Double = 0
    /// Speech span (caller's timestamp clock) of the most recently finished
    /// segment: the utterance's identity, independent of its transcript.
    private(set) var lastFinishedSpeechInterval: (startedAt: Double, endedAt: Double)?

    init(
        sampleRate: Double,
        threshold: Float = 0.012,
        silenceDuration: Double = 0.85,
        minSpeechDuration: Double = 0.35,
        maxSegmentDuration: Double = 16.0
    ) {
        self.sampleRate = sampleRate
        self.threshold = threshold
        self.silenceDuration = silenceDuration
        self.minSpeechDuration = minSpeechDuration
        self.maxSegmentDuration = maxSegmentDuration
    }

    func reset() {
        preRoll.removeAll()
        segment.removeAll()
        active = false
        speechStartedAt = 0
        lastSpeechAt = 0
    }

    /// Feed one buffer. Returns WAV data when a complete spoken segment ends.
    func process(samples: [Float], timestamp: Double) -> Data? {
        guard !samples.isEmpty else { return nil }
        let rms = Self.rms(samples)
        let voiced = rms >= threshold
        if !active {
            preRoll.append(samples)
            if preRoll.count > preRollBufferCount { preRoll.removeFirst() }
            if voiced {
                active = true
                speechStartedAt = timestamp
                lastSpeechAt = timestamp
                segment = preRoll.flatMap { $0 }
                preRoll.removeAll()
            }
            return nil
        }

        segment.append(contentsOf: samples)
        if voiced { lastSpeechAt = timestamp }
        let duration = Double(segment.count) / sampleRate
        let silence = timestamp - lastSpeechAt
        if (silence >= silenceDuration && duration >= minSpeechDuration) || duration >= maxSegmentDuration {
            let finished = segment
            lastFinishedSpeechInterval = (startedAt: speechStartedAt, endedAt: lastSpeechAt)
            reset()
            return PCM16WAV.encode(samples: finished, sampleRate: Int(sampleRate))
        }
        // If a short noise blip never becomes speech, discard it rather than growing forever.
        if silence >= 2.0 && duration < minSpeechDuration {
            reset()
        }
        return nil
    }

    static func rms(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Float = 0
        for value in samples { sum += value * value }
        return sqrt(sum / Float(samples.count))
    }
}

final class VoiceInputService {
    private let engine = AVAudioEngine()
    private let processingQueue = DispatchQueue(label: "com.skydiveclone.voice")
    private var detector: VoiceActivityDetector?
    private var running = false
    private var paused = false
    private var segmentsSuppressed = false
    private var sampleRate: Double = 48000
    private var hasTap = false

    /// (wav, speechID, speechStart, speechEnd). The speechID is assigned
    /// by this service's VAD — the one front-end both transcription
    /// pipelines listen through — so it identifies the utterance on a
    /// single (local) clock, whatever either transcription says.
    var onSegment: ((Data, Int, Date, Date) -> Void)?

    /// Finished VAD speech intervals, oldest first. The realtime pipeline
    /// matches its items against these to claim the same speechID.
    private let speechLogLock = NSLock()
    private var finishedSpeech: [(id: Int, start: Date, end: Date)] = []
    private var realtimeMatchedSpeechIDs = Set<Int>()
    private var nextSpeechID = 0

    /// Finds the VAD speech interval a realtime final belongs to: the
    /// most recently ended, not-yet-matched interval that ended just
    /// before the final arrived. Consumes the match.
    func matchSpeechIntervalForRealtimeFinal(arrivingAt arrival: Date) -> Int? {
        speechLogLock.withLock {
            let candidate = finishedSpeech
                .filter { $0.end <= arrival.addingTimeInterval(0.3)
                    && arrival.timeIntervalSince($0.end) <= 10
                    && !realtimeMatchedSpeechIDs.contains($0.id) }
                .max { $0.end < $1.end }
            if let candidate {
                realtimeMatchedSpeechIDs.insert(candidate.id)
            }
            return candidate?.id
        }
    }

    /// Discards any half-recorded utterance and forgets pre-reset speech,
    /// so nothing recorded before a session reset can be delivered — or
    /// matched — afterwards.
    func resetSpeechState() {
        processingQueue.async { self.detector?.reset() }
        speechLogLock.withLock {
            finishedSpeech.removeAll()
            realtimeMatchedSpeechIDs.removeAll()
        }
    }
    /// A copy of each raw microphone buffer (for streaming consumers such as
    /// the Realtime transcription socket, which format-converts it). Fires on
    /// the tap thread; the copy stays valid after the callback returns.
    var onRawBuffer: ((AVAudioPCMBuffer) -> Void)?
    var onLevel: ((Float) -> Void)?
    var onStateChange: ((Bool) -> Void)?
    var onError: ((String) -> Void)?

    var isRunning: Bool { running }

    static var authorizationStatus: AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: .audio)
    }

    static func requestPermission() async -> Bool {
        await withCheckedContinuation { continuation in
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                continuation.resume(returning: granted)
            }
        }
    }

    /// When suppressed, local VAD segments are not emitted (a streaming
    /// transcriber is consuming `onRawBuffer` instead). Raw buffers keep flowing.
    func setSegmentsSuppressed(_ value: Bool) {
        processingQueue.async {
            // The detector keeps running while suppressed: its speech
            // intervals are the identity the realtime pipeline matches
            // against. Only WAV emission is suppressed.
            self.segmentsSuppressed = value
        }
    }

    /// Lock-guarded mirror of `paused` that the audio tap can check
    /// synchronously (the real flag lives on the processing queue), so it
    /// can skip copying buffers it would only throw away while paused.
    private let pauseStateLock = NSLock()
    private var pausedForTap = false
    private var isPausedForTap: Bool { pauseStateLock.withLock { pausedForTap } }

    func setPaused(_ value: Bool) {
        pauseStateLock.withLock { pausedForTap = value }
        processingQueue.async {
            self.paused = value
            if value { self.detector?.reset() }
        }
    }

    func start() async throws {
        if running { return }
        switch VoiceInputService.authorizationStatus {
        case .authorized:
            break
        case .notDetermined:
            let granted = await VoiceInputService.requestPermission()
            if !granted {
                throw SkydiveError.message("Microphone permission was declined. Enable it in System Settings → Privacy & Security → Microphone.")
            }
        default:
            throw SkydiveError.message("Microphone permission is missing. Enable Microphone for Skydive Clone in System Settings.")
        }

        let input = engine.inputNode
        let format = input.inputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw SkydiveError.message("No usable microphone input format was reported.")
        }
        sampleRate = format.sampleRate
        detector = VoiceActivityDetector(sampleRate: format.sampleRate)
        hasTap = true
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            guard let self else { return }
            guard let channel = buffer.floatChannelData?[0] else { return }
            let count = Int(buffer.frameLength)
            guard count > 0 else { return }
            let samples = Array(UnsafeBufferPointer(start: channel, count: count))
            // Raw streaming dispatch happens inside handle(), behind the
            // paused guard — never directly from the tap.
            let rawCopy = self.isPausedForTap ? nil : Self.copiedBuffer(buffer)
            self.handle(samples: samples, rawBuffer: rawCopy)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            hasTap = false
            throw SkydiveError.message("Could not start microphone capture: \(error.localizedDescription)")
        }
        running = true
        paused = false
        pauseStateLock.withLock { pausedForTap = false }
        onStateChange?(true)
    }

    func stop() {
        guard running else { return }
        if hasTap {
            engine.inputNode.removeTap(onBus: 0)
            hasTap = false
        }
        engine.stop()
        running = false
        pauseStateLock.withLock { pausedForTap = false }
        processingQueue.sync {
            self.detector?.reset()
            self.paused = false
        }
        onStateChange?(false)
    }

    /// Deep-copies a tap buffer (tap buffers are only valid during the
    /// callback, but streaming consumers process them asynchronously).
    private static func copiedBuffer(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameCapacity),
              let source = buffer.floatChannelData, let target = copy.floatChannelData else { return nil }
        copy.frameLength = buffer.frameLength
        let count = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        for channel in 0..<channels {
            target[channel].update(from: source[channel], count: count)
        }
        return copy
    }

    private func handle(samples: [Float], rawBuffer: AVAudioPCMBuffer?) {
        processingQueue.async {
            // While paused (task running / speech output), microphone audio
            // must reach neither the VAD nor the realtime socket — otherwise
            // TTS playback is streamed as if it were the user speaking.
            if self.paused { return }
            if let rawBuffer {
                self.onRawBuffer?(rawBuffer)
            }
            let now = ProcessInfo.processInfo.systemUptime
            let level = VoiceActivityDetector.rms(samples)
            // Always feed the detector (even while segment emission is
            // suppressed for the realtime pipeline): every finished
            // interval is logged as an identified utterance.
            let wav = self.detector?.process(samples: samples, timestamp: now)
            if let levelCallback = self.onLevel {
                DispatchQueue.main.async { levelCallback(min(1, level * 12)) }
            }
            if let wav {
                // Convert the VAD's uptime-clock speech span to wall time.
                let interval = self.detector?.lastFinishedSpeechInterval
                let uptimeNow = ProcessInfo.processInfo.systemUptime
                let deliveredAt = Date()
                let speechEnd = interval.map { deliveredAt.addingTimeInterval(-(uptimeNow - $0.endedAt)) } ?? deliveredAt
                let speechStart = interval.map { deliveredAt.addingTimeInterval(-(uptimeNow - $0.startedAt)) } ?? deliveredAt
                let speechID = self.speechLogLock.withLock { () -> Int in
                    self.nextSpeechID += 1
                    self.finishedSpeech.append((id: self.nextSpeechID, start: speechStart, end: speechEnd))
                    self.finishedSpeech.removeAll { deliveredAt.timeIntervalSince($0.end) > 60 }
                    return self.nextSpeechID
                }
                if !self.segmentsSuppressed {
                    DispatchQueue.main.async { self.onSegment?(wav, speechID, speechStart, speechEnd) }
                }
            }
        }
    }
}
