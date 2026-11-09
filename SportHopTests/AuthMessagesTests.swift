@testable import SportHop
import SwiftUI
import Testing

@MainActor
struct AuthMessagesTests {
    /// Used to recurse forever and crash the app on any API error shown as a plain `Error`.
    @Test(arguments: [APIError.temporarilyUnavailable, .rateLimited, .notFound, .validation(code: "INVALID_IMAGE", fieldErrors: [:])])
    func apiErrorPassedAsErrorGetsAMessage(_ error: APIError) {
        #expect(AuthMessages.message(for: error as Error) == AuthMessages.message(for: error))
    }

    @Test func photoErrorsHaveTheirOwnMessages() {
        #expect(PhotoSlotsEditor.message(for: APIError.validation(code: "INVALID_IMAGE", fieldErrors: [:]))
            == "This photo can't be used. Try another one.")
        #expect(PhotoSlotsEditor.message(for: PhotoEncoder.Failure.tooLarge)
            == "This photo is larger than 10 MB. Choose a smaller one.")
        #expect(PhotoSlotsEditor.message(for: APIError.temporarilyUnavailable) == "Check your connection and try again.")
    }
}
