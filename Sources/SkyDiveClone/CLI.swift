import Foundation
import CoreGraphics
import ApplicationServices
import AVFoundation

enum CLI {
    static let version = "0.1.0"

    static let helpText = """
    skydive — a native macOS recreation of ChatGPT/Codex Skydive

    USAGE
      skydive                         Launch the floating macOS app
      skydive --task "..." [options]  Run one task headlessly on the real desktop
      skydive --doctor [--online]     Check API key, permissions, display, and model access
      skydive --capture PATH          Capture the primary display to a JPEG file
      skydive --mock-e2e              Run the real OpenAI computer-use loop against a mock desktop
      skydive --transcribe FILE.wav   Transcribe a WAV file with the configured model
      skydive --exec-actions JSON     Developer utility: execute raw computer actions on this Mac
      skydive --bench-capture [N]     Benchmark in-process screen capture latency
      skydive --selftest              Run offline unit checks (no network or permissions needed)
      skydive --help | --version

    TASK OPTIONS
      --max-steps N      Override the maximum number of model requests
      --save-frames DIR  Save every screenshot and updated frame to DIR for debugging
      --speed MODE       deliberate | balanced | fast
      --no-overlay       Do not show screen annotations in headless mode

    ENVIRONMENT / .env
      OPENAI_API_KEY              Required for live tasks
      SKYDIVE_MODEL               Default: gpt-6.1-terra
      SKYDIVE_REASONING           Default: low
      SKYDIVE_MAX_STEPS           Default: 24
      SKYDIVE_IMAGE_MAX_WIDTH     Default: 1440
      SKYDIVE_JPEG_QUALITY        Default: 0.72
      SKYDIVE_ACTION_SPEED        deliberate | balanced | fast (default: balanced)
      SKYDIVE_SPEAK               0 to disable spoken replies in the app
      HTTPS_PROXY / SKYDIVE_PROXY Optional HTTP proxy if the system proxy is not enough
    """

    static func isCLIMode(_ arguments: [String]) -> Bool {
        arguments.contains { arg in
            ["--help", "-h", "--version", "--doctor", "--capture", "--mock-e2e", "--selftest",
             "--transcribe", "--task", "--exec-actions", "--bench-capture"].contains(arg)
        }
    }

    static func run(arguments: [String]) async -> Int32 {
        if arguments.contains("--help") || arguments.contains("-h") {
            print(helpText)
            return 0
        }
        if arguments.contains("--version") {
            print("skydive \(version)")
            return 0
        }
        do {
            if arguments.contains("--selftest") {
                return try await runSelfTest()
            }
            if arguments.contains("--doctor") {
                return try await runDoctor(online: arguments.contains("--online"))
            }
            if let index = arguments.firstIndex(of: "--capture") {
                return try await runCapture(arguments: arguments, index: index)
            }
            if let index = arguments.firstIndex(of: "--bench-capture") {
                return try await runBenchCapture(arguments: arguments, index: index)
            }
            if arguments.contains("--mock-e2e") {
                return try await runMockE2E(arguments: arguments)
            }
            if let index = arguments.firstIndex(of: "--transcribe") {
                return try await runTranscribe(arguments: arguments, index: index)
            }
            if let index = arguments.firstIndex(of: "--exec-actions") {
                return try await runRawActions(arguments: arguments, index: index)
            }
            if let index = arguments.firstIndex(of: "--task") {
                return try await runTask(arguments: arguments, index: index)
            }
            print(helpText)
            return 0
        } catch {
            stderrLine("error: \(error.localizedDescription)")
            return 1
        }
    }

    private static func value(after flag: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }

    // MARK: - Doctor

    private static func runDoctor(online: Bool) async throws -> Int32 {
        let config = try Config.load(requireKey: false)
        print("SkyDive Clone doctor")
        print("  version:              \(version)")
        print("  .env file:            \(config.envFile ?? "not found")")
        print("  API key configured:   \(config.apiKey.isEmpty ? "NO" : "yes")")
        print("  base URL:             \(config.baseURL.absoluteString)")
        print("  model:                \(config.model)")
        print("  reasoning effort:     \(config.reasoningEffort)")
        print("  transcribe model:     \(config.transcribeModel)")
        print("  action speed:         \(config.actionSpeed.rawValue)")
        print("  proxy override:       \(config.proxyURL ?? "using macOS system proxy settings")")
        print("  screen permission:    \(ScreenCaptureService.isPreflightAuthorized ? "yes" : "NO")")
        print("  accessibility:        \(ActionExecutor.isAccessibilityTrusted ? "yes" : "NO")")
        let micStatus: String
        switch VoiceInputService.authorizationStatus {
        case .authorized: micStatus = "yes"
        case .notDetermined: micStatus = "not requested yet"
        case .denied: micStatus = "DENIED"
        case .restricted: micStatus = "restricted"
        @unknown default: micStatus = "unknown"
        }
        print("  microphone:           \(micStatus)")
        print("  displays:             \(CGGetActiveDisplayList(8, nil, nil) == .success ? "available" : "unknown")")
        print("  main display:         \(Int(CGDisplayBounds(CGMainDisplayID()).width))x\(Int(CGDisplayBounds(CGMainDisplayID()).height)) pt")

        if ScreenCaptureService.isPreflightAuthorized {
            do {
                let frame = try await ScreenCaptureService().capturePrimaryDisplay(
                    maxWidth: config.imageMaxWidth,
                    quality: config.jpegQuality
                )
                print("  capture smoke test:   ok (\(frame.imageWidth)x\(frame.imageHeight), \(frame.data.count) bytes JPEG)")
            } catch {
                print("  capture smoke test:   FAILED — \(error.localizedDescription)")
            }
        }

        if online {
            guard !config.apiKey.isEmpty else {
                throw SkydiveError.message("OPENAI_API_KEY is not configured")
            }
            let client = OpenAIClient(config: config)
            let ids = try await client.listModelIDs()
            let hasModel = ids.contains(config.model)
            print("  online API check:     ok (\(ids.count) models; \(config.model) \(hasModel ? "available" : "NOT LISTED"))")
        }
        return 0
    }

