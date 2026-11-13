import Foundation

/// Success body shared by all routes: `{data, next_cursor?}`.
struct APIEnvelope<Value: Decodable>: Decodable {
    let data: Value
    let nextCursor: String?
    /// Only `GET /v1/me/notifications` sends it.
    var unreadCount: Int?

    enum CodingKeys: String, CodingKey {
        case data
        case nextCursor = "next_cursor"
        case unreadCount = "unread_count"
    }
}

/// For commands whose response data the app doesn't need.
struct IgnoredData: Decodable {}

/// Thin HTTP client for the `api` Edge Function. Business rules stay on the server;
/// this only sends requests, attaches the session and maps errors.
struct APIClient: Sendable {
    typealias TokenProvider = @Sendable () async -> String?

    let baseURL: URL
    var session: URLSession = .shared
    /// Returns the current session token; nil for guest requests.
    var tokenProvider: TokenProvider = { nil }

    static let decoder: JSONDecoder = {
        // Snake_case keys are mapped with explicit CodingKeys: convertFromSnakeCase would
        // also rewrite dictionary keys such as feature flag names and field_errors.
        let decoder = JSONDecoder()
        // PostgreSQL sends fractional seconds for some timestamps (e.g. cancelled_at).
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let text = try container.decode(String.self)
            if let date = try? Date(text, strategy: .iso8601) { return date }
            if let date = try? Date(text, strategy: Self.fractionalISO8601) { return date }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Not an ISO-8601 date: \(text)")
        }
        return decoder
    }()

    private static let fractionalISO8601 = Date.ISO8601FormatStyle(includingFractionalSeconds: true)

    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = .sortedKeys
        return encoder
    }()

    func get<Value: Decodable>(_ path: String, query: [URLQueryItem] = []) async throws -> APIEnvelope<Value> {
        var components = URLComponents(url: baseURL.appending(path: path), resolvingAgainstBaseURL: false)
        if !query.isEmpty { components?.queryItems = query }
        guard let url = components?.url else { throw APIError.invalidResponse }
        return try await execute(await makeRequest(url: url, method: "GET"))
    }

    func post<Body: Encodable, Value: Decodable>(_ path: String, body: Body) async throws -> APIEnvelope<Value> {
        try await send(path, method: "POST", body: body)
    }

    /// Command with a JSON body (POST, PATCH). `headers` carries e.g. an Idempotency-Key.
    func send<Body: Encodable, Value: Decodable>(_ path: String, method: String, body: Body,
                                                 headers: [String: String] = [:]) async throws -> APIEnvelope<Value> {
        var request = await makeRequest(url: baseURL.appending(path: path), method: method)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        request.httpBody = try Self.encoder.encode(body)
        return try await execute(request)
    }

    /// Command without a body (DELETE, bodiless POST).
    func send<Value: Decodable>(_ path: String, method: String) async throws -> APIEnvelope<Value> {
        try await execute(await makeRequest(url: baseURL.appending(path: path), method: method))
    }

    /// Raw file upload to a one-time storage URL (no session token: the URL itself grants access).
    func upload(_ data: Data, to url: URL, contentType: String) async throws {
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        let response: URLResponse
        do {
            (_, response) = try await session.upload(for: request, from: data)
        } catch {
            throw APIError.temporarilyUnavailable
        }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw APIError.temporarilyUnavailable
        }
    }

    private func makeRequest(url: URL, method: String) async -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token = await tokenProvider() {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    private func execute<Value: Decodable>(_ request: URLRequest) async throws -> APIEnvelope<Value> {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw APIError.temporarilyUnavailable
        }

        guard let http = response as? HTTPURLResponse else { throw APIError.invalidResponse }

        guard (200..<300).contains(http.statusCode) else {
            let body = try? Self.decoder.decode(APIErrorBody.self, from: data)
            throw APIError.from(status: http.statusCode, body: body)
        }

        do {
            return try Self.decoder.decode(APIEnvelope<Value>.self, from: data)
        } catch {
            throw APIError.invalidResponse
        }
    }
}
