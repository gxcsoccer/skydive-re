import Foundation
import CoreGraphics

protocol DesktopDriver {
    func captureFrame() async throws -> CapturedFrame
    func executeActions(
        _ actions: [[String: Any]],
        mapping: CoordinateMapping,
        token: CancellationToken,
        trace: @escaping (String) -> Void
    ) async throws
    func applyOverlay(commands: [String]) async -> (applied: Int, errors: [String])
}

struct AgentCallbacks {
    var onStatus: (AgentStatus) -> Void = { _ in }
    var onMessage: (String) -> Void = { _ in }
    var onAction: (String) -> Void = { _ in }
    var onUsage: (_ input: Int, _ output: Int) -> Void = { _, _ in }
    var onFrame: ((CapturedFrame) -> Void)? = nil
    var confirmSafety: (([String]) async -> Bool)? = nil
}

struct AgentRunResult {
    let finalText: String
    let requests: Int
    let actionsExecuted: Int
    let overlayCommands: Int
    let inputTokens: Int
    let outputTokens: Int
    let stopped: Bool
    let lastFrame: CapturedFrame?
}

final class AgentRunner {
    let client: OpenAIClient
    let config: Config
    let maxSteps: Int

    init(client: OpenAIClient, config: Config, maxSteps: Int? = nil) {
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
                lastFrame: lastFrame
            )
        }

        if token.isCancelled { return finish("", stopped: true) }
        callbacks.onStatus(.capturing)
        debugLog("runner: capturing initial frame")
        var frame: CapturedFrame
        do {
            frame = try await driver.captureFrame()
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

        while requestCount < maxSteps {
            if token.isCancelled { return finish("", stopped: true) }
            requestCount += 1
            callbacks.onStatus(.thinking)
            debugLog("runner: request \(requestCount) -> responses")
            let response = try await client.responses(
                input: history,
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

            for item in toolItems {
                if token.isCancelled { return finish("", stopped: true) }
                let type = item["type"] as? String ?? ""
                if type == "computer_call" {
                    let callID = item["call_id"] as? String ?? ""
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
                    try await driver.executeActions(actions, mapping: mapping, token: token) { line in
                        callbacks.onAction(line)
                    }
                    actionCount += actions.count
                    if token.isCancelled { return finish("", stopped: true) }

                    // Give the UI a brief moment to settle before taking the observation screenshot.
                    await sleepMilliseconds(220)
                    if token.isCancelled { return finish("", stopped: true) }
                    let nextFrame = try await driver.captureFrame()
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
                    if name == "skydive_overlay" {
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
                }
            }
        }

        let text = finalText.isEmpty ? "Reached the maximum number of model steps without finishing." : finalText
        callbacks.onMessage(text)
        return finish(text)
    }
}
