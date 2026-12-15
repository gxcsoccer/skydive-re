import Foundation

/// Events surfaced from the public Realtime WebSocket (GA API shape).
enum RealtimeEvent: Equatable {
    case sessionCreated
    case sessionReady
    case speechStarted
    case speechStopped
    case transcriptionDelta(String)
    case transcriptionCompleted(String)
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
        switch type {
        case "session.created":
            return .sessionCreated
        case "session.updated":
            return .sessionReady
        case "input_audio_buffer.speech_started":
            return .speechStarted
        case "input_audio_buffer.speech_stopped":
            return .speechStopped
        case "conversation.item.input_audio_transcription.delta":
            return .transcriptionDelta(object["delta"] as? String ?? "")
        case "conversation.item.input_audio_transcription.completed":
            return .transcriptionCompleted(object["transcript"] as? String ?? "")
        case "error":
            let message = (object["error"] as? [String: Any])?["message"] as? String
            return .error(message ?? "unknown realtime error")
        default:
            return .other(type)
        }
    }
}

/// Streaming transcription over `wss://…/v1/realtime`, modeled on the native
/// client's continuous audio pipe (48 kHz mic → 24 kHz PCM16 → server VAD →
/// incremental transcription) but built only on the public Realtime API.
/// Partial transcripts stream in as deltas; the completed transcript of each
/// utterance is delivered once. Any failure is reported via `onFailure` so the
/// caller can fall back to segment transcription.
final class RealtimeVoiceService {
    var onReady: (() -> Void)?
    var onPartial: ((String) -> Void)?
    var onFinal: ((String) -> Void)?
    var onFailure: ((String) -> Void)?

    private var task: URLSessionWebSocketTask?
    private var session: URLSession?
    private let queue = DispatchQueue(label: "com.skydiveclone.realtime-voice")
    private var partialText = ""
    private var ready = false
    private var failed = false
    private var closingIntentionally = false
    private var config: Config?

    var isReady: Bool { queue.sync { ready } }

    func connect(config: Config) {
        queue.async {
            guard self.task == nil else { return }
            self.config = config
            self.failed = false
            self.closingIntentionally = false
            self.ready = false
            self.partialText = ""

            var components = URLComponents()
            components.scheme = config.baseURL.scheme == "http" ? "ws" : "wss"
            components.host = config.baseURL.host
            components.port = config.baseURL.port
            components.path = config.baseURL.path + "/realtime"
            components.queryItems = [URLQueryItem(name: "model", value: config.realtimeModel)]
            guard let url = components.url else {
                self.failLocked("could not build realtime URL from \(config.baseURL)")
                return
            }
            var request = URLRequest(url: url)
            request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")

            let session = URLSession(configuration: .default)
            self.session = session
            let task = session.webSocketTask(with: request)
            self.task = task
            task.resume()
            self.receiveLoopLocked()
        }
    }

    func disconnect() {
        queue.async {
            self.closingIntentionally = true
            self.ready = false
            self.task?.cancel(with: .normalClosure, reason: nil)
            self.task = nil
            self.session?.invalidateAndCancel()
            self.session = nil
            self.partialText = ""
        }
    }

    /// Feed one microphone buffer. Safe to call from any queue; encoding and
    /// ordering happen on the service queue.
    func sendAudio(samples: [Float], sampleRate: Double) {
        queue.async {
            guard self.ready, let task = self.task else { return }
            let pcm = RealtimeAudio.pcm16Data(samples: samples, from: sampleRate)
            guard !pcm.isEmpty else { return }
            let payload = RealtimeAudio.appendEvent(pcm: pcm)
            guard let text = String(data: payload, encoding: .utf8) else { return }
            task.send(.string(text)) { [weak self] error in
                guard let self, let error else { return }
                self.queue.async { self.failLocked("realtime send failed: \(error.localizedDescription)") }
            }
        }
    }

    private func receiveLoopLocked() {
        guard let task else { return }
        task.receive { [weak self] result in
            guard let self else { return }
            self.queue.async {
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
                        self.receiveLoopLocked()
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
                task?.send(.string(text)) { [weak self] error in
                    guard let self, let error else { return }
                    self.queue.async { self.failLocked("realtime session.update failed: \(error.localizedDescription)") }
                }
            }
        case .sessionReady:
            ready = true
            notify { self.onReady?() }
        case .transcriptionDelta(let delta):
            partialText += delta
            let snapshot = partialText
            notify { self.onPartial?(snapshot) }
        case .transcriptionCompleted(let transcript):
            partialText = ""
            let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                notify { self.onFinal?(trimmed) }
            }
        case .error(let message):
            failLocked(message)
        case .speechStarted, .speechStopped, .other:
            break
        }
    }

    private func failLocked(_ message: String) {
        guard !failed else { return }
        failed = true
        ready = false
        closingIntentionally = true
        task?.cancel(with: .abnormalClosure, reason: nil)
        task = nil
        session?.invalidateAndCancel()
        session = nil
        notify { self.onFailure?(message) }
    }

    private func notify(_ block: @escaping () -> Void) {
        DispatchQueue.main.async(execute: block)
    }
}
