import Foundation
import AppKit
import Combine
import CoreGraphics

/// Records which utterances have already been submitted, by identity.
/// Both transcription pipelines listen through the same local VAD, which
/// numbers every utterance (speechID); a delivery — from either pipeline
/// — claims that number, and the second delivery of the same speech is
/// dropped whatever its transcript says. Deliberately repeated commands
/// are new utterances with new numbers, so they always pass.
struct SpeechClaimLedger {
    private var claims: [String: Date] = [:]

    mutating func claim(_ key: String, now: Date = Date()) -> Bool {
        claims = claims.filter { now.timeIntervalSince($0.value) < 60 }
        if claims[key] != nil { return false }
        claims[key] = now
        return true
    }
}

@MainActor
final class SkydiveController: ObservableObject {
    let config: Config
    let client: OpenAIClient
    let captureService: ScreenCaptureService
    let executor: ActionExecutor
    let overlay: OverlayController?
    let voice: VoiceInputService
    let realtimeVoice = RealtimeVoiceService()
    let speech: SpeechService
    let driver: RealDesktopDriver
    let runner: AgentRunner
    let logger: SessionLogger

    @Published var draft: String = ""
    @Published var status: AgentStatus = .idle {
        didSet {
            guard oldValue != status else { return }
            if isBusy {
                overlay?.setStatus(status.text)
            } else if status == .speaking {
                overlay?.setStatus(status.text)
            } else if !isSpeakingOutput {
                overlay?.setStatus(nil)
            }
        }
    }
    @Published var isBusy = false
    @Published var isMicrophoneOn = false
    @Published var actionSpeed: ActionSpeed {
        didSet { driver.speed = actionSpeed }
    }
    @Published var lastAssistantMessage = ""
    @Published var lastUserMessage = ""
    @Published var actionLog: [String] = []
    @Published var usageSummary = ""
    @Published var permissionWarning: String?
    @Published var sessionLabel = "New session"

    var onBusyChanged: ((Bool) -> Void)?
    var onTaskFinished: ((AgentRunResult?, String?) -> Void)?

    private var generation = 0
    private var activeToken: CancellationToken?
    private var activeTask: Task<Void, Never>?
    private var context: [(role: String, text: String)] = []
    private var isSpeakingOutput = false
    private var realtimeActive = false
    /// Bumped whenever listening stops or the session resets, so a voice
    /// result that was still in flight cannot submit afterwards.
    private var voiceEpoch = 0
    /// Epoch stamped per realtime utterance (keyed by conversation item
    /// id) when its speech started. Each utterance carries its own stamp,
    /// so a late result can never consume another utterance's identity.
    private var realtimeUtteranceEpochs: [String: Int] = [:]
    /// Wall time from which speech belongs to the current epoch.
    private var voiceEpochValidFrom = Date()
    private var speechClaims = SpeechClaimLedger()

    private static let untrackedUtteranceKey = "__untracked__"

    /// Invalidates every in-flight voice result: anything heard before
    /// this moment must never submit again.
    private func bumpVoiceEpoch() {
        voiceEpoch += 1
        voiceEpochValidFrom = Date()
        realtimeUtteranceEpochs.removeAll()
    }
    private var totalInputTokens = 0
    private var totalOutputTokens = 0
    private var currentInstruction = ""

