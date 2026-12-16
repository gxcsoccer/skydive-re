import Foundation
import AVFoundation

/// Events surfaced from the public Realtime WebSocket (GA API shape).
enum RealtimeEvent: Equatable {
    case sessionCreated
    case sessionReady
    case speechStarted(itemID: String?)
    case speechStopped(itemID: String?)
    case transcriptionDelta(String, itemID: String?)
    case transcriptionCompleted(transcript: String, itemID: String?)
    case transcriptionFailed(String, itemID: String?)
    case error(String)
    case other(String)
}

/// Pure helpers for the Realtime audio wire format — kept dependency-free so
/// the self-test can exercise them without a microphone or network.
enum RealtimeAudio {
    static let targetSampleRate: Double = 24000

    /// Resample mono Float samples to 24 kHz PCM16 little-endian (linear
    /// interpolation). The Realtime input format is fixed at 24 kHz.
    static func pcm16Data(samples: [Float], from sampleRate: Double) -> Data {
        guard !samples.isEmpty, sampleRate > 0 else { return Data() }
        let ratio = targetSampleRate / sampleRate
        let outputCount = max(1, Int((Double(samples.count) * ratio).rounded()))
        var data = Data(capacity: outputCount * 2)
        for index in 0..<outputCount {
            let position = Double(index) / ratio
            let lower = min(Int(position), samples.count - 1)
            let upper = min(lower + 1, samples.count - 1)
            let fraction = Float(position - Double(lower))
            let sample = samples[lower] + (samples[upper] - samples[lower]) * fraction
            let clamped = max(-1.0, min(1.0, sample))
            let scaled = clamped < 0 ? clamped * 32768.0 : clamped * 32767.0
            var value = Int16(max(-32768.0, min(32767.0, scaled.rounded()))).littleEndian
            withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
        }
        return data
    }

    static func sessionUpdateEvent(realtimeModel: String, transcribeModel: String) -> Data {
        let event: [String: Any] = [
            "type": "session.update",
            "session": [
                "type": "realtime",
                "model": realtimeModel,
                "output_modalities": ["text"],
                "instructions": "Transcribe the user's speech into text. Do not answer questions.",
                "audio": [
                    "input": [
                        "format": ["type": "audio/pcm", "rate": 24000],
                        "transcription": ["model": transcribeModel],
                        "turn_detection": [
                            "type": "server_vad",
                            "threshold": 0.5,
                            "prefix_padding_ms": 300,
                            "silence_duration_ms": 500,
                            "create_response": false,
                        ],
                    ],
                ],
            ],
        ]
        return (try? JSONSerialization.data(withJSONObject: event)) ?? Data()
    }

    /// Builds the `wss://…/v1/realtime?model=…` endpoint from the configured
    /// HTTPS base URL. Uses `appendingPathComponent` so base URLs with a
    /// trailing slash (or a path prefix) cannot produce `//realtime`.
    static func endpointURL(baseURL: URL, model: String) -> URL? {
        let endpoint = baseURL.appendingPathComponent("realtime")
        var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)
        components?.scheme = baseURL.scheme == "http" ? "ws" : "wss"
        components?.queryItems = [URLQueryItem(name: "model", value: model)]
        return components?.url
    }

    static let clearBufferEvent = Data(#"{"type":"input_audio_buffer.clear"}"#.utf8)

    static func appendEvent(pcm: Data) -> Data {
        let event: [String: Any] = [
            "type": "input_audio_buffer.append",
            "audio": pcm.base64EncodedString(),
        ]
        return (try? JSONSerialization.data(withJSONObject: event)) ?? Data()
    }

    static func parseEvent(_ data: Data) -> RealtimeEvent {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = object["type"] as? String else {
            return .other("unparsable")
        }
        // Every utterance-scoped event carries the conversation item's id;
        // it is the utterance's identity across start/stop/transcription.
        let itemID = object["item_id"] as? String
        switch type {
        case "session.created":
            return .sessionCreated
        case "session.updated":
            return .sessionReady
        case "input_audio_buffer.speech_started":
            return .speechStarted(itemID: itemID)
        case "input_audio_buffer.speech_stopped":
            return .speechStopped(itemID: itemID)
        case "conversation.item.input_audio_transcription.delta":
            return .transcriptionDelta(object["delta"] as? String ?? "", itemID: itemID)
        case "conversation.item.input_audio_transcription.completed":
            return .transcriptionCompleted(transcript: object["transcript"] as? String ?? "", itemID: itemID)
        case "conversation.item.input_audio_transcription.failed":
            let message = (object["error"] as? [String: Any])?["message"] as? String
            return .transcriptionFailed(message ?? "transcription failed", itemID: itemID)
        case "error":
            let message = (object["error"] as? [String: Any])?["message"] as? String
            return .error(message ?? "unknown realtime error")
        default:
            return .other(type)
        }
    }
}

