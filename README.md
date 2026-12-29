# NookPlay

NookPlay is a visionOS video player built with SwiftUI, AVKit, RealityKit, and WebKit. It plays **local videos (including MKV via AetherEngine)**, **web-hosted videos (including 180° SBS VR and WebKit immersive environments)**, and **DLNA/UPnP media server streams** through a shared playback pipeline with native 2D theater and stereoscopic 180° immersive modes.

## Requirements

- **OS:** visionOS 27.0+ (`XROS_DEPLOYMENT_TARGET = 27.0`)
- **Language / Tools:** Swift 5, Xcode with visionOS 27 SDK, Reality Composer Pro 3.1
- **Entitlements & Network:**
  - `com.apple.developer.networking.multicast` (required for SSDP discovery on the Server tab)
  - `NSAllowsLocalNetworking = true` in `NookPlay/Info.plist` (for local HTTP DLNA description and browse requests)
  - `_nookplayauth._tcp` in `NSBonjourServices` (used to trigger the local-network permission prompt)

## Current Implementations

### App Shell & Scenes

- **Top-level navigation (`NookPlay/ContentView.swift`):** Sidebar-adaptable `TabView` with four tabs — **Local**, **Web**, **Server**, and **About** — all available in release builds.
- **Shared state (`NookPlay/App/AppModel.swift`):** `@Observable` `AppModel` coordinates both the shared `AVPlayer` session and the isolated `MKVPlayerViewModel` session, tab selection, Web navigation stack, last visited SPA URL, fallback web back stack, persisted theater seat preferences, and immersive space lifecycle.
- **Scenes (`NookPlay/NookPlayApp.swift`):**
  - `main-window`: Primary browsing `WindowGroup` hosting `ContentView` and the fullscreen `PlayerView` cover.
  - `player-immersive-space`: `ImmersiveSpace` supporting `.mixed` (used for 180° SBS VR so real surroundings stay visible) and `.full` (used for the **Nook** flat-video theater), with upper limb visibility and persistent system overlays enabled.
  - `web-immersive-space`: `.full` `ImmersiveSpace` hosting website-provided `WKImmersiveEnvironment` instances with upper limb visibility enabled and system overlays hidden.
- **Shared playback pipeline (`NookPlay/Core/`):**
  - `PlayableMediaSource` / `AnyPlayableMediaSource` unify local, web, and DLNA sources (carrying optional `requestHeaders`, security-scoped `accessSession`, and `playbackLifetime` cleanup tokens).
  - `PlaybackProgressStore` persists resume positions as JSON (`Application Support/NookPlay/resume-progress.json`). Progress is restored on open (unless within 10 s of completion), saved periodically every 10 s, on pause/disappear/scene changes, and cleared when playback finishes.

### Local Video & MKV Playback (`NookPlay/Features/LocalVideo/`)

- **Files & iCloud Drive:** Opens general movie files (`UTType.movie`) and Matroska files (`.mkv` / `.mk3d`) via `.fileImporter` with session-scoped security-scoped access (`LocalVideoAccessManager` / `SecurityScopedAccess`).
- **Photos Library:** Imports videos via `PhotosPicker` into a disposable temporary cache (`LocalPlaybackCache`), displays transfer progress with cancellation, and cleans up temporary files both when playback ends and on app launch.
- **Automatic 180° SBS detection (`StereoVideoDetector`):** Inspects local non-MKV videos before presentation using a 4-layer pipeline and launches directly into `.sideBySide180` or `.flat2D`:
  1. CoreMedia format description extensions (`HalfEquirectangular`, `SideBySide`).
  2. MP4 container box scanning (`st3d`, `sv3d`, `equi`) without reading video payload bytes.
  3. Filename markers (`vr180`, `180sbs`, `sbs180`, `180lr`, `lr180`, `180x180`, `hsbs`, `fsbs`, etc.) paired with non-portrait aspect ratios.
  4. Sampled frame analysis comparing left/right luminance correlation and center-seam discontinuity.