    // MARK: - Capture

    private static func runCapture(arguments: [String], index: Int) async throws -> Int32 {
        guard index + 1 < arguments.count else {
            throw SkydiveError.message("--capture needs an output path")
        }
        let path = arguments[index + 1]
        let config = try Config.load(requireKey: false)
        let frame = try await ScreenCaptureService().capturePrimaryDisplay(
            maxWidth: config.imageMaxWidth,
            quality: config.jpegQuality
        )
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try ScreenCaptureService.saveJPEG(frame, to: url)
        print("saved \(url.path) \(frame.imageWidth)x\(frame.imageHeight) \(frame.data.count) bytes mapping=\(frame.mapping)")
        return 0
    }

    // MARK: - Bench capture

    /// Captures N frames in one process and reports per-frame latency.
    /// Used to A/B capture implementations (one-shot vs streaming) fairly,
    /// since a fresh process per capture hides warm-up effects.
    private static func runBenchCapture(arguments: [String], index: Int) async throws -> Int32 {
        let count = max(1, (index + 1 < arguments.count ? Int(arguments[index + 1]) : nil) ?? 10)
        let config = try Config.load(requireKey: false)
        let service = ScreenCaptureService()
        var times: [Double] = []
        for i in 0..<count {
            let start = Date()
            let frame = try await service.capturePrimaryDisplay(maxWidth: config.imageMaxWidth, quality: config.jpegQuality)
            let ms = Date().timeIntervalSince(start) * 1000
            times.append(ms)
            print(String(format: "frame %d: %.1f ms (%dx%d, %d bytes)", i + 1, ms, frame.imageWidth, frame.imageHeight, frame.data.count))
        }
        let sorted = times.sorted()
        let avg = times.reduce(0, +) / Double(max(1, times.count))
        let p50 = sorted[sorted.count / 2]
        print(String(format: "bench-capture: n=%d avg=%.1f ms p50=%.1f ms first=%.1f ms", times.count, avg, p50, times.first ?? 0))
        let stats = service.streamStats()
        if stats.received > 0 {
            print("stream: received=\(stats.received) served=\(stats.served) changed=\(stats.changed) (continuous SCStream pipeline)")
        }
        return 0
    }

    // MARK: - Transcribe

    private static func runTranscribe(arguments: [String], index: Int) async throws -> Int32 {
        guard index + 1 < arguments.count else {
            throw SkydiveError.message("--transcribe needs a WAV path")
        }
        let config = try Config.load()
        let data = try Data(contentsOf: URL(fileURLWithPath: arguments[index + 1]))
        let client = OpenAIClient(config: config)
        let text = try await client.transcribe(wavData: data)
        print(text)
        return 0
    }

    // MARK: - Raw action runner (developer / verification utility)

