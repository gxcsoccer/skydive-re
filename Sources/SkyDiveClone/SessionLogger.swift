import Foundation

/// Writes text-only session events. Screenshots and microphone audio are never persisted by default.
final class SessionLogger {
    let fileURL: URL
    private let lock = NSLock()
    private let handle: FileHandle?

    init(directory: URL) {
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let name = "session-\(formatter.string(from: Date()))-\(UUID().uuidString.prefix(6)).jsonl"
        fileURL = directory.appendingPathComponent(name)
        if !fm.fileExists(atPath: fileURL.path) {
            fm.createFile(atPath: fileURL.path, contents: nil)
        }
        handle = try? FileHandle(forWritingTo: fileURL)
    }

    deinit {
        try? handle?.close()
    }

    func log(_ type: String, _ fields: [String: Any] = [:]) {
        var object: [String: Any] = [
            "ts": timestampString(),
            "type": type
        ]
        for (key, value) in fields {
            object[key] = value
        }
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: []),
              var line = String(data: data, encoding: .utf8) else { return }
        line += "\n"
        lock.lock()
        defer { lock.unlock() }
        if let handle {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
        }
    }
}
