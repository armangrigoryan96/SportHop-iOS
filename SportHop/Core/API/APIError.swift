import Foundation

/// Error body shared by all routes:
/// `{error:{code,message,field_errors?},request_id}`.
struct APIErrorBody: Decodable, Equatable {
    struct Detail: Decodable, Equatable {
        let code: String
        let message: String
        let fieldErrors: [String: String]?

        enum CodingKeys: String, CodingKey {
            case code, message
            case fieldErrors = "field_errors"
        }
    }

    let error: Detail
    let requestId: String?

    enum CodingKeys: String, CodingKey {
        case error
        case requestId = "request_id"
    }
}

/// Errors the app handles, mapped from the HTTP status conventions in the contract.
enum APIError: Error, Equatable {
    /// 400 — invalid input; `fieldErrors` maps field name → message.
    case validation(code: String, fieldErrors: [String: String])
    /// 401 — missing or expired session; the app should ask to sign in again.
    case unauthorized
    /// 403 — signed in but not allowed.
    case forbidden(code: String)
    /// 404 — missing or hidden (forbidden private resources also return 404).
    case notFound
    /// 409 — stale version, event full or other conflict (e.g. `EVENT_FULL`).
    case conflict(code: String)
    /// 429 — rate limit reached.
    case rateLimited
    /// 503 or network failure — safe to retry.
    case temporarilyUnavailable
    /// Any other server response.
    case server(status: Int, code: String?)
    /// Response didn't match the contract.
    case invalidResponse
    /// No API base URL configured for this build.
    case notConfigured

    var isRetryable: Bool {
        switch self {
        case .temporarilyUnavailable, .rateLimited, .server: true
        default: false
        }
    }

    static func from(status: Int, body: APIErrorBody?) -> APIError {
        let code = body?.error.code
        switch status {
        case 400: return .validation(code: code ?? "VALIDATION", fieldErrors: body?.error.fieldErrors ?? [:])
        case 401: return .unauthorized
        case 403: return .forbidden(code: code ?? "FORBIDDEN")
        case 404: return .notFound
        case 409: return .conflict(code: code ?? "CONFLICT")
        case 429: return .rateLimited
        case 503: return .temporarilyUnavailable
        default: return .server(status: status, code: code)
        }
    }
}
