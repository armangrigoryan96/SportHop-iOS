import Foundation
@testable import SportHop
import Testing

/// `/v1/me` and `PATCH /v1/me/onboarding` against the contract in docs/api.
/// v1-me.example.json is real output of the backend's `api_me()` function.
struct OnboardingContractTests {
    @Test func decodesMeExample() throws {
        let url = try #require(Bundle(for: BundleToken.self).url(forResource: "v1-me.example", withExtension: "json"))
        let me = try APIClient.decoder.decode(APIEnvelope<Me>.self, from: Data(contentsOf: url)).data

        #expect(me.accountState == .active)
        #expect(me.onboarding.nextStep == .about)
        #expect(me.profile.sports == ["padel", "tennis"])
        #expect(me.photos.first?.reviewStatus == .pending)
        #expect(me.participation == .init(ready: false, missing: ["approved_photo"], photoReviewPending: true))
    }

    @Test func meExampleHasNoPrivateFields() throws {
        let url = try #require(Bundle(for: BundleToken.self).url(forResource: "v1-me.example", withExtension: "json"))
        let text = try String(contentsOf: url, encoding: .utf8)
        for field in ["date_of_birth", "email", "provider_name", "device"] {
            #expect(!text.contains(field), "\(field) must not be in /v1/me")
        }
    }

    @Test func patchSendsOnlySetFields() throws {
        var patch = OnboardingPatch()
        patch.displayName = "Ana"
        patch.sports = ["tennis"]
        let json = try #require(String(data: APIClient.encoder.encode(patch), encoding: .utf8))
        #expect(json == #"{"display_name":"Ana","sports":["tennis"]}"#)
    }

    @Test func ageGateSendsCalendarDateWithoutTimezoneShift() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Pacific/Kiritimati"))
        let date = try #require(calendar.date(from: DateComponents(year: 1994, month: 3, day: 12, hour: 0, minute: 30)))
        let patch = OnboardingPatch.ageGate(dateOfBirth: date, versions: .init(terms: "t", privacy: "p", guidelines: "g"),
                                            calendar: calendar)

        #expect(patch.dateOfBirth == "1994-03-12")
        #expect(patch.confirmAdult == true)
        #expect(patch.acceptedTermsVersion == "t")
        #expect(patch.acknowledgedGuidelinesVersion == "g")
    }

    @Test func configCarriesCurrentLegalVersions() throws {
        let config = try APIClient.decoder.decode(APIEnvelope<AppConfig>.self, from: Data(MockConfigService.json.utf8)).data
        #expect(config.legalVersions == LegalVersions(terms: "2026-11-05", privacy: "2026-11-05", guidelines: "2026-11-05"))
    }

    @Test func nonceIsHashedForTheProvider() {
        let nonce = Nonce(raw: "abc")
        #expect(nonce.sha256 == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(Nonce().raw != Nonce().raw)
    }
}

private final class BundleToken {}
