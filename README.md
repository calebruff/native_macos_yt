# Vela

Lightweight native YouTube client for **macOS 27** built on Apple system frameworks (`Swift 6.4+`, `Package.swift` `swift-tools-version: 6.2`, `SwiftUI`, `URLSession`, `ImageIO`, `CryptoKit`, and `WKWebView` for video playback and Google account sign-in). The application interface is **Russian-only** (`CFBundleDevelopmentRegion = ru`).

## Features
- **Distraction-free feeds:** strictly filters out Shorts, mixes/recommended playlists, community posts, ads, promotional cards, and upload UI.
- **Built-in YouTube ad blocking:** blocks player ad requests and removes ad overlays via WebKit content rules and player fallbacks (toggleable per account state, automatically disabled by default for YouTube Premium).
- **Screens:**
  - **Home** — clean video recommendation feed.
  - **Subscriptions** — top horizontal channel strip for per-channel filtering plus unified subscriptions feed.
  - **Library** — Watch History, Liked Videos, Watch Later, and personal Playlists grid with lazy latest-video covers.
  - **Search** — collapsible search bar (`⌘F` to open/focus, `Esc` to collapse) with up to 10 recent search queries persisted per account, scoped to video results.
  - **Watch page & multi-tab playback** — distraction-isolated player with up to 15 open video tabs (`⌘+click` or middle-click a video card to open in a background tab; middle-click a tab chip to close it), Picture in Picture, account actions (like, subscribe, Watch Later), description with clickable timestamps/chapters, and lazy comment threads with replies (without the recommended videos sidebar).

## Build and Run

Requires **Swift 6.4+** (with `swift-tools-version: 6.2` in `Package.swift`) and full **Xcode** selected (not Command Line Tools, because `SwiftUIMacros` are unavailable in CLT).

To run as a proper macOS app with `Resources/Info.plist` (bundle identifier, version, `VelaUpdatePublicKey`, and `ru` localization metadata) and `Resources/AppIcon.icns`, package the bundle using `./Scripts/bundle_app.sh`. Running the bare SwiftPM executable without bundling omits `Info.plist` and `AppIcon.icns`.

```bash
# Run unit and integration tests:
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test

# Build the .app bundle (bundles Info.plist + AppIcon.icns and signs ad-hoc):
./Scripts/bundle_app.sh --debug
# or release:
./Scripts/bundle_app.sh

# Launch the app
open build/Vela.app
```

If `xcode-select -p` already points to `/Applications/Xcode.app/Contents/Developer`, `swift test` runs directly. You can also open the package in **Xcode 27** (`open Package.swift`).

## Keyboard Shortcuts
- `Space` / `K` — play / pause (on the Watch page, when focus is outside text inputs and `WKWebView`)
- `J` / `L` — seek −10s / +10s (on the Watch page, when loaded and focus is outside text inputs and `WKWebView`)
- `M` — mute / unmute (on the Watch page, when loaded and focus is outside text inputs and `WKWebView`)
- `⌘1`–`⌘6` — switch sidebar sections (Home, Subscriptions, History, Liked, Watch Later, Playlists)
- `⌘F` — expand and focus video search
- `Esc` — collapse the search bar
- `⌘[` — navigate back
- `⌘W` — close active video tab (or close the active window when no video tab is open)
- `⇧⌘[` / `⇧⌘]` — previous / next video tab
- `⇧⌘P` — toggle Picture in Picture
- `⌘,` — open Settings
- `⌘R` — refresh the active screen or feed
