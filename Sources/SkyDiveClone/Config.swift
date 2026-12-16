import Foundation

struct Config {
    let apiKey: String
    let baseURL: URL
    let model: String
    let reasoningEffort: String
    let transcribeModel: String
    let voiceMode: String
    let realtimeModel: String
    let multiDisplayEnabled: Bool
    let maxSteps: Int
    let imageMaxWidth: Int
    let jpegQuality: Double
    let actionSpeed: ActionSpeed
    let speakResponses: Bool
    let proxyURL: String?
    let envFile: String?
    let logDirectory: URL

    static func load(requireKey: Bool = true) throws -> Config {
        let environment = ProcessInfo.processInfo.environment
        let envFileURL = locateEnvFile(environment: environment)
        let fileValues = try envFileURL.map { try loadEnvFile(at: $0) } ?? [:]

        func value(_ key: String) -> String? {
            if let current = environment[key], !current.isEmpty { return current }
            if let fromFile = fileValues[key], !fromFile.isEmpty { return fromFile }
            return nil
        }

        let apiKey = value("OPENAI_API_KEY") ?? ""
        if requireKey && apiKey.isEmpty {
            throw SkydiveError.message(
                "OPENAI_API_KEY is not set. Put it in the repo .env file or export it before launching."
            )
        }

        let base = value("OPENAI_BASE_URL") ?? value("SKYDIVE_BASE_URL") ?? "https://api.openai.com/v1"
        guard let baseURL = URL(string: base.trimmingCharacters(in: CharacterSet(charactersIn: "/"))) else {
            throw SkydiveError.message("Invalid OPENAI_BASE_URL: \(base)")
        }
        let model = value("SKYDIVE_MODEL") ?? "gpt-6.1-terra"
        let reasoning = value("SKYDIVE_REASONING") ?? "low"
        let transcribeModel = value("SKYDIVE_TRANSCRIBE_MODEL") ?? "gpt-4o-transcribe"
        let voiceMode = (value("SKYDIVE_VOICE_MODE") ?? "realtime").lowercased()
        let realtimeModel = value("SKYDIVE_REALTIME_MODEL") ?? "gpt-realtime-mini"
        let multiDisplayRaw = (value("SKYDIVE_MULTI_DISPLAY") ?? "1").lowercased()
        let multiDisplayEnabled = !(multiDisplayRaw == "0" || multiDisplayRaw == "false" || multiDisplayRaw == "no")
        let maxSteps = max(1, Int(value("SKYDIVE_MAX_STEPS") ?? "") ?? 40)
        let imageMaxWidth = max(480, Int(value("SKYDIVE_IMAGE_MAX_WIDTH") ?? "") ?? 1440)
        let jpegQuality = min(1.0, max(0.2, Double(value("SKYDIVE_JPEG_QUALITY") ?? "") ?? 0.72))
        let speed = ActionSpeed(rawValue: value("SKYDIVE_ACTION_SPEED") ?? "") ?? .balanced
        let speakRaw = (value("SKYDIVE_SPEAK") ?? "1").lowercased()
        let speak = !(speakRaw == "0" || speakRaw == "false" || speakRaw == "no")
        let proxy = value("SKYDIVE_PROXY") ?? value("HTTPS_PROXY") ?? value("https_proxy")

        let home = FileManager.default.homeDirectoryForCurrentUser
        let logs = home.appendingPathComponent(".skydive-clone/sessions", isDirectory: true)
        try? FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)

        return Config(
            apiKey: apiKey,
            baseURL: baseURL,
            model: model,
            reasoningEffort: reasoning,
            transcribeModel: transcribeModel,
            voiceMode: voiceMode,
            realtimeModel: realtimeModel,
            multiDisplayEnabled: multiDisplayEnabled,
            maxSteps: maxSteps,
            imageMaxWidth: imageMaxWidth,
            jpegQuality: jpegQuality,
            actionSpeed: speed,
            speakResponses: speak,
            proxyURL: proxy,
            envFile: envFileURL?.path,
            logDirectory: logs
        )
    }

    private static func locateEnvFile(environment: [String: String]) -> URL? {
        let fm = FileManager.default
        if let explicit = environment["SKYDIVE_ENV_FILE"], !explicit.isEmpty {
            let url = URL(fileURLWithPath: explicit)
            if fm.fileExists(atPath: url.path) { return url }
        }
        let cwd = URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent(".env")
        if fm.fileExists(atPath: cwd.path) { return cwd }
        let homeFile = fm.homeDirectoryForCurrentUser.appendingPathComponent(".skydive-clone/.env")
        if fm.fileExists(atPath: homeFile.path) { return homeFile }
        return nil
    }
}
