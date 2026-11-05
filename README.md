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

## Structure

- `SportHop/App` — app entry point and root tab bar
- `SportHop/Features/<Tab>` — screens per tab (Discover, My events, Chat, Profile)
- `SportHop/Resources` — Info.plist, assets (design-token colors, app icon)
- `SportHopTests` — unit tests (Swift Testing)
