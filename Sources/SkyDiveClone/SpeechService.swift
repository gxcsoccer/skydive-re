import Foundation
import AVFoundation

/// All use is funneled through the main actor / main queue (delegate
/// callbacks hop to main), so the non-Sendable synthesizer never crosses
/// threads unsynchronized.
final class SpeechService: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    private let synthesizer = AVSpeechSynthesizer()
    private(set) var isSpeaking = false
    var onFinish: (() -> Void)?

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func speak(_ text: String) {
        let cleaned = SpeechService.cleanForSpeech(text)
        guard !cleaned.isEmpty else {
            onFinish?()
            return
        }
        let utterance = AVSpeechUtterance(string: cleaned)
        if cleaned.range(of: #"\p{Han}"#, options: .regularExpression) != nil {
            utterance.voice = AVSpeechSynthesisVoice(language: "zh-CN")
        } else {
            utterance.voice = AVSpeechSynthesisVoice(language: "en-US")
        }
        utterance.rate = 0.52
        utterance.pitchMultiplier = 1.0
        isSpeaking = true
        synthesizer.speak(utterance)
    }

    func stop() {
        guard isSpeaking else { return }
        isSpeaking = false
        synthesizer.stopSpeaking(at: .immediate)
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isSpeaking else { return }
            self.isSpeaking = false
            self.onFinish?()
        }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isSpeaking else { return }
            self.isSpeaking = false
            self.onFinish?()
        }
    }

    static func cleanForSpeech(_ text: String) -> String {
        var value = text
        value = value.replacingOccurrences(of: "```", with: " ")
        value = value.replacingOccurrences(of: "**", with: "")
        value = value.replacingOccurrences(of: "__", with: "")
        value = value.replacingOccurrences(of: "`", with: "")
        value = value.replacingOccurrences(of: "#", with: "")
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
