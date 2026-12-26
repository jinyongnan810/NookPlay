# Web VR Support

NookPlay supports stereoscopic **180° side-by-side (SBS)** web VR playback on **visionOS 27.0+** using a native RealityKit `ImmersiveSpace`, alongside support for WebKit's native website-provided immersive environments.

Because `WKWebView` does not expose WebXR sessions for arbitrary browser-based VR players (e.g., WebGL/Three.js canvas players rendering a side-by-side stream), NookPlay intercepts eligible web streams and hands them off to a native stereoscopic player while leaving normal 2D and FairPlay DRM videos untouched inside the web view.

## Architecture Overview

NookPlay integrates two complementary immersive playback paths:

1. **Native 180° SBS VR Player (primary path for WebGL/MSE VR sites)**
   - Detects VR streams and WebGL VR players in `WKWebViewContainer`.
   - Forwards authenticated cookies and captured HTTP headers into `AVURLAsset` via `WebBrowserViewModel` and `WebPlayableMedia`.
   - Splits decoded SBS frames on the GPU into per-eye RealityKit textures using `StereoVideoRenderer`.
   - Renders frames onto an inward-facing equirectangular hemisphere built by `StereoDomeMesh` inside `ImmersivePlayerView`.
2. **WebKit Immersive Environments (visionOS 27 API)**
   - Enables `configuration.allowsImmersiveEnvironments = true` and conforms `WKWebViewContainer.Coordinator` to `WKImmersiveEnvironmentDelegate`.
   - Hosts website-provided `WKImmersiveEnvironment` instances via `WebViewImmersiveEnvironmentView` inside `WebImmersiveEnvironmentView` (`web-immersive-space`).

## Stream Interception & Authentication

At `.atDocumentStart`, `WKWebViewContainer` injects a bridge script (`nookPlayVideoBridge`) into all frames:

- **Direct & MSE/HLS discovery:** Hooks `fetch`, `XMLHttpRequest.open`, and `XMLHttpRequest.setRequestHeader` to capture master `.m3u8` manifests and license/key request headers (for example, `Authorization`), as well as direct `http`/`https` `<video>` sources on `loadedmetadata` and `play`.
- **Fullscreen hooks:** Wraps standard and WebKit-prefixed fullscreen entry points (`requestFullscreen`, `webkitRequestFullscreen`, `webkitRequestFullScreen`, `webkitEnterFullscreen`, `webkitEnterFullScreen`) on `HTMLVideoElement.prototype` and `Element.prototype`.
- **One-tap toolbar launch:** Valid detected VR streams populate `WebBrowserViewModel.detectedMediaSource`, surfacing a **VR 180°** toolbar button in `WebBrowserView` so users can enter VR directly without triggering web fullscreen.
- **Auth forwarding:** `WebBrowserViewModel.makeRequestHeaders(from:webView:)` builds `Referer`, `Origin`, and `User-Agent`, merges captured stream/key headers (excluding hop-by-hop headers `Host`, `Content-Length`, and `Connection`), mirrors WebKit cookies into `HTTPCookieStorage.shared`, and attaches matching `Cookie` headers for `AVURLAsset`. This allows `AVPlayer` to play cookie- and header-authenticated streams (including `SAMPLE-AES` HLS).

## Normal Video & FairPlay DRM Filtering

To avoid hijacking non-VR playback or breaking DRM-protected videos that `AVPlayer` cannot decrypt without a content key loader, both the JavaScript bridge and `WebBrowserViewModel` apply two-layer filtering:

### DRM Exclusions (never intercepted)
A stream is ignored completely when:
- Its URL starts with `skd://` or contains `_fp.m3u8`, `_fp/`, or `fairplay` (case-insensitive).
- The `<video>` element exposes active EME `video.mediaKeys`.

### Positive VR Signals (at least one required)
A non-DRM stream is treated as VR only when one of the following matches:
- **URL path segment:** `vr`, `vr180`, `vr360`, `sbs`, `180x180`, `equirect`, `equirectangular`, or `fisheye` (delimited by `/`, `_`, `-`, `.`, or string boundaries).
- **URL keyword:** `vr180`, `vr360`, `sbs`, `180x180`, `equirect`, `equirectangular`, or `fisheye` anywhere with delimiter boundaries (excluding bare `vr` in query parameters to avoid false positives).
- **WebGL VR player DOM:** Presence of `canvas[data-engine*="three"]` or `a-scene`, or a hidden/tiny `<video>` (`display: none`, `visibility: hidden`, or size `< 16 px`) paired with a visible `<canvas>` (`>= 150 × 150 px`).

When a video does not pass these checks, fullscreen calls fall through untouched to WebKit's native player, web media is never paused or suspended, and the **VR 180°** button stays hidden.

### Navigation & SPA State Reset
- Both JS (`origin + pathname` cache key) and Swift (`scheme://host/path` key in `WebBrowserViewModel`) clear cached stream URLs, headers, debounce state, and `detectedMediaSource` on route changes, including SPA `pushState`/`replaceState` navigation observed via KVO on `WKWebView.url` and `WKWebView.title`.

## Native 180° SBS Rendering Pipeline

1. **Dome Mesh (`StereoDomeMesh`)**
   - Projection mode: `StereoProjectionMode.sideBySide180` (180° horizontal span, facing `-Z`).
   - Geometry: Inward-facing equirectangular hemisphere with default `10.0 m` radius (`96 × 48` segments) and counter-clockwise inward winding.
   - Positioned at seated eye height (`y = 1.4 m`).
