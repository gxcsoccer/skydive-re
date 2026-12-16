import Foundation
import CoreGraphics

protocol AgentResponses {
    func responses(input: [[String: Any]], instructions: String, tools: [[String: Any]]) async throws -> [String: Any]
}

extension OpenAIClient: AgentResponses {}

struct BatchResult {
    let executed: Int
    let peeked: Bool

    init(executed: Int, peeked: Bool = false) {
        self.executed = executed
        self.peeked = peeked
    }
}

protocol DesktopDriver {
    func captureFrame(forceOneShot: Bool) async throws -> CapturedFrame
    /// A thumbnail peek changes the view without injecting desktop input.
    @discardableResult
    func executeActions(
        _ actions: [[String: Any]],
        mapping: CoordinateMapping,
        token: CancellationToken,
        trace: @escaping (String) -> Void
    ) async throws -> BatchResult
    func applyOverlay(commands: [String]) async -> (applied: Int, errors: [String])
    func openApp(name: String) async -> (ok: Bool, message: String)
}

struct AgentCallbacks {
    var onStatus: (AgentStatus) -> Void = { _ in }
    var onMessage: (String) -> Void = { _ in }
    var onAction: (String) -> Void = { _ in }
    var onUsage: (_ input: Int, _ output: Int) -> Void = { _, _ in }
    var onFrame: ((CapturedFrame) -> Void)? = nil
    var confirmSafety: (([String]) async -> Bool)? = nil
    /// Called when the step budget runs out; return true to extend the
    /// budget by another `maxSteps` chunk and keep going. Nil means the
    /// run simply ends at the limit.
    var onStepLimitReached: ((Int) async -> Bool)? = nil
}

struct AgentRunResult {
    let finalText: String
    let requests: Int
    let actionsExecuted: Int
    let overlayCommands: Int
    let inputTokens: Int
    let outputTokens: Int
    let stopped: Bool
    /// True when the run ended because the step budget ran out (and the
    /// user, if asked, chose to stop there) — not a successful finish.
    let stepLimitReached: Bool
    var completed: Bool { !stopped && !stepLimitReached }
    let lastFrame: CapturedFrame?
}

final class AgentRunner {
    let client: AgentResponses
    let config: Config
    let maxSteps: Int

    init(client: AgentResponses, config: Config, maxSteps: Int? = nil) {
        self.client = client
        self.config = config
        self.maxSteps = maxSteps ?? config.maxSteps
    }