- **Isolated MKV playback (`NookPlay/Features/LocalVideo/MKV/`):** Routes `.mkv`/`.mk3d` local files and DLNA streams through **[AetherEngine](https://github.com/superuser404notfound/AetherEngine) `7.87.0`** (`LGPL-3.0 + App Store / DRM Exception`) while leaving all normal `AVPlayer`-playable videos untouched:
  - **`.loopback` route (H.264 / HEVC / HDR / Dolby Vision, incl. bridged DTS / TrueHD / FLAC / PCM):** Feeds a real `AVPlayer` into `SystemVideoPlayer` so native **Nook** `DockingRegionComponent`, live light spill, **Position** tab, and **180° SBS VR** all work like MP4.
  - **`.software` route (VC-1 / AV1 / VP9 / MPEG-2):** Renders via `AetherPlayerSurface` in the window or inside Nook (dismissing the main window, mounting floating playback/track/seat controls, and displaying subtle textured `Maple_Plywood` floor/ceiling light spill via `MKVTheaterSpillRenderer`).
  - **Subtitles:** Supports plain text, styled rich text, and pixel-accurate PGS/DVD/DVB bitmap subtitles (`MKVSubtitleOverlayView`). On `.loopback`, text tracks use eager native WebVTT renditions while bitmap tracks use `markerOnly` + `AVPlayerViewController.contentOverlayView` (avoiding AetherEngine's 240 s Vision OCR stall).
  - **Custom Audio tab (`MKVAudioTracksInfoView`):** Installed in `AVPlayerViewController.customInfoViewControllers` alongside **Position** with exact single-selection checkmarks, combined `language · title` headings, and codec/channel badges (`Atmos`, `DTS:X`, `7.1`, `5.1`, `2.0`).
  - **Default-on & per-video preferences (`MKVTrackPreferencesStore`):** Subtitles default **on** globally (remembered in `UserDefaults`), and per-video audio/subtitle selections persist in `Application Support/NookPlay/mkv-track-preferences.json`.

For full architectural details, see [docs/mkv-support.md](docs/mkv-support.md).

### Web Video & Web VR (`NookPlay/Features/WebVideo/`)

- **Entry, Pinned Links & History (`WebEntryView`, `WebHistoryStore`):**
  - Address bar with persisted draft text (`@AppStorage("webVideoPrefilledAddress")`) and inline clear button.
  - **Pinned** URLs toggled from the browser toolbar star button (persisted in `UserDefaults` under `webPinnedURLs`).
  - **Recent** browse history capped at 5 canonicalized entries (persisted under `webBrowseHistory`), deduplicating scheme/host casing, default ports, fragments, and trailing slashes, and keeping titles synced via KVO.
- **Stream Detection & Native Handoff (`WKWebViewContainer`, `WebBrowserViewModel`, `WebBrowserView`):**
  - Injects `nookPlayVideoBridge` at `.atDocumentStart` to discover direct `<video>` sources and MSE/HLS `.m3u8` master manifests (plus captured request headers) by hooking `fetch`, `XMLHttpRequest`, and fullscreen APIs.
  - **Exclusions:** Never intercepts FairPlay DRM streams (`skd://`, `_fp.m3u8`, `_fp/`, `fairplay`, or active EME `mediaKeys`) and skips formats unsupported by native `AVPlayer` (`.webm`, `.ogv`, `.ogg`).
  - **Adaptive toolbar launch:** Shows a **VR 180°** button when a stream matches VR URL or WebGL/Three.js/A-Frame DOM signals, and an opt-in **Open in Player** button for flat 2D streams so users can open them in the native player and **Nook** environment. Automatic fullscreen interception remains VR-only.
  - **Authentication forwarding:** Mirrors WebKit cookies into `HTTPCookieStorage.shared` and forwards `Referer`, `Origin`, `User-Agent`, and captured stream/key headers (excluding hop-by-hop headers) into `AVURLAsset`.
  - **Navigation & session preservation:** Tracks SPA route changes (`pushState` / `replaceState`) via KVO, resets cached streams on host/path changes, maintains a fallback back-navigation stack alongside `WKWebView.canGoBack`, and preserves the active tab and page URL when the main window closes for stereo VR.
  - **Media suspension:** Suspends and pauses WebKit playback (with `closeAllMediaPresentations()` retries at `150 ms`, `350 ms`, and `650 ms`) during native handoff and resumes when returning to the browser.
- **WebKit Immersive Environments (`WebImmersiveEnvironmentView`):** Enables `configuration.allowsImmersiveEnvironments = true`, conforms the coordinator to `WKImmersiveEnvironmentDelegate`, and hosts website-provided environments via `WebViewImmersiveEnvironmentView`.

For a detailed breakdown of the JS bridge and stereoscopic web playback pipeline, see [docs/web-vr-support.md](docs/web-vr-support.md).

### Media Server / DLNA (`NookPlay/Features/MediaServer/`)

- **SSDP Discovery (`DLNAServiceDiscovery`, `MediaServerView`, `MediaServerViewModel`):**
  - Auto-scans when switching to the **Server** tab (without re-scanning when popping back from a folder), with manual toolbar refresh and pull-to-refresh.
  - Searches `urn:schemas-upnp-org:device:MediaServer:1`, `urn:schemas-upnp-org:service:ContentDirectory:1`, `upnp:rootdevice`, and `ssdp:all`.
  - Deduplicates devices by normalized root USN / location identity, keeps all observed `LOCATION` URLs per device, and prioritizes reachable private LAN IPv4 addresses over link-local or loopback addresses.
  - Filters results to confirmed media servers exposing a `ContentDirectory` service.
- **ContentDirectory Browsing & Playback (`DLNAContentDirectoryBrowser`, `MediaServerBrowserView`, `DLNAPlayableMedia`):**
  - Issues SOAP `BrowseDirectChildren` requests against the server's ContentDirectory control URL and parses DIDL-Lite XML into containers and items.
  - Displays folders first (alphabetically sorted) with child counts, supports recursive folder navigation, disables non-playable metadata-only items, and hands playable stream URLs directly to the shared player pipeline.

### Player & Immersive Modes (`NookPlay/Features/Player/`)

- **System Player (`PlayerView`, `SystemVideoPlayer`, `PlayerViewModel`):**
  - Presents `AVPlayerViewController` inside a `fullScreenCover` with native transport controls and external display metadata.
  - Applies a configuration-based `AVVideoComposition` when a track's `preferredTransform` is non-identity so rotated videos display cleanly.
  - Provides **Nook** and **180° SBS** actions via `.immersiveEnvironmentPicker`.
- **Nook Custom Environment (Flat 2D, `.full` immersion):**
  - Loads `NookPlay/Resources/Scene.reality` (authored in `RealityAssets/RealityKitContent.realitycomposerpro`).
  - Fits `Video_Dock` to the video's aspect ratio within the `30 m × 12.5 m` docking region, widens/lengthens the live light-spill `Ground` plane, and mirrors an inverted `Ceiling` clone aligned to the screen plane.
  - **Persisted seat controls (`TheaterSeatSettings.swift`):** Adds a **Position** tab inside `AVPlayerViewController.customInfoViewControllers` with segmented presets for **Distance** (`Front`, `Middle`, `Behind`) and **Height** (`Ground`, `Balcony`), persisted in `UserDefaults` and animated smoothly via RealityKit `move(to:)`.
- **180° SBS VR Dome (`ImmersivePlayerView`, `StereoDomeMesh`, `StereoVideoRenderer`):**
  - Renders onto an inward-facing equirectangular hemisphere (`10 m` radius, `96 × 48` segments) centered at seated eye height (`y = 1.4 m`) in `.mixed` immersion.
  - Captures decoded frames via `AVPlayerItemVideoOutput` (`suppressesPlayerRendering = true`) and splits left/right halves on the GPU using Core Image (`CIContext(mtlDevice:)`) into two `bgra8Unorm_srgb` `LowLevelTexture`s bound to `NookPlay/Resources/StereoVideoMaterial.reality`.
  - **Floating controls (`StereoControlsBar`):** Glass capsule with play/pause, ±10 s skip, playback scrubber with a hover timestamp pill, and close button. Automatically fades out after 5 s of inactivity.
  - **Spatial gestures:**
    - Single tap on dome: toggle control bar visibility.
    - Double tap on dome: reset orientation and distance.
    - One-hand pinch and drag: rotate yaw (unbounded) and pitch (clamped to `±π/3` rad) with `2×` sensitivity.
    - Two-hand pinch (magnify): adjust viewing distance offset (`-6.0 m` to `+5.0 m`).
  - **Window lifecycle:** Unmounts `SystemVideoPlayer`, waits `250 ms` before opening the space, automatically dismisses `main-window` so the dome is unobstructed, and restores `main-window` on exit (including Digital Crown exit).

## Repository Layout

```text
NookPlay/
├── App/
│   ├── AppModel.swift
│   └── AppRoute.swift
├── Core/
│   ├── Models/               # PlaybackItemID, PlaybackSourceType, ResumeEntry
│   ├── Persistence/          # PlaybackProgressStore
│   └── Playback/             # PlayableMediaSource
├── Features/
│   ├── About/                # AboutView and bundled license text viewer
│   ├── LocalVideo/           # Files & Photos import, LocalVideoAccessManager
│   │   └── MKV/              # AetherEngine MKV player, subtitle overlay, Audio tab, track store, spill renderer
│   ├── MediaServer/          # SSDP discovery, ContentDirectory browser, DLNA models
│   ├── Player/               # SystemVideoPlayer, ImmersivePlayerView, Stereo*, TheaterSeatSettings
│   └── WebVideo/             # WKWebView bridge, WebBrowser*, WebEntryView, WebHistoryStore, WebImmersiveEnvironmentView
├── Resources/
│   ├── Licenses/             # Verbatim NookPlay and third-party license texts
│   ├── maple_plywood_basecolor.png
│   ├── Scene.reality
│   └── StereoVideoMaterial.reality
├── ContentView.swift
├── Info.plist
├── NookPlay.entitlements
└── NookPlayApp.swift
NookPlayTests/
RealityAssets/
└── RealityKitContent.realitycomposerpro/
docs/
├── custom-environments.md
├── mkv-support.md
└── web-vr-support.md
LICENSE
THIRD_PARTY_LICENSES.md
```

## Development

- **Format & lint Swift code:**
  ```bash
  make lint
  ```
  (Runs `swiftformat . --exclude Pods,Generated`.)
- **Build & run:** Open `NookPlay.xcodeproj` in Xcode (visionOS 27 SDK) and build the `NookPlay` scheme.

## Known Limitations & Deferred Work

- **Supported VR projection:** 180° side-by-side only (no 360° mode).
- **Local cross-launch reopening:** Security-scoped bookmark persistence on visionOS is not yet implemented, so local video access is session-scoped and resume entries are not yet surfaced as a playable Recent list in the UI.
- **Minimum window sizing:** Window minimum-size constraints are deferred (see TODO in `NookPlay/NookPlayApp.swift`).
- **DRM & web format limits:** FairPlay EME streams stay inside WebKit's native player; `.webm`, `.ogv`, and `.ogg` streams are excluded from native handoff.
- **Unimplemented placeholders:** `NookPlay/Features/SMB/` and `Packages/NookPlayStreamProtocol/` currently contain no source files.

## Licensing

NookPlay is licensed under the [MIT License](LICENSE). Third-party open-source components (including AetherEngine, FFmpegBuild, LibDovi, and Anime4K) and their exact pinned versions are documented in [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md) and viewable inside the app's **About** tab.
