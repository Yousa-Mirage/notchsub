import Foundation

/// HTTP helpers shared by the OpenAI-compatible and Anthropic APIs: sending requests, checking status codes, reading SSE line by line.
enum HTTPStreaming {
    /// Sends the request and yields the `data:` content of each SSE event one by one. Both put each event's JSON on a single `data:` line,
    /// so processing line by line suffices; `event:` lines and blank lines are ignored.
    /// If `makeRequest` throws, the stream finishes with that error.
    static func dataLines(
        _ makeRequest: () throws -> URLRequest,
        session: URLSession,
        handle: @escaping @Sendable (String, AsyncThrowingStream<LLMEvent, Error>.Continuation) throws -> Bool,
        endOfStream: @escaping @Sendable (AsyncThrowingStream<LLMEvent, Error>.Continuation) -> Void
    ) -> AsyncThrowingStream<LLMEvent, Error> {
        let request: URLRequest
        do {
            request = try makeRequest()
        } catch {
            return AsyncThrowingStream { $0.finish(throwing: error) }
        }
        return AsyncThrowingStream { continuation in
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
        if let http = response as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode) { return }
        var data = Data()
        for try await byte in body {
            data.append(byte)
            if data.count >= 8192 { break }
        }
        try check(response, data: data)
    }

    static func check(_ response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else {
            throw LLMError.invalidResponse(String(localized: "Not an HTTP response"))
        }
        guard !(200 ..< 300).contains(http.statusCode) else { return }
        throw LLMError.http(status: http.statusCode, message: errorMessage(from: data), retryAfter: retryAfter(from: http))
    }

    /// How long the server asks the client to wait, in seconds: `retry-after-ms` (OpenAI, Azure) or `Retry-After`
    /// (delta-seconds or an HTTP date). `nil` if neither header is present or readable.
    static func retryAfter(from response: HTTPURLResponse, now: Date = Date()) -> TimeInterval? {
        if let milliseconds = response.value(forHTTPHeaderField: "retry-after-ms").flatMap({ Double($0.trimmingCharacters(in: .whitespaces)) }),
           milliseconds >= 0 {
            return milliseconds / 1000
        }
        return response.value(forHTTPHeaderField: "Retry-After").flatMap { retryAfter($0, now: now) }
    }

    static func retryAfter(_ value: String, now: Date) -> TimeInterval? {
        let value = value.trimmingCharacters(in: .whitespaces)
        if let seconds = Double(value) { return seconds >= 0 ? seconds : nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let date = formatter.date(from: value) else { return nil }
        return max(0, date.timeIntervalSince(now))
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
        return text.isEmpty ? String(localized: "(empty response)") : String(text.prefix(500))
    }

    /// GET request returning decoded JSON; decoding failures become `LLMError.invalidResponse`.
    static func getJSON<T: Decodable>(_ type: T.Type, from url: URL, headers: [String: String], timeout: TimeInterval, session: URLSession) async throws -> T {
        let request = try jsonRequest(url: url, method: "GET", body: nil, headers: headers, timeout: timeout)
        let (data, response) = try await session.data(for: request)
        try check(response, data: data)
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw LLMError.invalidResponse(error.localizedDescription)
        }
    }

    /// Checks what every HTTP provider needs: an http(s) base URL and a model name.
    static func validate(_ configuration: LLMConfiguration) throws {
        _ = try endpoint(configuration.baseURL, "")
        guard !configuration.model.isEmpty else { throw LLMError.invalidConfiguration(String(localized: "No model entered")) }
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
            throw LLMError.invalidConfiguration(String(localized: "The server address must start with http:// or https://"))
        }
        return path.split(separator: "/").reduce(base) { $0.appendingPathComponent(String($1)) }
    }

    private static func map(_ error: Error) -> Error {
        if let error = error as? URLError, error.code == .timedOut { return LLMError.timedOut }
        return error
    }
}
