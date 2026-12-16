import Foundation

enum SkydiveError: Error, LocalizedError {
    case message(String)
    case invalidResponse(String)

    var errorDescription: String? {
        switch self {
        case .message(let value): return value
        case .invalidResponse(let value): return "Invalid response: \(value)"
        }
    }
}

func stderrLine(_ text: String) {
    if let data = (text + "\n").data(using: .utf8) {
        FileHandle.standardError.write(data)
    }
}

func debugLog(_ text: String) {
    if ProcessInfo.processInfo.environment["SKYDIVE_DEBUG"] == "1" {
        stderrLine("[debug \(timestampString())] \(text)")
    }
}

func timestampString(_ date: Date = Date()) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter.string(from: date)
}

func compactJSONString(_ value: Any) -> String {
    guard JSONSerialization.isValidJSONObject(value),
          let data = try? JSONSerialization.data(withJSONObject: value, options: []),
          let string = String(data: data, encoding: .utf8) else {
        return "\(value)"
    }
    return string
}

func prettyJSONString(_ value: Any) -> String {
    guard JSONSerialization.isValidJSONObject(value),
          let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]),
          let string = String(data: data, encoding: .utf8) else {
        return "\(value)"
    }
    return string
}

func loadEnvFile(at url: URL) throws -> [String: String] {
    guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
    let contents = try String(contentsOf: url, encoding: .utf8)
    var result: [String: String] = [:]
    for rawLine in contents.components(separatedBy: .newlines) {
        var line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        if line.isEmpty || line.hasPrefix("#") { continue }
        if line.hasPrefix("export ") {
            line = String(line.dropFirst("export ".count)).trimmingCharacters(in: .whitespaces)
        }
        guard let eq = line.firstIndex(of: "=") else { continue }
        let key = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
        var value = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
        if value.count >= 2 {
            let first = value.first!
            let last = value.last!
            if (first == "\"" && last == "\"") || (first == "'" && last == "'") {
                value = String(value.dropFirst().dropLast())
            }
        }
        if !key.isEmpty {
            result[key] = value
        }
    }
    return result
}

/// A small thread-safe cancellation flag shared between the UI and worker threads.
final class CancellationToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func check() throws {
        if isCancelled {
            throw SkydiveError.message("cancelled")
        }
    }
}

/// Builds `URLSessionConfiguration`s with the app's explicit proxy applied
/// consistently. `OpenAIClient` (HTTPS) and `RealtimeVoiceService` (WSS)
/// must both honor `SKYDIVE_PROXY` / `HTTPS_PROXY`; previously the realtime
/// socket silently bypassed the proxy and failed in proxied environments.
enum URLSessionFactory {
    static func configuration(proxyURL: String?) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.default
        if let proxyURL, let parsed = URL(string: proxyURL), let host = parsed.host {
            let port = parsed.port ?? (parsed.scheme == "https" ? 443 : 80)
            configuration.connectionProxyDictionary = [
                "HTTPEnable": 1,
                "HTTPProxy": host,
                "HTTPPort": port,
                "HTTPSEnable": 1,
                "HTTPSProxy": host,
                "HTTPSPort": port
            ]
        }
        return configuration
    }
}

func sleepMilliseconds(_ milliseconds: Int) async {
    try? await Task.sleep(nanoseconds: UInt64(max(0, milliseconds)) * 1_000_000)
}

func sleepMillisecondsSync(_ milliseconds: Int, token: CancellationToken? = nil) {
    guard milliseconds > 0 else { return }
    let deadline = Date().addingTimeInterval(Double(milliseconds) / 1000.0)
    while Date() < deadline {
        if token?.isCancelled == true { return }
        usleep(useconds_t(min(20_000, Int(deadline.timeIntervalSinceNow * 1_000_000))))
    }
}

extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