    func run(
        instruction: String,
        context: [(role: String, text: String)],
        driver: DesktopDriver,
        token: CancellationToken,
        callbacks: AgentCallbacks
    ) async throws -> AgentRunResult {
        var history: [[String: Any]] = []
        var requestCount = 0
        var actionCount = 0
        var overlayCount = 0
        var hitStepLimit = false
        /// computer_calls skipped because the screen changed underneath
        /// them (post-open re-plan); history pruning must not later
        /// summarize these as "executed".
        var deferredCallIDs = Set<String>()
        /// Calls whose batch was cut short (display switch, safety drop):
        /// history must not summarize these as fully executed either.
        var executedPrefixes: [String: BatchResult] = [:]
        var totalInput = 0
        var totalOutput = 0
        var finalText = ""
        var lastFrame: CapturedFrame?

        func finish(_ text: String, stopped: Bool = false) -> AgentRunResult {
            AgentRunResult(
                finalText: text,
                requests: requestCount,
                actionsExecuted: actionCount,
                overlayCommands: overlayCount,
                inputTokens: totalInput,
                outputTokens: totalOutput,
                stopped: stopped,
                stepLimitReached: hitStepLimit,
                lastFrame: lastFrame
            )
        }

        if token.isCancelled { return finish("", stopped: true) }
        callbacks.onStatus(.capturing)
        debugLog("runner: capturing initial frame")
        var frame: CapturedFrame
        do {
            frame = try await driver.captureFrame(forceOneShot: false)
        } catch {
            throw error
        }
        lastFrame = frame
        debugLog("runner: initial frame ready")
        callbacks.onFrame?(frame)

        var userText = ""
        if !context.isEmpty {
            userText += "Earlier conversation in this session (text only; the screen may have changed, so verify with the attached screenshot):\n"
            for entry in context {
                userText += "\(entry.role): \(entry.text)\n"
            }
            userText += "\nCurrent request:\n"
        }
        userText += instruction

        history.append([
            "role": "user",
            "content": [
                ["type": "input_text", "text": userText],
                ["type": "input_image", "image_url": frame.dataURL, "detail": "original"]
            ]
        ])

        var stepBudget = maxSteps
        while true {
        while requestCount < stepBudget {
            if token.isCancelled { return finish("", stopped: true) }
            requestCount += 1
            callbacks.onStatus(.thinking)
            debugLog("runner: request \(requestCount) -> responses")
            let response = try await client.responses(
                input: Self.wireInput(history, deferredCallIDs: deferredCallIDs, executedPrefixes: executedPrefixes),
                instructions: AgentTools.instructions,
                tools: AgentTools.tools
            )
            debugLog("runner: response \(requestCount) received")
            if token.isCancelled { return finish("", stopped: true) }

            let (inputTokens, outputTokens) = AgentTools.usage(from: response)
            totalInput += inputTokens
            totalOutput += outputTokens
            callbacks.onUsage(inputTokens, outputTokens)

            let output = response["output"] as? [[String: Any]] ?? []
            history.append(contentsOf: output)

            let toolItems = output.filter {
                let type = $0["type"] as? String ?? ""
                return type == "computer_call" || type == "function_call"
            }
            if toolItems.isEmpty {
                finalText = AgentTools.extractOutputText(response, output: output)
                if finalText.isEmpty {
                    if let incomplete = response["incomplete_details"] as? [String: Any],
                       let reason = incomplete["reason"] as? String {
                        finalText = "The model response was incomplete (\(reason))."
                    } else {
                        finalText = "Done."
                    }
                }
                callbacks.onMessage(finalText)
                return finish(finalText)
            }

            // Follow-up user messages (the post-open screenshot) are appended
            // only after every call output of this turn: interleaving a user
            // message between a function_call and another call/output pair
            // breaks the API's pairing rules.
            var postOpen: (name: String, image: CapturedFrame?)?
            var replanReason: String?
            var executionNotes: [String] = []
            for item in toolItems {
                if token.isCancelled { return finish("", stopped: true) }
                let type = item["type"] as? String ?? ""
                if type == "computer_call" {
                    let callID = item["call_id"] as? String ?? ""
                    // All calls in this response were planned from the same screen.
                    // Keep call/output pairs, but never apply stale coordinates.
                    if let replanReason, let current = lastFrame {
                        deferredCallIDs.insert(callID)
                        // This output already carries the latest post-open image.
                        postOpen?.image = nil
                        let note = "Skipped computer_call \(callID) after \(replanReason). Re-plan from the latest screenshot."
                        callbacks.onAction(note)
                        executionNotes.append(note)
                        history.append([
                            "type": "computer_call_output",
                            "call_id": callID,
                            "output": [
                                "type": "computer_screenshot",
                                "image_url": current.dataURL,
                                "detail": "original"
                            ]
                        ])
                        continue
                    }
                    var actions = item["actions"] as? [[String: Any]] ?? []
                    if actions.isEmpty, let single = item["action"] as? [String: Any] {
                        actions = [single]
                    }
                    let safetyChecks = item["pending_safety_checks"] as? [[String: Any]] ?? []
                    if !safetyChecks.isEmpty {
                        let messages = safetyChecks.compactMap { $0["message"] as? String }
                        callbacks.onStatus(.waitingForConfirmation)
                        let approved: Bool
                        if let confirmSafety = callbacks.confirmSafety {
                            approved = await confirmSafety(messages.isEmpty ? ["The model requested confirmation before continuing."] : messages)
                        } else {
                            approved = false
                        }
                        if !approved || token.isCancelled {
                            return finish("Stopped at a safety check.", stopped: true)
                        }
                    }

                    let summary: String
                    if actions.isEmpty {
                        summary = "Checking the screen…"
                    } else {
                        let parts = actions.prefix(2).map { ActionExecutor.summarize($0) }
                        summary = "Acting: " + parts.joined(separator: ", ") + (actions.count > 2 ? "…" : "")
                    }
                    callbacks.onStatus(.acting(summary))
                    let mapping = (lastFrame ?? frame).mapping
                    let batch = try await driver.executeActions(actions, mapping: mapping, token: token) { line in
                        callbacks.onAction(line)
                    }
                    if batch.executed < actions.count {
                        executedPrefixes[callID] = batch
                        replanReason = batch.peeked ? "a thumbnail peek" : "a rejected action"
                        let note: String
                        if batch.peeked {
                            let remaining = actions.count - batch.executed - 1
                            let skipped = remaining > 0 ? " Skipped the last \(remaining) actions." : ""
                            note = "Previewed the selected display in \(callID) without clicking the desktop.\(skipped) Re-plan from the latest screenshot."
                        } else {
                            note = "Only the first \(batch.executed) of \(actions.count) actions ran in \(callID). The rest were discarded. Re-plan from the latest screenshot."
                        }
                        callbacks.onAction(note)
                        executionNotes.append(note)
                    }
                    actionCount += batch.executed
                    if token.isCancelled { return finish("", stopped: true) }

                    // Brief settle only: ScreenCaptureKit enumeration already
                    // adds ~200 ms before the shutter moment, so a long fixed
                    // wait here was pure dead time on every step.
                    await sleepMilliseconds(60)
                    if token.isCancelled { return finish("", stopped: true) }
                    let nextFrame = try await driver.captureFrame(forceOneShot: false)
                    lastFrame = nextFrame
                    frame = nextFrame
                    callbacks.onFrame?(nextFrame)

                    var outputItem: [String: Any] = [
                        "type": "computer_call_output",
                        "call_id": callID,
                        "output": [
                            "type": "computer_screenshot",
                            "image_url": nextFrame.dataURL,
                            "detail": "original"
                        ]
                    ]
                    if !safetyChecks.isEmpty {
                        outputItem["acknowledged_safety_checks"] = safetyChecks
                    }
                    history.append(outputItem)
                } else if type == "function_call" {
                    let callID = item["call_id"] as? String ?? ""
                    let name = item["name"] as? String ?? ""
                    let argumentsString = item["arguments"] as? String ?? "{}"
                    var outputString = ""
                    var openedApp: (name: String, completedAt: Date)?
                    if name == "skydive_open_app" {
                        let parsed = (try? JSONSerialization.jsonObject(with: Data(argumentsString.utf8))) as? [String: Any]
                        let appName = (parsed?["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        callbacks.onStatus(.acting("Opening \(appName)…"))
                        let result = await driver.openApp(name: appName)
                        outputString = compactJSONString(["ok": result.ok, "message": result.message])
                        callbacks.onAction("open_app: \(appName) -> \(result.message)")
                        if result.ok {
                            openedApp = (appName, Date())
                            replanReason = "opening \(appName)"
                            // Give the app a moment to come to the front
                            // before the follow-up screenshot below is taken
                            // (a failed lookup needs no such wait).
                            await sleepMilliseconds(600)
                            if token.isCancelled { return finish("", stopped: true) }
                        }
                    } else if name == "skydive_overlay" {
                        let parsed = (try? JSONSerialization.jsonObject(with: Data(argumentsString.utf8))) as? [String: Any]
                        let commands = parsed?["commands"] as? [String] ?? []
                        callbacks.onStatus(.acting("Annotating the screen…"))
                        let result = await driver.applyOverlay(commands: commands)
                        overlayCount += result.applied
                        var payload: [String: Any] = [
                            "ok": result.errors.isEmpty,
                            "applied": result.applied
                        ]
                        if !result.errors.isEmpty { payload["errors"] = result.errors }
                        outputString = compactJSONString(payload)
                        callbacks.onAction("overlay: \(commands.joined(separator: " | "))")
                    } else {
                        outputString = compactJSONString(["ok": false, "error": "unknown function \(name)"])
                    }
                    history.append([
                        "type": "function_call_output",
                        "call_id": callID,
                        "output": outputString
                    ])
                    // A function result alone leaves the model looking at a
                    // stale screenshot; attach the post-open screen so it can
                    // continue in the app immediately. If the screen cannot
                    // be captured at all, the model would keep planning
                    // against the pre-open screenshot while its clicks land
                    // on the newly opened app — stop instead of guessing.
                    if let openedApp {
                        // The frame must provably postdate the opening: a
                        // capture that *succeeds* with a cached pre-open
                        // image is as dangerous as a failed one, because
                        // the next clicks would land on the opened app.
                        var fresh: CapturedFrame?
                        for attempt in 0..<3 {
                            guard !token.isCancelled else { return finish("", stopped: true) }
                            if let candidate = try? await driver.captureFrame(forceOneShot: true),
                               Self.isPostOpenFrame(candidate, openedAt: openedApp.completedAt) {
                                fresh = candidate
                                break
                            }
                            if attempt < 2 { await sleepMilliseconds(300) }
                        }
                        guard let fresh else {
                            return finish("Opened \(openedApp.name), but no fresh screenshot of it could be captured, so I stopped before clicking anything.", stopped: true)
                        }
                        lastFrame = fresh
                        frame = fresh
                        callbacks.onFrame?(fresh)
                        postOpen = (openedApp.name, fresh)
                    }
                }
            }
            if let postOpen {
                var content = [["type": "input_text", "text": "Opened \(postOpen.name). Continue from the latest screenshot."]]
                if let image = postOpen.image {
                    content.append(["type": "input_image", "image_url": image.dataURL, "detail": "original"])
                }
                history.append(["role": "user", "content": content])
            }
            if !executionNotes.isEmpty {
                history.append(["role": "user", "content": executionNotes.joined(separator: "\n")])
            }
        }

            // Budget exhausted without a final answer: give the host a
            // chance to extend (the native client pauses on quota instead
            // of discarding the task). Default (CLI) keeps the old behavior.
            hitStepLimit = true
            if token.isCancelled { break }
            guard let onStepLimitReached = callbacks.onStepLimitReached else { break }
            callbacks.onStatus(.waitingForConfirmation)
            guard await onStepLimitReached(requestCount) else { break }
            hitStepLimit = false
            stepBudget += maxSteps
        }

        let text = finalText.isEmpty ? "Reached the maximum number of model steps without finishing." : finalText
        callbacks.onMessage(text)
        return finish(text)
    }

    /// A frame counts as post-open evidence only if it was captured after
    /// the app finished opening.
    static func isPostOpenFrame(_ frame: CapturedFrame, openedAt: Date) -> Bool {
        frame.capturedAt > openedAt
    }

    /// Builds the payload actually sent to the API from the full local history.
    ///
    /// Previously every request re-uploaded *every* screenshot taken so far
    /// (base64 JPEG, ~270 KB each at 1440px), so request size, upload time and
    /// image-token prefill grew quadratically with step count. Only the newest
    /// screenshots are decision-relevant, so older `computer_call` /
    /// `computer_call_output` pairs are collapsed into a one-line text summary
    /// of the actions that were executed. (Replacing a screenshot with a
    /// placeholder string is rejected by the API — the pair must go together.)
    static func wireInput(_ history: [[String: Any]], keepScreenshots: Int = 2, deferredCallIDs: Set<String> = [], executedPrefixes: [String: BatchResult] = [:]) -> [[String: Any]] {
        func isImageBearing(_ item: [String: Any]) -> Bool {
            if item["type"] as? String == "computer_call_output" { return true }
            if let content = item["content"] as? [[String: Any]] {
                return content.contains { $0["type"] as? String == "input_image" }
            }
            return false
        }
        let imageIndices = history.indices.filter { isImageBearing(history[$0]) }
        var dropped = Set<Int>()
        if imageIndices.count > keepScreenshots {
            dropped.formUnion(imageIndices.prefix(imageIndices.count - keepScreenshots))
        }
        // The computer tool rejects requests with more than one user-supplied
        // image ("Computer tool cannot use multiple image inputs"), e.g. the
        // initial screenshot plus the follow-up screenshot after
        // `skydive_open_app`. User images therefore keep only the newest one,
        // independent of the screenshot-pair budget above.
        let userImageIndices = history.indices.filter { index in
            let item = history[index]
            guard item["type"] as? String != "computer_call_output",
                  let content = item["content"] as? [[String: Any]] else { return false }
            return content.contains { $0["type"] as? String == "input_image" }
        }
        if userImageIndices.count > 1 {
            dropped.formUnion(userImageIndices.dropLast())
        }
        // A deferred output supersedes the user screenshot from before the
        // display change. Do not bring that older image back into the payload.
        if let lastDeferred = history.lastIndex(where: {
            $0["type"] as? String == "computer_call_output" && deferredCallIDs.contains($0["call_id"] as? String ?? "")
        }) {
            dropped.formUnion(userImageIndices.filter { $0 < lastDeferred })
        }
        guard !dropped.isEmpty else { return history }

        // Precompute which computer_calls lose their output, and how to summarize them.
        var droppedCallIDs = Set<String>()
        var summaries: [String: String] = [:]
        for item in history where item["type"] as? String == "computer_call" {
            let callID = item["call_id"] as? String ?? ""
            var actions = item["actions"] as? [[String: Any]] ?? []
            if actions.isEmpty, let single = item["action"] as? [String: Any] { actions = [single] }
            summaries[callID] = actions.prefix(executedPrefixes[callID]?.executed ?? actions.count).map { ActionExecutor.summarize($0) }.joined(separator: ", ")
        }
        for index in dropped where history[index]["type"] as? String == "computer_call_output" {
            droppedCallIDs.insert(history[index]["call_id"] as? String ?? "")
        }

        var result: [[String: Any]] = []
        for (index, item) in history.enumerated() {
            if let callID = item["call_id"] as? String,
               item["type"] as? String == "computer_call", droppedCallIDs.contains(callID) {
                continue
            }
            guard dropped.contains(index) else { result.append(item); continue }
            if item["type"] as? String == "computer_call_output" {
                let callID = item["call_id"] as? String ?? ""
                let text: String
                if deferredCallIDs.contains(callID) {
                    text = "[That step was NOT executed: the screen changed first, so it was skipped and re-planned from a fresh screenshot. Its screenshot is omitted; a newer screenshot follows.]"
                } else if let batch = executedPrefixes[callID], batch.peeked {
                    let prior = batch.executed > 0 ? "Executed \(summaries[callID] ?? ""), then " : ""
                    text = "[Earlier step: \(prior)previewed a display via its thumbnail. No further actions ran.]"
                } else if let batch = executedPrefixes[callID] {
                    let ran = batch.executed == 0 ? "No actions ran" : "PARTIALLY executed: " + (summaries[callID] ?? "")
                    text = "[Earlier step: \(ran). Remaining actions were discarded. A newer screenshot follows.]"
                } else {
                    text = "[Earlier step executed: \(summaries[callID] ?? "screenshot"). Its screenshot is omitted; a newer screenshot follows.]"
                }
                result.append([
                    "role": "user",
                    "content": [[
                        "type": "input_text",
                        "text": text
                    ]]
                ])
            } else if var content = item["content"] as? [[String: Any]] {
                var copy = item
                content.removeAll { $0["type"] as? String == "input_image" }
                copy["content"] = content
                result.append(copy)
            }
        }
        return result
    }
}