    private static func runRawActions(arguments: [String], index: Int) async throws -> Int32 {
        guard index + 1 < arguments.count else {
            throw SkydiveError.message("--exec-actions needs a JSON array or a path to a JSON file")
        }
        let raw = arguments[index + 1]
        let data: Data
        if FileManager.default.fileExists(atPath: raw) {
            data = try Data(contentsOf: URL(fileURLWithPath: raw))
        } else {
            data = Data(raw.utf8)
        }
        guard let actions = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw SkydiveError.message("--exec-actions expects a JSON array of action objects")
        }
        let config = try Config.load(requireKey: false)
        guard ScreenCaptureService.isPreflightAuthorized else {
            throw SkydiveError.message("Screen Recording permission is missing for this process.")
        }
        let frame = try await ScreenCaptureService().capturePrimaryDisplay(
            maxWidth: config.imageMaxWidth,
            quality: config.jpegQuality
        )
        print("mapping image=\(frame.imageWidth)x\(frame.imageHeight) display=\(frame.displayFrame)")
        let speed = ActionSpeed(rawValue: value(after: "--speed", in: arguments) ?? "") ?? config.actionSpeed
        let executor = ActionExecutor()
        let token = CancellationToken()
        defer { executor.releaseAll() }
        let executed = try executor.execute(actions: actions, mapping: frame.mapping, speed: speed, token: token) { line in
            print(line)
        }
        guard executed == actions.count else {
            throw SkydiveError.message("Executed only \(executed) of \(actions.count) actions.")
        }
        return 0
    }

    // MARK: - Mock E2E

    static func runMockE2E(arguments: [String]) async throws -> Int32 {
        let config = try Config.load()
        let fixtureDir = ["Tests/Fixtures", "fixtures", "analysis/fixtures"]
            .map { URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent($0) }
            .first { FileManager.default.fileExists(atPath: $0.appendingPathComponent("mock-closed.jpg").path) }
        guard let fixtureDir else {
            throw SkydiveError.message("mock fixtures not found (expected Tests/Fixtures/mock-closed.jpg and mock-open.jpg)")
        }
        let driver = try MockDesktopDriver(
            closedPath: fixtureDir.appendingPathComponent("mock-closed.jpg").path,
            openPath: fixtureDir.appendingPathComponent("mock-open.jpg").path
        )
        let client = OpenAIClient(config: config)
        let runner = AgentRunner(client: client, config: config, maxSteps: 8)
        let token = CancellationToken()
        var callbacks = AgentCallbacks()
        callbacks.onStatus = { status in print("status: \(status.text)") }
        callbacks.onAction = { line in print("  action: \(line)") }
        callbacks.onMessage = { text in print("message: \(text)") }
        callbacks.onUsage = { input, output in print("usage: in=\(input) out=\(output)") }
        callbacks.confirmSafety = { _ in false }
        let result = try await runner.run(
            instruction: "Open 'Show pickup details' and report the locker and pickup code. Use computer actions. Do not ask for confirmation.",
            context: [],
            driver: driver,
            token: token,
            callbacks: callbacks
        )
        print("--- result ---")
        print("requests=\(result.requests) actions=\(result.actionsExecuted) opened=\(driver.isOpen)")
        print("final=\(result.finalText)")
        guard driver.isOpen else {
            throw SkydiveError.message("mock desktop was never opened by the model's actions")
        }
        guard result.finalText.contains("6249") else {
            throw SkydiveError.message("final answer did not include the pickup code 6249")
        }
        print("MOCK E2E PASS")
        return 0
    }

    static func runTask(arguments: [String], index: Int) async throws -> Int32 {
        guard index + 1 < arguments.count, !arguments[index + 1].hasPrefix("--") else {
            throw SkydiveError.message("--task needs an instruction string")
        }
        let instruction = arguments[index + 1]
        let config = try Config.load()
        guard ScreenCaptureService.isPreflightAuthorized else {
            throw SkydiveError.message("Screen Recording permission is missing for this process.")
        }
        guard ActionExecutor.isAccessibilityTrusted else {
            throw SkydiveError.message("Accessibility permission is missing for this process.")
        }
        let maxSteps = Int(value(after: "--max-steps", in: arguments) ?? "") ?? config.maxSteps
        let speed = ActionSpeed(rawValue: value(after: "--speed", in: arguments) ?? "") ?? config.actionSpeed
        let saveFramesDirectory: URL? = value(after: "--save-frames", in: arguments).map {
            URL(fileURLWithPath: $0, relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)).standardizedFileURL
        }

        let executor = ActionExecutor()
        let capture = ScreenCaptureService()
        let driver = RealDesktopDriver(
            captureService: capture,
            executor: executor,
            overlay: nil,
            imageMaxWidth: config.imageMaxWidth,
            jpegQuality: config.jpegQuality,
            speed: speed,
            saveFramesDirectory: saveFramesDirectory,
            multiDisplayEnabled: config.multiDisplayEnabled
        )
        let client = OpenAIClient(config: config)
        let runner = AgentRunner(client: client, config: config, maxSteps: maxSteps)
        let token = CancellationToken()

        signal(SIGINT, SIG_IGN)
        let signalSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        signalSource.setEventHandler {
            token.cancel()
            executor.releaseAll()
        }
        signalSource.resume()
        defer {
            signalSource.cancel()
            executor.releaseAll()
        }

        var callbacks = AgentCallbacks()
        callbacks.onStatus = { status in print("status: \(status.text)") }
        callbacks.onAction = { line in print("  \(line)") }
        callbacks.onMessage = { text in print("message: \(text)") }
        callbacks.onUsage = { input, output in print("usage: in=\(input) out=\(output)") }
        callbacks.confirmSafety = { messages in
            print("SAFETY CHECK: \(messages.joined(separator: " | "))")
            if ProcessInfo.processInfo.environment["SKYDIVE_AUTO_CONFIRM"] == "1" { return true }
            guard isatty(STDIN_FILENO) != 0 else {
                print("Non-interactive stdin: declining safety check. Set SKYDIVE_AUTO_CONFIRM=1 to accept.")
                return false
            }
            print("Continue? [y/N] ", terminator: "")
            let answer = readLine()?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            return answer == "y" || answer == "yes"
        }
        print("task: \(instruction)")
        print("model: \(config.model)  reasoning: \(config.reasoningEffort)  speed: \(speed.rawValue)  max-steps: \(maxSteps)")

        let result = try await runner.run(
            instruction: instruction,
            context: [],
            driver: driver,
            token: token,
            callbacks: callbacks
        )
        print("--- result ---")
        print("requests=\(result.requests) actions=\(result.actionsExecuted) overlay=\(result.overlayCommands) input_tokens=\(result.inputTokens) output_tokens=\(result.outputTokens) stopped=\(result.stopped)")
        print("final=\(result.finalText)")
        return (result.stopped || result.finalText.isEmpty) ? 1 : 0
    }

    // MARK: - Self test

    static func runSelfTest() async throws -> Int32 {
        var passed = 0
        func check(_ condition: @autoclosure () -> Bool, _ name: String) throws {
            guard condition() else { throw SkydiveError.message("selftest failed: \(name)") }
            passed += 1
            print("  ok  \(name)")
        }

        // .env parsing
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("skydive-env-\(UUID().uuidString)")
        try "export FOO=bar\n# comment\nQUOTED=\"hello world\"\n".write(to: temp, atomically: true, encoding: .utf8)
        let parsed = try loadEnvFile(at: temp)
        try check(parsed["FOO"] == "bar" && parsed["QUOTED"] == "hello world", "env file parser")
        try? FileManager.default.removeItem(at: temp)

        // Coordinate mapping
        let mapping = CoordinateMapping(
            imageWidth: 1200, imageHeight: 800,
            displayFrame: CGRect(x: 0, y: 0, width: 1920, height: 1280)
        )
        let screen = mapping.toScreenPoint(x: 600, y: 400)
        try check(abs(screen.x - 960) < 0.01 && abs(screen.y - 640) < 0.01, "picture-to-screen coordinate mapping")

        // Keyboard normalization
        let combo = KeyboardMap.normalize(keys: ["CMD", "SHIFT", "T"])
        try check(combo?.keyCode == 17 && combo?.flags.contains(.maskCommand) == true && combo?.flags.contains(.maskShift) == true, "keyboard shortcut normalization")
        try check(KeyboardMap.normalize(keys: ["ENTER"])?.keyCode == 36, "enter key mapping")
        try check(KeyboardMap.normalize(keys: ["CMD+SPACE"])?.keyCode == 49, "joined shortcut string parsing")

        // Action summaries
        try check(ActionExecutor.summarize(["type": "click", "x": 10, "y": 20, "button": "left"]).contains("10"),
                  "action summary")

        // Drawing command parser
        if case .annotation(let circle) = try DrawingCommandParser.parse("circle 420,310,70 blue width 6 id ring") {
            try check(circle.kind == .circle && circle.points.count == 2 && abs(circle.points[1].x - 70) < 0.01 && circle.id == "ring", "drawing circle parser")
        } else {
            throw SkydiveError.message("selftest failed: drawing circle parser")
        }
        if case .annotation(let label) = try DrawingCommandParser.parse(#"label 500,280 style headline emphasized : Click here"#) {
            try check(label.text == "Click here" && label.emphasized && label.fontSize == 20, "drawing label parser")
        } else {
            throw SkydiveError.message("selftest failed: drawing label parser")
        }
        if case .clear = try DrawingCommandParser.parse("clear") {
            passed += 1
            print("  ok  drawing clear parser")
        } else {
            throw SkydiveError.message("selftest failed: drawing clear parser")
        }
        if case .remove(let id) = try DrawingCommandParser.parse("remove ring") {
            try check(id == "ring", "drawing remove parser")
        } else {
            throw SkydiveError.message("selftest failed: drawing remove parser")
        }
        do {
            _ = try DrawingCommandParser.parse("circle 1,2,3 orange banana")
            throw SkydiveError.message("selftest failed: invalid drawing command was accepted")
        } catch let error as SkydiveError where error.localizedDescription.contains("unexpected drawing argument") {
            passed += 1
            print("  ok  invalid drawing command rejected")
        }

        // Multi-display composite layout math
        let layout = CompositeDisplayLayout(
            compositeWidth: 1440, compositeHeight: 931 + 120,
            activeIndex: 0,
            activeRect: CGRect(x: 0, y: 0, width: 1440, height: 931),
            thumbnailRects: [CGRect(x: 0, y: 931, width: 720, height: 120), CGRect(x: 720, y: 931, width: 720, height: 120)],
            displays: [
                CompositeDisplayLayout.DisplayInfo(displayID: 1, displayFrame: CGRect(x: 0, y: 0, width: 1728, height: 1117), imageWidth: 1440, imageHeight: 931),
                CompositeDisplayLayout.DisplayInfo(displayID: 2, displayFrame: CGRect(x: 1728, y: 0, width: 1920, height: 1080), imageWidth: 1440, imageHeight: 810)
            ]
        )
        if case .active(let point) = layout.hitTest(x: 720, y: 465) {
            let screen = layout.activeScreenPoint(imagePoint: point)
            try check(abs(screen.x - 864) < 1 && abs(screen.y - 558) < 2, "composite active hit maps to screen point")
        } else { throw SkydiveError.message("selftest failed: composite active hit") }
        if case .thumbnail(let index) = layout.hitTest(x: 800, y: 990) {
            try check(index == 1, "composite thumbnail hit selects display")
        } else { throw SkydiveError.message("selftest failed: composite thumbnail hit") }

        // Multi-display drag translation: object-format points inside the
        // large view are remapped to real-display image coordinates; a path
        // starting on or crossing the thumbnail strip must never execute
        // against the real desktop with composite coordinates.
        let dictDrag: [[String: Any]] = [["type": "drag", "path": [["x": 720, "y": 465], ["x": 730, "y": 470]]]]
        let translatedDict = RealDesktopDriver.translate(dictDrag, layout: layout)
        if let path = translatedDict.actions.first?["path"] as? [[String: Any]], path.count == 2,
           let px = path[0]["x"] as? Double, let py = path[0]["y"] as? Double {
            // Active display image is 1440x931 while the composite active
            // rect is the same size, so points pass through unchanged here.
            try check(abs(px - 720) < 0.5 && abs(py - 465) < 0.5 && translatedDict.peekedDisplayID == nil, "dict drag inside active view is translated")
        } else { throw SkydiveError.message("selftest failed: dict drag translation") }
        let stripDrag: [[String: Any]] = [["type": "drag", "path": [["x": 100, "y": 100], ["x": 100, "y": 1000]]]]
        try check(RealDesktopDriver.translate(stripDrag, layout: layout).actions.isEmpty, "dict drag crossing thumbnail strip is dropped")
        let thumbDrag: [[String: Any]] = [["type": "drag", "path": [["x": 800, "y": 990], ["x": 810, "y": 995]]]]
        let peeked = RealDesktopDriver.translate(thumbDrag, layout: layout)
        try check(peeked.actions.isEmpty && peeked.peekedDisplayID == 2, "dict drag starting on thumbnail peeks instead of dragging")
        let arrayDrag: [[String: Any]] = [["type": "drag", "path": [[720, 465], [730, 470]]]]
        try check(RealDesktopDriver.translate(arrayDrag, layout: layout).actions.count == 1, "array drag inside active view still passes")
        // A drag that also carries x/y keys must have its path verified,
        // not just the x/y rewritten; string coordinates parse (the
        // executor accepts them), so they must be verified too; and a
        // drag with any unverifiable point must be dropped, never passed
        // through with composite coordinates.
        let xyDrag: [[String: Any]] = [["type": "drag", "x": 100, "y": 100, "path": [["x": 100, "y": 100], ["x": 100, "y": 1000]]]]
        try check(RealDesktopDriver.translate(xyDrag, layout: layout).actions.isEmpty, "drag carrying x/y crossing strip is dropped via path")
        let stringDrag: [[String: Any]] = [["type": "drag", "path": [["x": "100", "y": "100"], ["x": "100", "y": "1000"]]]]
        try check(RealDesktopDriver.translate(stringDrag, layout: layout).actions.isEmpty, "string-coordinate drag crossing strip is dropped")
        let brokenDrag: [[String: Any]] = [["type": "drag", "path": [["x": 100, "y": 100], ["x": "east", "y": 200]]]]
        try check(RealDesktopDriver.translate(brokenDrag, layout: layout).actions.isEmpty, "drag with unverifiable point is dropped")

        // Deferred (skipped) computer calls must not be summarized to the
        // model as executed when history is pruned.
        let deferredHistory: [[String: Any]] = [
            ["role": "user", "content": [["type": "input_text", "text": "task"], ["type": "input_image", "image_url": "data:image/jpeg;base64,AAA", "detail": "original"]]],
            ["type": "computer_call", "call_id": "c1", "actions": [["type": "click", "x": 1, "y": 2], ["type": "type", "text": "discarded-tail"]]],
            ["type": "computer_call_output", "call_id": "c1", "output": ["type": "computer_screenshot", "image_url": "data:image/jpeg;base64,BBB", "detail": "original"]],
            ["type": "computer_call", "call_id": "c2", "actions": [["type": "click", "x": 3, "y": 4]]],
            ["type": "computer_call_output", "call_id": "c2", "output": ["type": "computer_screenshot", "image_url": "data:image/jpeg;base64,CCC", "detail": "original"]],
            ["type": "computer_call", "call_id": "c3", "actions": [["type": "click", "x": 5, "y": 6]]],
            ["type": "computer_call_output", "call_id": "c3", "output": ["type": "computer_screenshot", "image_url": "data:image/jpeg;base64,DDD", "detail": "original"]]
        ]
        let deferredWire = AgentRunner.wireInput(deferredHistory, deferredCallIDs: ["c1"])
        let deferredTexts = deferredWire.compactMap { item -> String? in
            guard let content = item["content"] as? [[String: Any]] else { return nil }
            return content.first?["text"] as? String
        }
        try check(deferredTexts.contains { $0.contains("NOT executed") }, "deferred call prunes to NOT executed summary")
        try check(!deferredTexts.contains { $0.contains("Earlier step executed: click") && $0.contains("1") }, "deferred call is never summarized as executed")

        // A starts during the handshake and remains local until its silence.
        // Only B can enter the socket, so a delayed realtime A cannot claim B.
        let handoff = VoiceActivityDetector(sampleRate: 1000)
        try check(!handoff.shouldStream(realtimeReady: false), "handshake audio stays local")
        _ = handoff.process(samples: Array(repeating: 0.3, count: 500), timestamp: 1)
        try check(!handoff.shouldStream(realtimeReady: true), "ready does not split local speech A")
        let localA = handoff.process(samples: Array(repeating: 0, count: 900), timestamp: 1.9)
        try check(localA != nil && handoff.shouldStream(realtimeReady: true), "only speech B goes to realtime")
        try check(!handoff.shouldStream(realtimeReady: false), "disconnect restores local route")
        let mic = VoiceInputService()
        mic.setPaused(true)
        mic.prepareForTap(sampleRate: 48000)
        try check(mic.isPausedForTap, "opening the mic while busy preserves pause")
        mic.setPaused(false)
        try check(!mic.isPausedForTap, "task completion resumes audio")

        var ledger = SpeechClaimLedger()
        let t0 = Date()
        try check(ledger.claim("vad:7", now: t0), "claim ledger accepts first delivery of an utterance")
        try check(!ledger.claim("vad:7", now: t0.addingTimeInterval(2)), "claim ledger drops a repeated delivery")
        try check(ledger.claim("vad:8", now: t0.addingTimeInterval(3)), "claim ledger accepts the next utterance (a deliberate repeat)")
        try check(ledger.claim("vad:7", now: t0.addingTimeInterval(120)), "claim ledger forgets old claims")

        // A safety-dropped action ends the batch: later actions were
        // planned assuming it happened.
        let batchAfterDrop: [[String: Any]] = [
            ["type": "click", "x": 100, "y": 100],
            ["type": "drag", "path": [["x": 100, "y": 100], ["x": 100, "y": 1000]]],
            ["type": "type", "text": "should never be typed"]
        ]
        let truncated = RealDesktopDriver.translate(batchAfterDrop, layout: layout)
        try check(truncated.actions.count == 1 && (truncated.actions.first?["type"] as? String) == "click", "batch stops at the first safety-dropped action")

        // Partially executed batches prune to a PARTIALLY summary.
        let partialWire = AgentRunner.wireInput(deferredHistory, executedPrefixes: ["c1": BatchResult(executed: 1)])
        let partialTexts = partialWire.compactMap { item -> String? in
            guard let content = item["content"] as? [[String: Any]] else { return nil }
            return content.first?["text"] as? String
        }
        try check(partialTexts.contains { $0.contains("PARTIALLY executed") }, "partially executed call prunes to PARTIALLY summary")

        try check(!partialTexts.contains { $0.contains("discarded-tail") }, "partial history excludes unexecuted actions")
        let executor = ActionExecutor()
        let invalid: [[String: Any]] = [
            ["type": "click", "x": 1], ["type": "keypress", "keys": ["UNSUPPORTED_KEY"]],
            ["type": "drag", "path": [[1, 2]]], ["type": "type"], ["type": "unknown"]
        ]
        for action in invalid {
            let count = try executor.execute(actions: [["type": "screenshot"], action, ["type": "screenshot"]],
                                             mapping: mapping, speed: .balanced, token: CancellationToken()) { _ in }
            try check(count == 1, "execution stops and counts only the valid prefix before " + (action["type"] as? String ?? ""))
        }

        // A post-open screenshot only counts if it postdates the opening.
        let openTime = Date()
        let staleFrame = CapturedFrame(data: Data(), imageWidth: 10, imageHeight: 10, displayFrame: .zero, displayID: 1, capturedAt: openTime.addingTimeInterval(-0.1))
        let freshFrame = CapturedFrame(data: Data(), imageWidth: 10, imageHeight: 10, displayFrame: .zero, displayID: 1, capturedAt: openTime.addingTimeInterval(0.4))
        try check(!AgentRunner.isPostOpenFrame(staleFrame, openedAt: openTime), "cached pre-open frame is rejected after open_app")
        try check(AgentRunner.isPostOpenFrame(freshFrame, openedAt: openTime), "frame captured after opening is accepted")

        // Drive the real runner with multiple tool calls in one response.
        final class Scenario: AgentResponses, DesktopDriver {
            var calls = 0
            var captures: [Bool] = []
            var inputs: [[[String: Any]]] = []
            var opening = false
            var includeSecond = true
            var duringOpen = Date.distantPast
            func responses(input: [[String: Any]], instructions: String, tools: [[String: Any]]) async throws -> [String: Any] {
                inputs.append(input)
                guard inputs.count == 1 else { return ["output_text": "done"] }
                let first: [String: Any] = opening
                    ? ["type": "function_call", "name": "skydive_open_app", "call_id": "a", "arguments": #"{"name":"App"}"#]
                    : ["type": "computer_call", "call_id": "a", "actions": [["type": "click", "x": 10, "y": 900]]]
                let second: [String: Any] = ["type": "computer_call", "call_id": "b", "actions": [["type": "click", "x": 10, "y": 20]]]
                return ["output": includeSecond ? [first, second] : [first]]
            }
            func captureFrame(forceOneShot: Bool) async throws -> CapturedFrame {
                captures.append(forceOneShot)
                return CapturedFrame(data: Data(), imageWidth: 100, imageHeight: 100, displayFrame: .zero,
                                     displayID: 1, capturedAt: opening && captures.count == 2 ? duringOpen : Date())
            }
            func executeActions(_ actions: [[String: Any]], mapping: CoordinateMapping, token: CancellationToken,
                                trace: @escaping (String) -> Void) async throws -> BatchResult {
                calls += 1
                return BatchResult(executed: 0, peeked: true)
            }
            func applyOverlay(commands: [String]) async -> (applied: Int, errors: [String]) { (0, []) }
            func openApp(name: String) async -> (ok: Bool, message: String) {
                duringOpen = Date()
                await sleepMilliseconds(5)
                return (true, "opened")
            }
        }
        for opening in [false, true] {
            let scenario = Scenario()
            scenario.opening = opening
            let runner = AgentRunner(client: scenario, config: try Config.load(requireKey: false), maxSteps: 2)
            let result = try await runner.run(instruction: "test", context: [], driver: scenario,
                                              token: CancellationToken(), callbacks: AgentCallbacks())
            try check(!result.stopped && scenario.calls == (opening ? 0 : 1) && result.actionsExecuted == 0,
                      opening ? "open defers stale click" : "peek defers later calls in the same response")
            if opening {
                try check(scenario.captures == [false, true, true], "open bypasses stream and rejects during-launch frame")
            }
            let reply = scenario.inputs.last ?? []
            if opening {
                let images = reply.compactMap { $0["content"] as? [[String: Any]] }.flatMap { $0 }
                try check(!images.contains { $0["type"] as? String == "input_image" },
                          "post-open screenshot travels only in the deferred computer output")
            } else {
                let notes = reply.compactMap { $0["content"] as? String }.joined()
                try check(notes.contains("Previewed") && !notes.contains("first 0"), "peek is acknowledged as a preview")
            }
            try check(reply.contains { $0["type"] as? String == "computer_call_output" && $0["call_id"] as? String == "b" }
                      && reply.contains { ($0["content"] as? String)?.contains("Skipped computer_call b") == true },
                      "deferred call has an output and immediate re-plan notice")
        }

        let openOnly = Scenario()
        openOnly.opening = true
        openOnly.includeSecond = false
        let configForRunner = try Config.load(requireKey: false)
        let openRunner = AgentRunner(client: openOnly, config: configForRunner, maxSteps: 2)
        let opened = try await openRunner.run(instruction: "open", context: [], driver: openOnly,
                                              token: CancellationToken(), callbacks: AgentCallbacks())
        let openImages = (openOnly.inputs.last ?? []).compactMap { $0["content"] as? [[String: Any]] }.flatMap { $0 }
        try check(opened.completed && openImages.filter { $0["type"] as? String == "input_image" }.count == 1,
                  "standalone open retains its new screenshot")
        let limited = Scenario()
        let budgetRunner = AgentRunner(client: limited, config: configForRunner, maxSteps: 1)
        let stopped = try await budgetRunner.run(instruction: "stop", context: [], driver: limited,
                                                 token: CancellationToken(), callbacks: AgentCallbacks(onStepLimitReached: { _ in false }))
        try check(stopped.stepLimitReached && !stopped.completed && !stopped.finalText.isEmpty,
                  "declining more steps suppresses completion and speech despite a nonempty reply")

        // Composite builder over synthetic frames (multi-display path)
        func syntheticFrame(id: CGDirectDisplayID, frame: CGRect, red: CGFloat) -> CapturedFrame? {
            guard let ctx = CGContext(data: nil, width: 400, height: 300, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            ctx.setFillColor(CGColor(red: red, green: 0.4, blue: 0.6, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 400, height: 300))
            guard let image = ctx.makeImage(), let jpeg = ScreenCaptureService.jpegData(from: image, quality: 0.8) else { return nil }
            return CapturedFrame(data: jpeg, imageWidth: 400, imageHeight: 300, displayFrame: frame, displayID: id, capturedAt: Date())
        }
        if let f1 = syntheticFrame(id: 1, frame: CGRect(x: 0, y: 0, width: 800, height: 600), red: 0.9),
           let f2 = syntheticFrame(id: 2, frame: CGRect(x: 800, y: 0, width: 800, height: 600), red: 0.2),
           let composite = RealDesktopDriver.makeComposite(frames: [f1, f2], activeDisplayID: 2) {
            let low = RealDesktopDriver.makeComposite(frames: [f1, f2], activeDisplayID: 2, quality: 0.2)
            try check(low != nil && low?.data != composite.data, "composite JPEG honors quality")
            try check(composite.imageWidth == 400 && composite.imageHeight > 300 && composite.compositeLayout != nil, "composite builder produces laid-out frame")
            try check(composite.compositeLayout?.activeDisplayID == 2, "composite builder honors requested display without mouse tracking")
        }

        // wireInput must never send more than one user image (computer tool rejects it)
        let multiImageHistory: [[String: Any]] = [
            ["role": "user", "content": [["type": "input_text", "text": "task"], ["type": "input_image", "image_url": "data:image/jpeg;base64,AAA", "detail": "original"]]],
            ["type": "function_call", "call_id": "f1", "name": "skydive_open_app", "arguments": "{}"],
            ["type": "function_call_output", "call_id": "f1", "output": "{}"],
            ["role": "user", "content": [["type": "input_text", "text": "after open"], ["type": "input_image", "image_url": "data:image/jpeg;base64,BBB", "detail": "original"]]]
        ]
        let wire = AgentRunner.wireInput(multiImageHistory)
        let userImageCount = wire.filter { item in
            guard let content = item["content"] as? [[String: Any]] else { return false }
            return content.contains { $0["type"] as? String == "input_image" }
        }.count
        try check(userImageCount == 1, "wireInput keeps at most one user image")

        // App lookup used by skydive_open_app
        try check(RealDesktopDriver.findApplication(named: "Calculator") != nil, "app lookup finds Calculator")
        try check(RealDesktopDriver.findApplication(named: "Activity Monitor") != nil, "app lookup finds Activity Monitor in Utilities")
        try check(RealDesktopDriver.findApplication(named: "System Information") != nil, "app lookup finds System Information in Utilities")
        try check(RealDesktopDriver.findApplication(named: "Finder") != nil, "app lookup finds Finder in CoreServices")
        try check(AgentTools.tools.contains { ($0["name"] as? String) == "skydive_open_app" }, "open_app tool is registered")

        // Synthetic-event marker (takeover monitor must never eat its own input)
        if let probe = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: CGPoint(x: 1, y: 2), mouseButton: .left) {
            let unmarked = ActionExecutor.isSynthetic(probe)
            ActionExecutor.markSynthetic(probe)
            try check(!unmarked && ActionExecutor.isSynthetic(probe), "synthetic event marker round-trip")
        }

        // Drawing color parser
        try check(DrawingColor.parse("#3b82f6") != nil && DrawingColor.parse("red") != nil && DrawingColor.parse("nope") == nil, "drawing color parser")

        // PCM WAV helper (used by the microphone pipeline)
        let wav = PCM16WAV.encode(samples: [0, 0.5, -0.5, 1.0], sampleRate: 16000)
        try check(wav.count == 44 + 8 && String(data: wav.prefix(4), encoding: .ascii) == "RIFF", "PCM16 WAV encoding")

        // Voice activity detection over synthetic speech-like bursts
        let detector = VoiceActivityDetector(
            sampleRate: 16000,
            threshold: 0.01,
            silenceDuration: 0.25,
            minSpeechDuration: 0.1,
            maxSegmentDuration: 5.0
        )
        var detected: Data?
        let frameCount = 1600 // 0.1 s at 16 kHz
        for index in 0..<12 {
            let timestamp = Double(index) * 0.1
            let samples: [Float]
            if index >= 2 && index <= 5 {
                samples = (0..<frameCount).map { Float(sin(Double($0) * 0.12)) * 0.2 }
            } else {
                samples = [Float](repeating: 0, count: frameCount)
            }
            if let segment = detector.process(samples: samples, timestamp: timestamp) {
                detected = segment
            }
        }
        try check(detected != nil && (detected?.count ?? 0) > 44, "voice activity detector emits a WAV segment")

        // Realtime voice: 48 kHz -> 24 kHz PCM16 resampling halves the sample count
        let sine48k = (0..<4800).map { Float(sin(Double($0) * 0.05)) * 0.4 }
        let pcm24k = RealtimeAudio.pcm16Data(samples: sine48k, from: 48000)
        try check(pcm24k.count == 2400 * 2, "realtime resample 48k->24k halves samples")
        let pcmSameRate = RealtimeAudio.pcm16Data(samples: sine48k, from: 24000)
        try check(pcmSameRate.count == 4800 * 2, "realtime resample at target rate keeps count")
        try check(RealtimeAudio.pcm16Data(samples: [], from: 48000).isEmpty, "realtime resample handles empty input")

        // Realtime voice: event parsing (delta / completed / error / session)
        let deltaJSON = Data(#"{"type":"conversation.item.input_audio_transcription.delta","delta":"hello "}"#.utf8)
        try check(RealtimeAudio.parseEvent(deltaJSON) == .transcriptionDelta("hello ", itemID: nil), "realtime delta event parsing")
        let completedJSON = Data(#"{"type":"conversation.item.input_audio_transcription.completed","transcript":"open calculator"}"#.utf8)
        try check(RealtimeAudio.parseEvent(completedJSON) == .transcriptionCompleted(transcript: "open calculator", itemID: nil), "realtime completed event parsing")
        let startedJSON = Data(#"{"type":"input_audio_buffer.speech_started","item_id":"item_A"}"#.utf8)
        try check(RealtimeAudio.parseEvent(startedJSON) == .speechStarted(itemID: "item_A"), "realtime speech_started carries item id")
        let completedIDJSON = Data(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_A","transcript":"hi"}"#.utf8)
        try check(RealtimeAudio.parseEvent(completedIDJSON) == .transcriptionCompleted(transcript: "hi", itemID: "item_A"), "realtime completed carries item id")
        let errorJSON = Data(#"{"type":"error","error":{"message":"bad model"}}"#.utf8)
        try check(RealtimeAudio.parseEvent(errorJSON) == .error("bad model"), "realtime error event parsing")
        try check(RealtimeAudio.parseEvent(Data(#"{"type":"session.updated"}"#.utf8)) == .sessionReady, "realtime session.updated parsing")

        // Realtime voice: session.update uses the GA shape with server VAD and no auto-response
        let sessionEvent = RealtimeAudio.sessionUpdateEvent(realtimeModel: "gpt-realtime-mini", transcribeModel: "gpt-4o-transcribe")
        let sessionObject = (try? JSONSerialization.jsonObject(with: sessionEvent)) as? [String: Any]
        let sessionBody = sessionObject?["session"] as? [String: Any]
        let inputBody = (sessionBody?["audio"] as? [String: Any])?["input"] as? [String: Any]
        let turnDetection = inputBody?["turn_detection"] as? [String: Any]
        try check(
            sessionObject?["type"] as? String == "session.update"
                && sessionBody?["type"] as? String == "realtime"
                && turnDetection?["type"] as? String == "server_vad"
                && turnDetection?["create_response"] as? Bool == false,
            "realtime session.update GA shape"
        )
        let appendObject = (try? JSONSerialization.jsonObject(with: RealtimeAudio.appendEvent(pcm: Data([1, 2, 3])))) as? [String: Any]
        try check(appendObject?["type"] as? String == "input_audio_buffer.append" && appendObject?["audio"] as? String == "AQID", "realtime append event encoding")

        // Realtime voice: endpoint building cannot produce //realtime
        let endpoint = RealtimeAudio.endpointURL(baseURL: URL(string: "https://api.openai.com/v1")!, model: "gpt-realtime-mini")
        try check(endpoint?.absoluteString == "wss://api.openai.com/v1/realtime?model=gpt-realtime-mini", "realtime endpoint from https base")
        let localEndpoint = RealtimeAudio.endpointURL(baseURL: URL(string: "http://127.0.0.1:8080/v1/")!, model: "m")
        try check(localEndpoint?.absoluteString == "ws://127.0.0.1:8080/v1/realtime?model=m", "realtime endpoint from http base with trailing slash")

        // Realtime voice: shared session factory applies the explicit proxy
        let proxied = URLSessionFactory.configuration(proxyURL: "http://127.0.0.1:6152")
        try check(
            proxied.connectionProxyDictionary?["HTTPSProxy"] as? String == "127.0.0.1"
                && proxied.connectionProxyDictionary?["HTTPSPort"] as? Int == 6152,
            "session factory injects proxy"
        )
        try check(URLSessionFactory.configuration(proxyURL: nil).connectionProxyDictionary == nil, "session factory without proxy")

        // Realtime voice: 100 ms frame batching
        var batcher = PCMFrameBatcher()
        try check(batcher.append(Data(count: 3000)).isEmpty && batcher.pendingBytes == 3000, "frame batcher holds partial frame")
        let flushed = batcher.append(Data(count: 3000))
        try check(flushed.count == 1 && flushed[0].count == PCMFrameBatcher.frameBytes && batcher.pendingBytes == 1200, "frame batcher emits 100ms frames")

        // Realtime voice: streaming resampler keeps phase across chunks
        var resampler = StreamingResampler()
        let sineSource = (0..<48000).map { Float(sin(Double($0) * 0.05)) * 0.4 }
        var totalOut = 0
        var offset = 0
        while offset < sineSource.count {
            let chunk = Array(sineSource[offset..<min(offset + 1024, sineSource.count)])
            totalOut += resampler.process(samples: chunk, sampleRate: 48000).count / 2
            offset += 1024
        }
        try check(abs(totalOut - 24000) <= 4, "streaming resampler chunked total matches")
        var resampler44 = StreamingResampler()
        let out44 = resampler44.process(samples: Array(sineSource[0..<4410]), sampleRate: 44100).count / 2
        try check(abs(out44 - 2400) <= 3, "streaming resampler handles 44.1k source")

        // Overlay: the documented single-token coordinate form must parse
        if case .annotation(let arrow) = try DrawingCommandParser.parse("arrow 520,420,450,350 red width 5") {
            try check(arrow.kind == .arrow && arrow.points.count == 2 && abs(arrow.points[0].x - 520) < 0.01 && abs(arrow.points[1].x - 450) < 0.01, "drawing arrow single-token parser")
        } else { throw SkydiveError.message("selftest failed: drawing arrow single-token parser") }
        if case .annotation(let twoToken) = try DrawingCommandParser.parse("line 10,20 30,40") {
            try check(twoToken.points.count == 2 && abs(twoToken.points[1].y - 40) < 0.01, "drawing line two-token parser")
        } else { throw SkydiveError.message("selftest failed: drawing line two-token parser") }
        for example in ["circle 420,310,70 blue width 6", "arrow 520,420,450,350 red width 5", "label 500,280 : Click here"] {
            _ = try DrawingCommandParser.parse(example)
        }
        try check(true, "tool description overlay examples parse")

        // Multi-display: peeked display sticks until the mouse crosses over
        if let pf1 = syntheticFrame(id: 1, frame: CGRect(x: 0, y: 0, width: 800, height: 600), red: 0.9),
           let pf2 = syntheticFrame(id: 2, frame: CGRect(x: 800, y: 0, width: 800, height: 600), red: 0.2) {
            var mouseTracker: CGDirectDisplayID?
            let firstIdx = RealDesktopDriver.resolveActiveIndex(frames: [pf1, pf2], mouseDisplayID: 1, requestedActive: 2, lastMouseDisplayID: &mouseTracker)
            let peekIdx = RealDesktopDriver.resolveActiveIndex(frames: [pf1, pf2], mouseDisplayID: 1, requestedActive: 2, lastMouseDisplayID: &mouseTracker)
            let crossedIdx = RealDesktopDriver.resolveActiveIndex(frames: [pf1, pf2], mouseDisplayID: 2, requestedActive: 1, lastMouseDisplayID: &mouseTracker)
            try check(firstIdx == 0 && peekIdx == 1 && crossedIdx == 1, "active display resolution (mouse, peek-stick, cross-over)")
        } else { throw SkydiveError.message("selftest failed: synthetic frames for display resolution") }

        // Frame hash (tiny-bitmap sampling) distinguishes different frames
        func solidImage(_ redValue: CGFloat) -> CGImage? {
            guard let ctx = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            ctx.setFillColor(CGColor(red: redValue, green: 0.3, blue: 0.5, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
            return ctx.makeImage()
        }
        if let imgA = solidImage(0.9), let imgB = solidImage(0.2) {
            try check(
                ScreenCaptureService.frameHash(imgA) == ScreenCaptureService.frameHash(imgA)
                    && ScreenCaptureService.frameHash(imgA) != ScreenCaptureService.frameHash(imgB),
                "frame hash is stable and distinguishes frames"
            )
        } else { throw SkydiveError.message("selftest failed: solid images for frame hash") }

        print("SELFTEST PASS (\(passed) checks)")
        return 0
    }
}
