import Foundation
@testable import SportHop
import Testing

/// Intercepts URLSession requests so the client is tested without a server.
final class StubURLProtocol: URLProtocol {
    typealias Handler = @Sendable (URLRequest) throws -> (Int, Data)
    nonisolated(unsafe) static var handler: Handler?

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            let (status, data) = try Self.handler!(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@Suite(.serialized)
struct APIClientTests {
    private let baseURL = URL(string: "https://example.test/functions/v1/api")!

    private func client(token: String? = nil, handler: @escaping StubURLProtocol.Handler) -> APIClient {
        StubURLProtocol.handler = handler
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return APIClient(baseURL: baseURL, session: URLSession(configuration: configuration), tokenProvider: { token })
    }

    private func errorBody(_ code: String, fieldErrors: String = "") -> Data {
        let fields = fieldErrors.isEmpty ? "" : #", "field_errors": \#(fieldErrors)"#
        return Data(#"{"error": {"code": "\#(code)", "message": "msg"\#(fields)}, "request_id": "r1"}"#.utf8)
    }

    @Test func sendsRequestToVersionedPathWithBearerToken() async throws {
        let client = client(token: "session-token") { request in
            #expect(request.url?.absoluteString == "https://example.test/functions/v1/api/v1/config")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer session-token")
            return (200, Data(MockConfigService.json.utf8))
        }

        let config = try await LiveConfigService(client: client).fetchConfig()
        #expect(config.sports.count == 8)
    }

    @Test func guestRequestHasNoAuthorizationHeader() async throws {
        let client = client { request in
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            return (200, Data(MockConfigService.json.utf8))
        }
        _ = try await LiveConfigService(client: client).fetchConfig()
    }

    @Test func decodesValidationFieldErrors() async {
        let client = client { _ in (400, errorBody("VALIDATION", fieldErrors: #"{"title": "Too short"}"#)) }
        await #expect(throws: APIError.validation(code: "VALIDATION", fieldErrors: ["title": "Too short"])) {
            try await LiveConfigService(client: client).fetchConfig()
        }
    }

    @Test(arguments: [
        (401, APIError.unauthorized),
        (403, APIError.forbidden(code: "X")),
        (404, APIError.notFound),
        (409, APIError.conflict(code: "X")),
        (429, APIError.rateLimited),
        (503, APIError.temporarilyUnavailable),
        (500, APIError.server(status: 500, code: "X"))
    ])
    func mapsStatusCodes(status: Int, expected: APIError) async {
        let client = client { _ in (status, errorBody("X")) }
        await #expect(throws: expected) {
            try await LiveConfigService(client: client).fetchConfig()
        }
    }

    @Test func conflictKeepsServerCode() async {
        let client = client { _ in (409, errorBody("EVENT_FULL")) }
        await #expect(throws: APIError.conflict(code: "EVENT_FULL")) {
            try await LiveConfigService(client: client).fetchConfig()
        }
    }

    @Test func nonJSONErrorStillMapsByStatus() async {
        let client = client { _ in (502, Data("<html>Bad gateway</html>".utf8)) }
        await #expect(throws: APIError.server(status: 502, code: nil)) {
            try await LiveConfigService(client: client).fetchConfig()
        }
    }

    @Test func networkFailureIsRetryable() async {
        let client = client { _ in throw URLError(.notConnectedToInternet) }
        await #expect(throws: APIError.temporarilyUnavailable) {
            try await LiveConfigService(client: client).fetchConfig()
        }
        #expect(APIError.temporarilyUnavailable.isRetryable)
    }

    @Test func malformedSuccessBodyIsInvalidResponse() async {
        let client = client { _ in (200, Data(#"{"data": {"cities": "oops"}}"#.utf8)) }
        await #expect(throws: APIError.invalidResponse) {
            try await LiveConfigService(client: client).fetchConfig()
        }
    }
}

struct AppEnvironmentTests {
    @Test func emptyBaseURLMeansNotConfigured() {
        let env = AppEnvironment(infoDictionary: ["AppEnvironment": "dev", "APIBaseURL": ""])
        #expect(env.name == .dev)
        #expect(env.apiBaseURL == nil)
    }

    @Test func readsStagingValues() {
        let env = AppEnvironment(infoDictionary: [
            "AppEnvironment": "staging",
            "APIBaseURL": "https://ref.supabase.co/functions/v1/api"
        ])
        #expect(env.name == .staging)
        #expect(env.apiBaseURL?.host() == "ref.supabase.co")
    }

    @Test func currentDebugBuildHasNoSecretsInInfoPlist() {
        let keys = Set((Bundle.main.infoDictionary ?? [:]).keys.map { $0.lowercased() })
        #expect(!keys.contains { $0.contains("secret") || $0.contains("service_role") || $0.contains("servicerole") })
    }
}