    init(config: Config, enableOverlay: Bool = true, saveFramesDirectory: URL? = nil) {
        self.config = config
        self.actionSpeed = config.actionSpeed
        self.client = OpenAIClient(config: config)
        self.captureService = ScreenCaptureService()
        self.executor = ActionExecutor()
        self.overlay = enableOverlay ? OverlayController() : nil
        self.voice = VoiceInputService()
        self.speech = SpeechService()
        self.driver = RealDesktopDriver(
            captureService: captureService,
            executor: executor,
            overlay: overlay,
            imageMaxWidth: config.imageMaxWidth,
            jpegQuality: config.jpegQuality,
            speed: config.actionSpeed,
            saveFramesDirectory: saveFramesDirectory,
            multiDisplayEnabled: config.multiDisplayEnabled
        )
        self.runner = AgentRunner(client: client, config: config)
        self.logger = SessionLogger(directory: config.logDirectory)
        self.driver.onMultiDisplayActivated = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.logger.log("multi_display_notice", [:])
                self.permissionWarning = "Multi-display is on: screenshots include every connected display. Set SKYDIVE_MULTI_DISPLAY=0 to limit capture to the main display."
            }
        }
        setupCallbacks()
    }

    private func setupCallbacks() {
        voice.onSegment = { [weak self] wav, speechID, speechStart, speechEnd in
            Task { @MainActor in self?.handleVoiceSegment(wav, speechID: speechID, speechStart: speechStart, speechEnd: speechEnd) }
        }
        voice.onRawBuffer = { [weak self] buffer in
            self?.realtimeVoice.sendBuffer(buffer)
        }
        realtimeVoice.onReady = { [weak self] in
            Task { @MainActor in
                guard let self, self.voice.isRunning else { return }
                self.realtimeActive = true
                // Only now suppress local VAD segments: until the socket is
                // actually ready, the segment pipeline stays live so speech
                // during the handshake is not swallowed by either path.
                self.voice.setSegmentsSuppressed(true)
                self.logger.log("voice_realtime_ready", ["model": self.config.realtimeModel])
                if !self.isBusy && !self.isSpeakingOutput {
                    self.status = .listening
                }
            }
        }
        realtimeVoice.onSpeechStarted = { [weak self] itemID in
            Task { @MainActor in
                guard let self else { return }
                // Each utterance gets its own epoch stamp, keyed by its
                // conversation item id, at the moment its speech starts.
                self.realtimeUtteranceEpochs[itemID ?? Self.untrackedUtteranceKey] = self.voiceEpoch
            }
        }
        realtimeVoice.onPartial = { [weak self] partial, _ in
            Task { @MainActor in
                guard let self, self.realtimeActive, self.voice.isRunning,
                      !self.isBusy, !self.isSpeakingOutput else { return }
                self.status = .hearing(partial)
            }
        }
        realtimeVoice.onFinal = { [weak self] text, itemID, speechStart, speechEnd in
            Task { @MainActor in
                guard let self else { return }
                // Only the utterance's own stamp counts. An unknown or
                // old-epoch item (its speech started before the last reset
                // or mic toggle) is stale — no matter what else is in
                // flight, it can never borrow a newer utterance's stamp.
                let key = itemID ?? Self.untrackedUtteranceKey
                let utteranceEpoch = self.realtimeUtteranceEpochs.removeValue(forKey: key)
                guard let utteranceEpoch, utteranceEpoch == self.voiceEpoch else {
                    self.logger.log("voice_transcript_dropped", ["reason": "stale_epoch", "source": "realtime"])
                    if self.isHearingStatus { self.status = self.voice.isRunning ? .listening : .idle }
                    return
                }
                // Claim the utterance's identity: the VAD interval this
                // item matches (same number the segment pipeline uses), or
                // the item itself when no local interval matches.
                let claimKey: String
                if let speechID = self.voice.matchSpeechIntervalForRealtimeFinal(arrivingAt: Date()) {
                    claimKey = "vad:\(speechID)"
                } else {
                    claimKey = "rt:\(key)"
                }
                if !self.handleVoiceTranscript(text, source: "realtime", claimKey: claimKey, speechStart: speechStart), self.isHearingStatus {
                    self.status = self.voice.isRunning ? .listening : .idle
                }
            }
        }
        realtimeVoice.onTranscriptionFailed = { [weak self] message, itemID in
            Task { @MainActor in
                guard let self else { return }
                self.realtimeUtteranceEpochs[itemID ?? Self.untrackedUtteranceKey] = nil
                self.logger.log("voice_transcription_failed", ["message": message])
                if self.isHearingStatus, self.voice.isRunning, !self.isBusy {
                    self.status = .listening
                }
            }
        }
        realtimeVoice.onFailure = { [weak self] message in
            Task { @MainActor in
                guard let self else { return }
                self.realtimeActive = false
                self.voice.setSegmentsSuppressed(false)
                self.logger.log("voice_realtime_fallback", ["message": message])
                if self.voice.isRunning {
                    self.permissionWarning = "Realtime voice unavailable (\(message)); using segment transcription instead."
                    if !self.isBusy && !self.isSpeakingOutput {
                        self.status = .listening
                    }
                }
            }
        }
        voice.onStateChange = { [weak self] on in
            Task { @MainActor in
                guard let self else { return }
                self.isMicrophoneOn = on
                if on && !self.isBusy && !self.isSpeakingOutput {
                    self.status = .listening
                } else if !on && (self.status == .listening || self.isHearingStatus) {
                    self.status = .idle
                }
            }
        }
        voice.onError = { [weak self] message in
            Task { @MainActor in self?.showError(message) }
        }
        speech.onFinish = { [weak self] in
            Task { @MainActor in self?.finishSpeaking() }
        }
    }

    // MARK: - Public actions

    func submitDraft() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        draft = ""
        submit(text)
    }

    func submit(_ rawText: String) {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }

        permissionWarning = nil
        if !ScreenCaptureService.isPreflightAuthorized {
            let message = "Screen Recording permission is missing. Enable Skydive Clone in System Settings → Privacy & Security → Screen & System Audio Recording."
            permissionWarning = message
            status = .failed(message)
            lastAssistantMessage = message
            onTaskFinished?(nil, message)
            return
        }
        if !ActionExecutor.isAccessibilityTrusted {
            let message = "Accessibility permission is missing. Enable Skydive Clone in System Settings → Privacy & Security → Accessibility."
            permissionWarning = message
            status = .failed(message)
            lastAssistantMessage = message
            onTaskFinished?(nil, message)
            return
        }

        let wasBusy = isBusy
        var runContext = context
        if wasBusy {
            if !lastUserMessage.isEmpty {
                runContext.append((role: "user", text: lastUserMessage))
            }
            activeToken?.cancel()
            activeTask?.cancel()
            activeTask = nil
            executor.releaseAll()
            generation += 1
        }
        if isSpeakingOutput {
            speech.stop()
            isSpeakingOutput = false
        }
        generation += 1
        let runGeneration = generation
        let token = CancellationToken()
        activeToken = token
        currentInstruction = text
        lastUserMessage = text
        lastAssistantMessage = ""
        actionLog.removeAll()
        totalInputTokens = 0
        totalOutputTokens = 0
        usageSummary = ""
        isBusy = true
        driver.speed = actionSpeed
        setVoicePaused(true)
        overlay?.setStatus(status.text)
        status = .capturing
        onBusyChanged?(true)
        logger.log("user_text", ["text": text, "steered": wasBusy])

        var callbacks = AgentCallbacks()
        callbacks.onStatus = { [weak self] newStatus in
            Task { @MainActor in
                guard let self, self.generation == runGeneration, !token.isCancelled else { return }
                self.status = newStatus
            }
        }
        callbacks.onAction = { [weak self] line in
            Task { @MainActor in
                guard let self, self.generation == runGeneration else { return }
                self.actionLog.append(line)
                if self.actionLog.count > 60 {
                    self.actionLog.removeFirst(self.actionLog.count - 60)
                }
                self.logger.log("action", ["text": line])
            }
        }
        callbacks.onUsage = { [weak self] input, output in
            Task { @MainActor in
                guard let self, self.generation == runGeneration else { return }
                self.totalInputTokens += input
                self.totalOutputTokens += output
                self.usageSummary = "tokens: \(self.totalInputTokens) in / \(self.totalOutputTokens) out"
            }
        }
        callbacks.onMessage = { [weak self] message in
            Task { @MainActor in
                guard let self, self.generation == runGeneration else { return }
                self.lastAssistantMessage = message
            }
        }
        callbacks.confirmSafety = { [weak self] messages in
            guard let self else { return false }
            return await self.promptSafetyConfirmation(messages)
        }
        callbacks.onStepLimitReached = { [weak self] usedSteps in
            guard let self else { return false }
            return await self.promptStepLimitContinuation(usedSteps: usedSteps)
        }

        let runner = self.runner
        let driver = self.driver
        activeTask = Task { [weak self] in
            do {
                let result = try await runner.run(
                    instruction: text,
                    context: runContext,
                    driver: driver,
                    token: token,
                    callbacks: callbacks
                )
                await MainActor.run {
                    self?.finish(result: result, generation: runGeneration, instruction: text)
                }
            } catch {
                await MainActor.run {
                    self?.fail(error: error, generation: runGeneration, token: token)
                }
            }
        }
    }

    func stopTask() {
        guard isBusy || activeToken != nil else {
            if isSpeakingOutput {
                stopSpeakingAndListen()
            }
            return
        }
        activeToken?.cancel()
        activeTask?.cancel()
        activeTask = nil
        executor.releaseAll()
        generation += 1
        activeToken = nil
        isBusy = false
        if isSpeakingOutput {
            speech.stop()
            isSpeakingOutput = false
        }
        setVoicePaused(false)
        overlay?.hideCursor()
        overlay?.setStatus(nil)
        status = .stopped
        lastAssistantMessage = "Stopped."
        logger.log("stop", ["reason": "user_stop"])
        onBusyChanged?(false)
        onTaskFinished?(nil, nil)
    }

    /// Called by the global mouse/key monitor when physical user input takes over.
    func userTookControl() {
        guard isBusy else { return }
        activeToken?.cancel()
        activeTask?.cancel()
        activeTask = nil
        executor.releaseAll()
        generation += 1
        activeToken = nil
        isBusy = false
        setVoicePaused(false)
        overlay?.hideCursor()
        overlay?.setStatus(nil)
        status = .idle
        lastAssistantMessage = "Paused because you moved the mouse or pressed a key. Give me a new instruction when you want me to continue."
        logger.log("stop", ["reason": "user_takeover"])
        onBusyChanged?(false)
        onTaskFinished?(nil, nil)
    }

    func toggleMicrophone() {
        if voice.isRunning {
            bumpVoiceEpoch()
            realtimeVoice.disconnect()
            realtimeActive = false
            voice.setSegmentsSuppressed(false)
            voice.stop()
            isMicrophoneOn = false
            if status == .listening || isHearingStatus { status = .idle }
        } else {
            bumpVoiceEpoch()
            Task { [weak self] in
                guard let self else { return }
                do {
                    try await self.voice.start()
                    self.isMicrophoneOn = true
                    if !self.isBusy && !self.isSpeakingOutput {
                        self.status = .listening
                    }
                    if self.config.voiceMode == "realtime" {
                        // Local VAD keeps working until onReady; suppression
                        // is enabled there, and onFailure needs no undo.
                        self.realtimeVoice.connect(config: self.config)
                    }
                } catch {
                    self.showError(error.localizedDescription)
                }
            }
        }
    }

    private var isHearingStatus: Bool {
        if case .hearing = status { return true }
        return false
    }

    func toggleActionSpeed() {
        switch actionSpeed {
        case .deliberate: actionSpeed = .balanced
        case .balanced: actionSpeed = .fast
        case .fast: actionSpeed = .deliberate
        }
        driver.speed = actionSpeed
        logger.log("speed", ["value": actionSpeed.rawValue])
    }

    func clearAnnotations() {
        overlay?.clearAnnotations()
        logger.log("overlay_clear")
    }

    func resetSession() {
        bumpVoiceEpoch()
        // Nothing heard before the reset may surface after it: discard a
        // half-recorded local segment (it would otherwise glue pre- and
        // post-reset speech into one utterance), and restart the realtime
        // connection so an in-flight server item dies with its socket
        // instead of completing into the new session.
        voice.resetSpeechState()
        if realtimeActive {
            realtimeVoice.disconnect()
            realtimeVoice.connect(config: config)
        }
        if isBusy || activeToken != nil {
            stopTask()
        }
        speech.stop()
        isSpeakingOutput = false
        generation += 1
        context.removeAll()
        lastUserMessage = ""
        lastAssistantMessage = ""
        actionLog.removeAll()
        usageSummary = ""
        totalInputTokens = 0
        totalOutputTokens = 0
        draft = ""
        sessionLabel = "New session"
        overlay?.clearAnnotations()
        overlay?.hideCursor()
        overlay?.setStatus(nil)
        setVoicePaused(false)
        status = voice.isRunning ? .listening : .idle
        logger.log("session_reset")
        onTaskFinished?(nil, nil)
    }

    func showError(_ message: String) {
        permissionWarning = message
        status = .failed(message)
        lastAssistantMessage = message
        onTaskFinished?(nil, message)
    }

    // MARK: - Voice

    /// Pausing the mic feed (task run / speech output) must also flush the
    /// realtime server's input buffer; otherwise a half-spoken fragment can
    /// be glued onto the next utterance when listening resumes.
    private func setVoicePaused(_ paused: Bool) {
        voice.setPaused(paused)
        realtimeVoice.clearInputBuffer()
    }

    /// Returns true when the transcript turned into a task.
    @discardableResult
    private func handleVoiceTranscript(_ text: String, source: String, claimKey: String, speechStart: Date) -> Bool {
        // A result already queued when the user stopped the microphone (or
        // reset the session) must not turn into a task after the fact.
        guard voice.isRunning else {
            logger.log("voice_transcript_dropped", ["reason": "microphone_off", "source": source])
            return false
        }
        // Speech that began before the current epoch belongs to a dead
        // session, even when its result arrives late.
        guard speechStart >= voiceEpochValidFrom.addingTimeInterval(-0.25) else {
            logger.log("voice_transcript_dropped", ["reason": "stale_epoch", "source": source])
            return false
        }
        // One utterance, one submission — decided by identity, not by
        // wording or clocks: whichever pipeline delivers the utterance
        // first claims it; the other pipeline's copy is dropped.
        guard speechClaims.claim(claimKey) else {
            logger.log("voice_transcript_dropped", ["reason": "same_utterance_other_pipeline", "source": source])
            return false
        }
        guard !isBusy, !isSpeakingOutput else { return false }
        logger.log("voice_transcript", ["text": text, "source": source])
        submit(text)
        return true
    }

    private func handleVoiceSegment(_ wav: Data, speechID: Int, speechStart: Date, speechEnd: Date) {
        guard !isBusy, !isSpeakingOutput else { return }
        status = .transcribing
        let epoch = voiceEpoch
        Task { [weak self] in
            guard let self else { return }
            do {
                let text = try await self.client.transcribe(wavData: wav)
                guard epoch == self.voiceEpoch, self.voice.isRunning else {
                    self.logger.log("voice_transcript_dropped", ["reason": "stale_epoch", "source": "segment"])
                    if !self.voice.isRunning, self.status == .transcribing { self.status = .idle }
                    return
                }
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else {
                    self.status = self.voice.isRunning ? .listening : .idle
                    return
                }
                if !self.handleVoiceTranscript(trimmed, source: "segment", claimKey: "vad:\(speechID)", speechStart: speechStart), !self.isBusy {
                    self.status = self.voice.isRunning ? .listening : .idle
                }
            } catch {
                if self.voice.isRunning { self.status = .listening }
                self.permissionWarning = "Transcription failed: \(error.localizedDescription)"
                self.logger.log("voice_error", ["message": error.localizedDescription])
            }
        }
    }

    // MARK: - Task completion

    private func finish(result: AgentRunResult, generation runGeneration: Int, instruction: String) {
        guard runGeneration == self.generation else { return }
        activeToken = nil
        activeTask = nil
        isBusy = false
        overlay?.hideCursor()
        overlay?.setStatus(nil)
        let finalText = result.finalText
        if !finalText.isEmpty {
            lastAssistantMessage = finalText
            context.append((role: "user", text: instruction))
            context.append((role: "assistant", text: finalText))
            if context.count > 6 { context.removeFirst(context.count - 6) }
            sessionLabel = String(instruction.prefix(34))
        }
        status = (result.stopped || result.stepLimitReached) ? .stopped : .finished
        logger.log("assistant_text", [
            "text": finalText,
            "requests": result.requests,
            "actions": result.actionsExecuted,
            "overlay_commands": result.overlayCommands,
            "input_tokens": result.inputTokens,
            "output_tokens": result.outputTokens,
            "stopped": result.stopped,
            "step_limit_reached": result.stepLimitReached
        ])
        onBusyChanged?(false)
        onTaskFinished?(result, nil)

        if !result.stopped, config.speakResponses, voice.isRunning, !finalText.isEmpty {
            startSpeaking(finalText)
        } else {
            setVoicePaused(false)
            if voice.isRunning && !result.stopped && !result.stepLimitReached {
                status = .listening
            }
        }
    }

    private func fail(error: Error, generation runGeneration: Int, token: CancellationToken) {
        guard runGeneration == self.generation, !token.isCancelled else { return }
        activeToken = nil
        isBusy = false
        overlay?.hideCursor()
        overlay?.setStatus(nil)
        setVoicePaused(false)
        let message = error.localizedDescription
        logger.log("error", ["message": message])
        if message == "cancelled" {
            status = .stopped
        } else {
            status = .failed(message)
            lastAssistantMessage = "Error: \(message)"
        }
        onBusyChanged?(false)
        onTaskFinished?(nil, message == "cancelled" ? nil : message)
    }

    // MARK: - Speech output

    private func startSpeaking(_ text: String) {
        isSpeakingOutput = true
        setVoicePaused(true)
        status = .speaking
        speech.speak(text)
    }

    private func finishSpeaking() {
        guard isSpeakingOutput else { return }
        isSpeakingOutput = false
        setVoicePaused(false)
        overlay?.setStatus(nil)
        status = voice.isRunning ? .listening : .finished
    }

    private func stopSpeakingAndListen() {
        speech.stop()
        isSpeakingOutput = false
        setVoicePaused(false)
        overlay?.setStatus(nil)
        status = voice.isRunning ? .listening : .finished
    }

    /// Step budget exhausted: pause and ask, like the native client's quota
    /// prompts, instead of silently discarding a long task.
    private func promptStepLimitContinuation(usedSteps: Int) async -> Bool {
        logger.log("step_limit_prompt", ["used": "\(usedSteps)", "chunk": "\(config.maxSteps)"])
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Step limit reached"
        alert.informativeText = "The task has used \(usedSteps) model rounds without finishing. Continue for another \(config.maxSteps) rounds, or stop here?"
        alert.addButton(withTitle: "Continue")
        alert.addButton(withTitle: "Stop")
        NSApp.activate(ignoringOtherApps: true)
        let approved = alert.runModal() == .alertFirstButtonReturn
        logger.log("step_limit_decision", ["continue": "\(approved)"])
        if approved {
            status = .thinking
        }
        return approved
    }

    private func promptSafetyConfirmation(_ messages: [String]) async -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Confirm this action?"
        alert.informativeText = messages.joined(separator: "\n")
        alert.addButton(withTitle: "Continue")
        alert.addButton(withTitle: "Stop")
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }
}
