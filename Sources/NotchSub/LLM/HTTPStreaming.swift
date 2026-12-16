import Foundation

/// HTTP helpers shared by the OpenAI-compatible and Anthropic APIs: sending requests, checking status codes, reading SSE line by line.
enum HTTPStreaming {
    /// Sends the request and yields the `data:` content of each SSE event one by one. Both put each event's JSON on a single `data:` line,
    /// so processing line by line suffices; `event:` lines and blank lines are ignored.
    static func dataLines(
        _ request: URLRequest,
        session: URLSession,
        handle: @escaping @Sendable (String, AsyncThrowingStream<LLMEvent, Error>.Continuation) throws -> Bool,
        endOfStream: @escaping @Sendable (AsyncThrowingStream<LLMEvent, Error>.Continuation) -> Void
    ) -> AsyncThrowingStream<LLMEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let (bytes, response) = try await session.bytes(for: request)
                    try await check(response, body: bytes)
                    var ended = false
                    for try await line in bytes.lines {
                        guard let data = sseData(line) else { continue }
                        // `handle` returning false means the stream ended normally (e.g. `[DONE]`).
                        if try !handle(data, continuation) {
                            ended = true
                            break
                        }
                    }
                    // Some servers close the connection without sending an end marker; emit a finished event in that case.
                    if !ended { endOfStream(continuation) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: map(error))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    static func sseData(_ line: String) -> String? {
        guard line.hasPrefix("data:") else { return nil }
        var value = line.dropFirst(5)
        if value.first == " " { value = value.dropFirst() }
        return String(value)
    }

    /// On a non-2xx status, reads the response body (up to 8 KB), extracts the error message and throws it.
    static func check(_ response: URLResponse, body: URLSession.AsyncBytes) async throws {
        guard let http = response as? HTTPURLResponse else {
            throw LLMError.invalidResponse("不是 HTTP 响应")
        }
        guard !(200 ..< 300).contains(http.statusCode) else { return }
        var data = Data()
        for try await byte in body {
            data.append(byte)
            if data.count >= 8192 { break }
        }
        throw LLMError.http(status: http.statusCode, message: errorMessage(from: data))
    }

    static func check(_ response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else {
            throw LLMError.invalidResponse("不是 HTTP 响应")
        }
        guard !(200 ..< 300).contains(http.statusCode) else { return }
        throw LLMError.http(status: http.statusCode, message: errorMessage(from: data))
    }

    /// Handles several common error formats: `{"error":{"message":…}}` (OpenAI, Anthropic), `{"error":"…"}` (Ollama),
    /// `{"message":…}`, `{"detail":…}`; if none match, returns the raw text.
    static func errorMessage(from data: Data) -> String {
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        if let error = object?["error"] as? [String: Any], let message = error["message"] as? String { return message }
        if let message = object?["error"] as? String { return message }
        if let message = object?["message"] as? String { return message }
        if let message = object?["detail"] as? String { return message }
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "（空响应）" : String(text.prefix(500))
    }

    static func jsonRequest(url: URL, method: String = "POST", body: [String: Any]?, headers: [String: String], timeout: TimeInterval) throws -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        return request
    }

    static func endpoint(_ base: URL?, _ path: String) throws -> URL {
        guard let base, let scheme = base.scheme?.lowercased(), ["http", "https"].contains(scheme) else {
            throw LLMError.invalidConfiguration("Base URL 必须以 http:// 或 https:// 开头")
        }
        return path.split(separator: "/").reduce(base) { $0.appendingPathComponent(String($1)) }
    }

    private static func map(_ error: Error) -> Error {
        if let error = error as? URLError, error.code == .timedOut { return LLMError.timedOut }
        return error
    }
}
