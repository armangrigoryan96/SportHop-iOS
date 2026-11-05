@testable import SportHop
import Testing

struct CharacterLimitTests {
    private let displayName = CharacterLimit(min: 2, max: 40)

    @Test func countsRemainingCharacters() {
        #expect(displayName.remaining(for: "Nino") == 36)
        #expect(displayName.remaining(for: String(repeating: "a", count: 41)) == -1)
    }

    @Test func validatesBounds() {
        #expect(!displayName.isValid("N"))
        #expect(displayName.isValid("Ni"))
        #expect(displayName.isValid(String(repeating: "a", count: 40)))
        #expect(!displayName.isValid(String(repeating: "a", count: 41)))
    }

    @Test func countsCyrillicAndEmojiAsSingleCharacters() {
        #expect(displayName.remaining(for: "Нино🎾") == 35)
    }
}