/// Stateful streaming resampler to 24 kHz PCM16. Unlike the one-shot
/// `pcm16Data`, it carries the interpolation phase and the last sample across
/// chunks, so splitting the microphone stream into ~21 ms buffers does not
/// introduce a phase jump (click) at every chunk boundary when the source
/// rate is not an integer multiple of 24 kHz (44.1 kHz, 16 kHz, …).
struct StreamingResampler {
    private var phase: Double = 0
    private var lastSample: Float = 0
    private var hasLastSample = false

    mutating func reset() {
        phase = 0
        lastSample = 0
        hasLastSample = false
    }

    mutating func process(samples: [Float], sampleRate: Double) -> Data {
        guard !samples.isEmpty, sampleRate > 0 else { return Data() }
        let step = sampleRate / RealtimeAudio.targetSampleRate
        var data = Data()
        var position = phase
        while position < Double(samples.count) {
            let index = Int(floor(position))
            let fraction = Float(position - Double(index))
            let current: Float
            if index < 0 {
                current = hasLastSample ? lastSample : samples[0]
            } else {
                current = samples[min(index, samples.count - 1)]
            }
            let next: Float = (index + 1) < samples.count ? samples[index + 1] : current
            let value = current + (next - current) * fraction
            let clamped = max(-1.0, min(1.0, value))
            let scaled = clamped < 0 ? clamped * 32768.0 : clamped * 32767.0
            var intValue = Int16(max(-32768.0, min(32767.0, scaled.rounded()))).littleEndian
            withUnsafeBytes(of: &intValue) { data.append(contentsOf: $0) }
            position += step
        }
        phase = position - Double(samples.count)
        lastSample = samples[samples.count - 1]
        hasLastSample = true
        return data
    }
}

/// Accumulates PCM16 bytes and emits fixed 100 ms frames (4800 bytes at
/// 24 kHz), so the socket sees ~10 messages/second instead of one per
/// ~21 ms microphone tap (~47/second).
struct PCMFrameBatcher {
    static let frameBytes = 4800
    private var pending = Data()

    var pendingBytes: Int { pending.count }

    mutating func append(_ data: Data) -> [Data] {
        pending.append(data)
        var frames: [Data] = []
        while pending.count >= Self.frameBytes {
            frames.append(pending.prefix(Self.frameBytes))
            pending.removeFirst(Self.frameBytes)
        }
        return frames
    }

    mutating func reset() {
        pending.removeAll()
    }
}

/// Streaming transcription over `wss://…/v1/realtime`, modeled on the native
/// client's continuous audio pipe (48 kHz mic → 24 kHz PCM16 → server VAD →
/// incremental transcription) but built only on the public Realtime API.
/// Partial transcripts stream in as deltas; the completed transcript of each
/// utterance is delivered once. Any failure is reported via `onFailure` so the
/// caller can fall back to segment transcription.
final class RealtimeVoiceService {
    private static let untrackedItemKey = "__untracked__"
    var onReady: (() -> Void)?
    var onSpeechStarted: ((String?) -> Void)?
    var onPartial: ((String, String?) -> Void)?
    /// (transcript, itemID, speechStart, speechEnd) — the item id and the
    /// speech interval give the utterance a stable identity, independent
    /// of what text the transcription produced.
    var onFinal: ((String, String?, Date, Date) -> Void)?
    var onTranscriptionFailed: ((String, String?) -> Void)?
    var onFailure: ((String) -> Void)?

