import Foundation

final class OpenAIClient {
    let config: Config
    private let session: URLSession

    init(config: Config) {
        self.config = config
        // `.default` (not `.ephemeral`) keeps a persistent connection pool, so
        // consecutive Responses calls reuse the TLS connection through the proxy
        // instead of paying a fresh handshake on every model round-trip.
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 180
        configuration.timeoutIntervalForResource = 300
        configuration.waitsForConnectivity = false
        if let proxy = config.proxyURL, let parsed = URL(string: proxy), let host = parsed.host {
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
        self.session = URLSession(configuration: configuration)
    }

    private func endpoint(_ path: String) -> URL {
        config.baseURL.appendingPathComponent(path)
    }

    func listModelIDs() async throws -> [String] {
        var request = URLRequest(url: endpoint("models"))
        request.httpMethod = "GET"
        request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await session.data(for: request)
        let object = try parseResponse(data: data, response: response)
        let rows = object["data"] as? [[String: Any]] ?? []
        return rows.compactMap { $0["id"] as? String }
    }

    func responses(
        input: [[String: Any]],
        instructions: String,
        tools: [[String: Any]]
    ) async throws -> [String: Any] {
        let payload: [String: Any] = [
            "model": config.model,
            "store": false,
            "reasoning": ["effort": config.reasoningEffort],
            "max_output_tokens": 8192,
            "instructions": instructions,
            "tools": tools,
            "input": input
        ]
        let body = try JSONSerialization.data(withJSONObject: payload, options: [])
        debugLog("responses: payload \(body.count) bytes")
        var request = URLRequest(url: endpoint("responses"))
        request.httpMethod = "POST"
        request.timeoutInterval = 180
        request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        do {
            let (data, response) = try await session.data(for: request)
            return try parseResponse(data: data, response: response)
        } catch let error as SkydiveError {
            throw error
        } catch {
            throw SkydiveError.message("OpenAI Responses request failed: \(error.localizedDescription)")
        }
    }

    func transcribe(wavData: Data, language: String? = nil) async throws -> String {
        let boundary = "SkydiveCloneBoundary-\(UUID().uuidString)"
        var body = Data()
        func appendField(name: String, value: String) {
            body.append("--\(boundary)\r\n".data(using: .utf8)!)
            body.append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".data(using: .utf8)!)
            body.append(value.data(using: .utf8)!)
            body.append("\r\n".data(using: .utf8)!)
        }
        appendField(name: "model", value: config.transcribeModel)
        appendField(name: "response_format", value: "json")
        if let language, !language.isEmpty {
            appendField(name: "language", value: language)
        }
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"speech.wav\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: audio/wav\r\n\r\n".data(using: .utf8)!)
        body.append(wavData)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

        var request = URLRequest(url: endpoint("audio/transcriptions"))
        request.httpMethod = "POST"
        request.timeoutInterval = 120
        request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        do {
            let (data, response) = try await session.data(for: request)
            let object = try parseResponse(data: data, response: response)
            if let text = object["text"] as? String {
                return text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            throw SkydiveError.invalidResponse("transcription response has no text field: \(String(data: data, encoding: .utf8) ?? "")")
        } catch let error as SkydiveError {
            throw error
        } catch {
            throw SkydiveError.message("OpenAI transcription request failed: \(error.localizedDescription)")
        }
    }

    private func parseResponse(data: Data, response: URLResponse) throws -> [String: Any] {
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        let object: [String: Any]
        do {
            guard let parsed = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw SkydiveError.invalidResponse("response is not a JSON object (HTTP \(status))")
            }
            object = parsed
        } catch let error as SkydiveError {
            throw error
        } catch {
            let text = String(data: data, encoding: .utf8) ?? "<binary>"
            throw SkydiveError.invalidResponse("HTTP \(status), non-JSON body: \(text.prefix(500))")
        }
        if !(200..<300).contains(status) {
            if let errorObject = object["error"] as? [String: Any] {
                let message = errorObject["message"] as? String ?? "unknown error"
                let type = errorObject["type"] as? String ?? "error"
                let code = errorObject["code"] as? String ?? ""
                throw SkydiveError.message("OpenAI HTTP \(status) (\(type) \(code)): \(message)")
            }
            throw SkydiveError.message("OpenAI HTTP \(status): \(String(data: data, encoding: .utf8)?.prefix(500) ?? "")")
        }
        return object
    }
}
