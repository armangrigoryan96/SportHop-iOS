# SportHop iOS

Native SwiftUI app (iOS 17+). The Xcode project is generated from `project.yml` — do not commit `SportHop.xcodeproj`.

## Local setup

```bash
brew install xcodegen swiftlint
xcodegen generate
open SportHop.xcodeproj
```

Run tests from the command line:

```bash
xcodebuild test -project SportHop.xcodeproj -scheme SportHop \
  -destination 'platform=iOS Simulator,name=iPhone 17e'
```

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
- `Config` — per-environment build settings
- `docs/api` — API contract examples shared with the backend