    private var task: URLSessionWebSocketTask?
    private var session: URLSession?
    private let queue = DispatchQueue(label: "com.skydiveclone.realtime-voice")
    /// Live transcription text per conversation item. Kept per item so a
    /// previous utterance's late deltas can never bleed into the next
    /// utterance's subtitles.
    private var partialByItem: [String: String] = [:]
    /// Speech interval per conversation item, keyed by item_id.
    private var utteranceIntervals: [String: (startedAt: Date, endedAt: Date)] = [:]
    private var ready = false
    private var failed = false
    private var closingIntentionally = false
    private var config: Config?
    private var connectionGeneration = 0

    // Outbound audio pipe: format conversion -> 100 ms batching -> bounded
    // in-flight sends (backpressure). All touched only on `queue`.
    private var batcher = PCMFrameBatcher()
    private var queuedFrames: [Data] = []
    private var inFlightSends = 0
    private var converter: AVAudioConverter?
    private var converterInputFormat: AVAudioFormat?
    private var fallbackResampler = StreamingResampler()
    private static let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16, sampleRate: RealtimeAudio.targetSampleRate,
        channels: 1, interleaved: true
    )!

    var isReady: Bool { queue.sync { ready } }

    func connect(config: Config) {
        queue.async {
            guard self.task == nil else { return }
            self.config = config
            self.failed = false
            self.closingIntentionally = false
            self.ready = false
            self.partialByItem.removeAll()
            self.resetAudioPipeLocked()
            self.connectionGeneration += 1
            let generation = self.connectionGeneration

            guard let url = RealtimeAudio.endpointURL(baseURL: config.baseURL, model: config.realtimeModel) else {
                self.failLocked("could not build realtime URL from \(config.baseURL)")
                return
            }
            var request = URLRequest(url: url)
            request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")

            // Same explicit-proxy handling as OpenAIClient; without it the
            // socket bypasses SKYDIVE_PROXY/HTTPS_PROXY and never connects.
            let session = URLSession(configuration: URLSessionFactory.configuration(proxyURL: config.proxyURL))
            self.session = session
            let task = session.webSocketTask(with: request)
            self.task = task
            task.resume()
            self.receiveLoopLocked(generation: generation)

            // Handshake watchdog: if session.updated has not arrived shortly,
            // fail so the caller falls back to segment transcription instead
            // of sitting in a half-open state with no voice path at all.
            self.queue.asyncAfter(deadline: .now() + 8) {
                guard self.connectionGeneration == generation,
                      !self.ready, !self.failed, self.task != nil else { return }
                self.failLocked("realtime handshake timed out")
            }
        }
    }

    func disconnect() {
        queue.async {
            self.connectionGeneration += 1
            self.closingIntentionally = true
            self.ready = false
            self.task?.cancel(with: .normalClosure, reason: nil)
            self.task = nil
            self.session?.invalidateAndCancel()
            self.session = nil
            self.partialByItem.removeAll()
            self.resetAudioPipeLocked()
        }
    }

    /// Drop any audio the server may still hold (plus our unsent backlog and
    /// the displayed partial). Called when the microphone feed is paused for
    /// a task run or speech output, so a half-spoken fragment cannot be glued
    /// onto the next utterance when listening resumes.
    func clearInputBuffer() {
        queue.async {
            self.partialByItem.removeAll()
            self.batcher.reset()
            self.queuedFrames.removeAll()
            // Flush converter/resampler filter tails too, or the tail of the
            // pre-pause audio leaks into the next utterance's first samples.
            self.converter?.reset()
            self.fallbackResampler.reset()
            guard self.ready, let task = self.task,
                  let text = String(data: RealtimeAudio.clearBufferEvent, encoding: .utf8) else { return }
            task.send(.string(text)) { _ in }
        }
    }

    /// Feed one microphone buffer. Safe to call from any queue; conversion,
    /// batching and ordering happen on the service queue. Audio arriving
    /// while the handshake is still in flight is buffered (bounded) and
    /// flushed on ready, so speaking the moment the mic opens no longer
    /// loses the first utterance.
    func sendBuffer(_ buffer: AVAudioPCMBuffer) {
        queue.async {
            guard self.task != nil, !self.failed, !self.closingIntentionally else { return }
            if let pcm = self.convertLocked(buffer) {
                self.enqueueLocked(pcm)
            }
        }
    }

    /// Converts a microphone buffer to 24 kHz PCM16 via AVAudioConverter
    /// (system anti-aliased, phase-continuous across buffers). Falls back to
    /// the streaming linear resampler if conversion is unavailable.
    private func convertLocked(_ buffer: AVAudioPCMBuffer) -> Data? {
        if converter == nil || converterInputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: Self.targetFormat)
            converterInputFormat = buffer.format
        }
        guard let converter else { return fallbackConvertLocked(buffer) }
        let ratio = Self.targetFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 2048
        guard let output = AVAudioPCMBuffer(pcmFormat: Self.targetFormat, frameCapacity: capacity) else {
            return fallbackConvertLocked(buffer)
        }
        var consumed = false
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return buffer
        }
        // Only a real conversion error falls back. A priming call may
        // legitimately yield zero frames (.inputRanDry); re-converting that
        // audio through the fallback would emit it twice.
        if status == .error {
            return fallbackConvertLocked(buffer)
        }
        guard output.frameLength > 0, let channel = output.int16ChannelData?[0] else {
            return nil
        }
        return Data(bytes: channel, count: Int(output.frameLength) * 2)
    }

    private func fallbackConvertLocked(_ buffer: AVAudioPCMBuffer) -> Data? {
        guard let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return nil }
        let samples = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        return fallbackResampler.process(samples: samples, sampleRate: buffer.format.sampleRate)
    }

    private func enqueueLocked(_ pcm: Data) {
        for frame in batcher.append(pcm) {
            queuedFrames.append(frame)
        }
        // Bound the backlog: if the network stalls, drop the oldest audio
        // rather than growing memory and transcribing stale speech later.
        // 150 frames ≈ 15 s covers the 8 s handshake watchdog with margin,
        // so a slow connection no longer eats the beginning of the first
        // utterance (≈720 KB of PCM worst case).
        while queuedFrames.count > 150 {
            queuedFrames.removeFirst()
        }
        flushLocked()
    }

    private func flushLocked() {
        guard ready, let task else { return }
        while inFlightSends < 3, !queuedFrames.isEmpty {
            let frame = queuedFrames.removeFirst()
            let payload = RealtimeAudio.appendEvent(pcm: frame)
            guard let text = String(data: payload, encoding: .utf8) else { continue }
            inFlightSends += 1
            let generation = connectionGeneration
            task.send(.string(text)) { error in
                self.queue.async {
                    // A completion from a previous connection must not touch
                    // the new connection's counters or fail it.
                    guard self.connectionGeneration == generation else { return }
                    self.inFlightSends = max(0, self.inFlightSends - 1)
                    if let error {
                        if !self.closingIntentionally {
                            self.failLocked("realtime send failed: \(error.localizedDescription)")
                        }
                    } else {
                        self.flushLocked()
                    }
                }
            }
        }
    }

    private func resetAudioPipeLocked() {
        batcher.reset()
        queuedFrames.removeAll()
        inFlightSends = 0
        converter = nil
        converterInputFormat = nil
        fallbackResampler.reset()
    }

    private func receiveLoopLocked(generation: Int) {
        guard let task else { return }
        task.receive { [weak self] result in
            guard let self else { return }
            self.queue.async {
                // Delayed delivery from a torn-down connection (e.g. its
                // cancellation) must not fail or feed a newer connection.
                guard self.connectionGeneration == generation else { return }
                switch result {
                case .failure(let error):
                    if !self.closingIntentionally {
                        self.failLocked("realtime connection failed: \(error.localizedDescription)")
                    }
                case .success(let message):
                    let data: Data
                    switch message {
                    case .string(let text): data = Data(text.utf8)
                    case .data(let raw): data = raw
                    @unknown default: data = Data()
                    }
                    self.handleLocked(RealtimeAudio.parseEvent(data))
                    if !self.failed, !self.closingIntentionally {
                        self.receiveLoopLocked(generation: generation)
                    }
                }
            }
        }
    }

    private func handleLocked(_ event: RealtimeEvent) {
        guard let config else { return }
        switch event {
        case .sessionCreated:
            let payload = RealtimeAudio.sessionUpdateEvent(
                realtimeModel: config.realtimeModel,
                transcribeModel: config.transcribeModel
            )
            if let text = String(data: payload, encoding: .utf8) {
                let generation = connectionGeneration
                task?.send(.string(text)) { error in
                    guard let error else { return }
                    self.queue.async {
                        guard self.connectionGeneration == generation else { return }
                        self.failLocked("realtime session.update failed: \(error.localizedDescription)")
                    }
                }
            }
        case .sessionReady:
            ready = true
            flushLocked()
            notify { self.onReady?() }
        case .transcriptionFailed(let message, let itemID):
            // One bad utterance must not kill the stream (that is what
            // onFailure is for), but the dangling partial has to go.
            partialByItem[itemID ?? Self.untrackedItemKey] = ""
            if let itemID { utteranceIntervals[itemID] = nil }
            notify { self.onTranscriptionFailed?(message, itemID) }
        case .speechStarted(let itemID):
            // A new utterance begins: never let a previous, never-completed
            // partial bleed into this one's live text.
            partialByItem[itemID ?? Self.untrackedItemKey] = ""
            if let itemID {
                utteranceIntervals[itemID] = (startedAt: Date(), endedAt: Date())
                if utteranceIntervals.count > 32 {
                    utteranceIntervals = utteranceIntervals
                        .sorted { $0.value.startedAt > $1.value.startedAt }
                        .prefix(32)
                        .reduce(into: [:]) { $0[$1.key] = $1.value }
                }
            }
            notify { self.onSpeechStarted?(itemID) }
        case .speechStopped(let itemID):
            if let itemID, var interval = utteranceIntervals[itemID] {
                interval.endedAt = Date()
                utteranceIntervals[itemID] = interval
            }
        case .transcriptionDelta(let delta, let itemID):
            let key = itemID ?? Self.untrackedItemKey
            partialByItem[key, default: ""] += delta
            let snapshot = partialByItem[key] ?? ""
            notify { self.onPartial?(snapshot, itemID) }
        case .transcriptionCompleted(let transcript, let itemID):
            partialByItem[itemID ?? Self.untrackedItemKey] = nil
            let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                let interval = itemID.flatMap { utteranceIntervals.removeValue(forKey: $0) }
                let start = interval?.startedAt ?? Date()
                let end = max(interval?.endedAt ?? Date(), start)
                notify { self.onFinal?(trimmed, itemID, start, end) }
            }
        case .error(let message):
            failLocked(message)
        case .other:
            break
        }
    }

    private func failLocked(_ message: String) {
        guard !failed else { return }
        failed = true
        ready = false
        utteranceIntervals.removeAll()
        closingIntentionally = true
        task?.cancel(with: .abnormalClosure, reason: nil)
        task = nil
        session?.invalidateAndCancel()
        session = nil
        partialByItem.removeAll()
        resetAudioPipeLocked()
        notify { self.onFailure?(message) }
    }

    private func notify(_ block: @escaping () -> Void) {
        DispatchQueue.main.async(execute: block)
    }
}
