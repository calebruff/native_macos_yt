# Vela

Lightweight native YouTube client for **macOS 27** built on Apple system frameworks (`Swift 6.4`, `SwiftUI`, `URLSession`, `ImageIO`, `CryptoKit`, and `WKWebView` solely for video playback).

## Features
- **Distraction-free feeds:** strictly filters out Shorts, mixes/recommended playlists, community posts, ads, promotional cards, and upload UI.
- **Screens:**
  - **Home** — clean video recommendation feed.
  - **Subscriptions** — top horizontal channel strip for per-channel filtering plus unified subscriptions feed.
  - **Library** — Watch History, Liked Videos, Watch Later, and personal Playlists grid with lazy latest-video covers.
  - **Search** — collapsible search bar with up to 10 recent search queries persisted per account, scoped to video results.
  - **Watch page** — distraction-isolated player, account actions (like, subscribe, Watch Later), description with clickable timestamps/chapters, and lazy comment threads with replies (without the recommended videos sidebar).

## Build and Run

```bash
# Run unit and integration tests (requires full Xcode selected, not Command Line Tools,
# because SwiftUIMacros are unavailable in CLT):
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test

# Build the .app bundle (debug or release)
./Scripts/bundle_app.sh --debug
# or release:
./Scripts/bundle_app.sh

# Launch the app
open build/Vela.app
```

If `xcode-select -p` already points to `/Applications/Xcode.app/Contents/Developer`, `swift test` runs directly. You can also open the package in **Xcode 27** (`open Package.swift`).

## Keyboard Shortcuts
- `Space` / `K` — play / pause (on the Watch page)
- `J` / `L` — seek −10s / +10s (on the Watch page)
- `M` — mute / unmute (on the Watch page)
- `⌘1`–`⌘6` — switch sidebar sections (Home, Subscriptions, History, Liked, Watch Later, Playlists)
- `⌘F` — activate video search
- `⌘[` — navigate back
- `⌘R` — refresh the active screen or feed
