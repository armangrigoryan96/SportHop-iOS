# SportHop iOS

Native SwiftUI app (iOS 17+). The Xcode project is generated from `project.yml` — do not commit `SportHop.xcodeproj`.

## Local setup

```bash
brew install xcodegen swiftlint
xcodegen generate
open SportHop.xcodeproj
```

Run tests from the command line (unit + UI tests; UI tests walk all tabs in EN/RU at the
largest accessibility text size and attach screenshots to the result bundle):

```bash
xcodebuild test -project SportHop.xcodeproj -scheme SportHop \
  -destination 'platform=iOS Simulator,name=iPhone SE (3rd generation)'
```

Lint: `swiftlint lint --strict` (also runs as a build phase).

### Run on your iPhone

1. Connect the phone, `xcodegen generate`, `open SportHop.xcodeproj`.
2. Target **SportHop → Signing & Capabilities**: pick your Team; if `com.sporthop.app` is
   unavailable for your team, use a personal bundle ID (don't commit that change —
   regenerate with `xcodegen generate` afterwards).
3. Select the phone as run destination, press ⌘R. First run: on the phone allow the developer in
   **Settings → General → VPN & Device Management**.

## CI

`.github/workflows/ios.yml` runs on every push to `main` and on pull requests:
SwiftLint (strict) → unit + UI tests on an iPhone SE simulator → Staging and Release builds.
Test results with screenshots are uploaded as the `TestResults` artifact.

## Environments

| Build configuration | Scheme | xcconfig | Backend |
|---|---|---|---|
| Debug | `SportHop` | `Config/Dev.xcconfig` | Built-in mock data while `API_BASE_URL` is empty |
| Staging | `SportHop-Staging` | `Config/Staging.xcconfig` | Staging Supabase `api` function |
| Release | `SportHop` (Archive) | `Config/Prod.xcconfig` | Production `api` function |

`API_BASE_URL` is the `api` Edge Function base, e.g. `https:/$()/<ref>.supabase.co/functions/v1/api`
(`$()` stops `//` being read as a comment). Only public values go in xcconfig files — never
service-role keys or other secrets. Outside Debug, an empty URL shows "not connected to a server".

API response formats the app expects are in [`docs/api`](docs/api/README.md); share them with the backend.

## Structure

- `SportHop/App` — app entry point and root tab bar
- `SportHop/DesignSystem` — theme tokens and shared UI components (debug gallery: Profile → Design system)
- `SportHop/Core` — app-wide services (auth session, protected-action gate, API client, `/v1/config`, network monitor, UI language)
- `SportHop/Features/<Tab>` — screens per tab (Discover, My events, Chat, Profile)
- `SportHop/Resources` — Info.plist, assets (design-token colors, app icon), `Localizable.xcstrings` (EN/RU UI strings)
- `SportHopTests` — unit tests (Swift Testing); API tests stub the network, no server needed
- `SportHopUITests` — UI smoke tests (all tabs, EN/RU, largest text, guest sign-in flow)
- `Config` — per-environment build settings
- `docs/api` — API contract examples shared with the backend