2. **GPU Frame Splitting (`StereoVideoRenderer`)**
   - Attaches `AVPlayerItemVideoOutput` requesting Metal-compatible `kCVPixelFormatType_32BGRA` buffers with `suppressesPlayerRendering = true`.
   - On each RealityKit `SceneEvents.Update`, checks for a new frame and splits the left and right halves using Core Image (`CIContext(mtlDevice:)`) into two `bgra8Unorm_srgb` `LowLevelTexture` instances inside a single Metal command buffer.
   - Binds both eye textures to the exported `StereoVideoMaterial` shader graph (`NookPlay/Resources/StereoVideoMaterial.reality`), which switches per eye and uses an unlit shader.
   - Keeps the material's default `writesDepth = true`, which is required for proper full-dome rendering inside visionOS `.full` immersion.

## Controls, Gestures & UX

- **Tap to toggle controls:** `StereoDomeMesh` carries a static mesh `CollisionComponent` and `InputTargetComponent`; a `SpatialTapGesture` on the dome toggles the floating glass control panel (`[0, 0.92, -1.6]`, tilted `-π/12` rad).
- **Floating control bar (`ImmersivePlayerView.stereoControlsBar`):**
  - Interactive playback scrubber `Slider` with `m:ss` / `h:mm:ss` timestamps (backed by `0.5 s` periodic updates).
  - Skip backward `10 s`, Play/Pause, skip forward `10 s`.
  - Conditional **Reset** button (shown when the dome has been rotated or zoomed).
  - **Exit VR** (returns to flat 2D playback) and **Done** (closes the video and restores the main window).
- **Spatial gestures:**
  - **One-hand pinch and drag** (`DragGesture(minimumDistance: 12)`): rotates the dome yaw (unbounded) and pitch (clamped to `±π/3` rad).
  - **Two-hand pinch** (`MagnifyGesture`): adjusts viewing distance offset along the dome's forward axis (`-6.0 m` to `+5.0 m`). Switching between one and two hands clears drag anchors to avoid rotation jumps.
- **Hands & system overlays:** `player-immersive-space` and `ImmersivePlayerView` keep `.upperLimbVisibility(.visible)` and `.persistentSystemOverlays(.visible)` so users can see their hands and adjust system volume/controls while in VR.
- **Window & SPA route preservation:**
  - Entering stereo VR unmounts `SystemVideoPlayer`, waits `250 ms` before opening `player-immersive-space`, and automatically dismisses `main-window` so nothing blocks the dome.
  - Exiting VR (via **Exit VR**, **Done**, or the Digital Crown) automatically reopens `main-window` and restores the active tab (`AppModel.selectedTab`), Web navigation stack (`webNavigationPath`), and last visited SPA URL (`lastVisitedWebURL`).
  - WebKit media playback is suspended on handoff (with unconditional `closeAllMediaPresentations()` retries at `150 ms`, `350 ms`, and `650 ms` to catch late fullscreen transitions) and resumed when returning to the browser.

## Browse History Integration

`WebEntryView` pairs a centered URL entry field (with an inline clear button) with a deduplicated recent history list persisted by `WebHistoryStore` (`UserDefaults` key `webBrowseHistory`, max `5` entries). URLs are canonicalized by scheme/host casing, default ports, fragments, and trailing slashes, and titles stay updated via KVO on `WKWebView.title`.

## Key Files

| File | Responsibility |
| --- | --- |
| `NookPlay/Features/WebVideo/WKWebViewContainer.swift` | `WKWebView` setup, JS interception bridge, DRM/VR filtering, `WKImmersiveEnvironmentDelegate` |
| `NookPlay/Features/WebVideo/WebBrowserViewModel.swift` | Navigation/SPA KVO, cookie & header forwarding, Swift-side VR/DRM guards, handoff & media suspension |
| `NookPlay/Features/WebVideo/WebBrowserView.swift` | Browser UI, **VR 180°** toolbar button, immersive space presentation |
| `NookPlay/Features/WebVideo/WebPlayableMedia.swift` | Media source adapter carrying forwarded `requestHeaders` |
| `NookPlay/Features/WebVideo/WebImmersiveEnvironmentView.swift` | visionOS 27 `WebViewImmersiveEnvironmentView` host |
| `NookPlay/Features/WebVideo/WebHistoryStore.swift` | Canonicalized 5-entry persisted browse history |
| `NookPlay/Features/Player/StereoDomeMesh.swift` | `StereoProjectionMode` and inward-facing 180° equirectangular dome mesh generator |
| `NookPlay/Features/Player/StereoVideoRenderer.swift` | `AVPlayerItemVideoOutput` capture and GPU SBS splitting into per-eye `LowLevelTexture`s |
| `NookPlay/Features/Player/ImmersivePlayerView.swift` | RealityKit dome scene, floating controls, scrubber, tap/drag/magnify gestures, window restoration |
| `NookPlay/Features/Player/PlayerView.swift` | Flat-to-VR transition, `SystemVideoPlayer` teardown, auto-dismissing `main-window` |
| `NookPlay/App/AppModel.swift` | Shared tab/web navigation preservation, stereo dismissal flags, immersive space state |
| `NookPlay/NookPlayApp.swift` | Declares `main-window`, `player-immersive-space`, and `web-immersive-space` scenes |

## Current Limitations

- **Supported projection:** 180° SBS only (360° mode is not included).
- **FairPlay EME streams:** Intentionally excluded from interception; they continue playing inside WebKit's native player.
- **Detection heuristic:** Non-DRM VR pages that use neither VR URL tokens nor a WebGL/Three.js/A-Frame canvas with a hidden `<video>` will not automatically trigger VR mode.
- **Minimum OS:** Requires visionOS 27.0+ for the WebKit immersive environment APIs.
