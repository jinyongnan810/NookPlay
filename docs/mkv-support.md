# MKV Support

NookPlay plays **Matroska (`.mkv` / `.mk3d`)** files from local storage/SMB-mounted Files shares and DLNA media servers using **[AetherEngine](https://github.com/superuser404notfound/AetherEngine) `7.87.0`** (`LGPL-3.0 + App Store / DRM Exception`), while keeping **all normal `AVPlayer`-playable videos** (MP4, MOV, M4V, Photos Library, HLS/web streams, DLNA MP4/HLS) completely untouched on their existing playback path.

---

## Architecture Overview

```text
Local Files / DLNA Item
         │
         ▼  MKVPlaybackSupport.isMKV(url:displayFilename:mimeType:)
   ┌─────┴──────────────────────────┐
   │ false                          │ true
   ▼                                ▼
Existing AVPlayer path        MKVPlayerView / MKVPlayerViewModel
(PlayerView + PlayerViewModel) (Lazy shared AetherEngine instance)
   100% untouched                   │
                        ┌───────────┴────────────┐
                        ▼                        ▼
              .loopback route            .software route
         (H.264 / HEVC / HDR / DV)    (VC-1 / AV1 / VP9 / MPEG-2)
         • FFmpeg demux + fMP4/HLS    • libavcodec / dav1d decode
         • Real AVPlayer output       • AetherPlayerSurface
         • Native Nook docking &        (AVSampleBufferDisplayLayer)
           live light spill           • Window dismissed in Nook;
         • Custom Audio info tab        screen + controls mounted in
         • Native WebVTT text subs      ImmersiveSpace attachments
           & contentOverlayView PGS   • Textured Maple_Plywood spill
           bitmap subs                  via MKVTheaterSpillRenderer
```

---

## Module Layout

| File | Responsibility |
| :--- | :--- |
| `NookPlay/Features/LocalVideo/MKV/MKVPlaybackSupport.swift` | Detects `.mkv`/`.mk3d` extensions and `video/x-matroska` / `video/matroska` MIME types, exposes Matroska `UTType` for `.fileImporter`, and checks filename-only 180° SBS hints (skipping MP4 box scanning). |
| `NookPlay/Features/LocalVideo/MKV/MKVPlayerViewModel.swift` | Manages a single lazy shared `AetherEngine` instance, mirrors Combine publishers (`$state`, `$videoRoute`, `$currentAVPlayer`, `$currentAVPlayerItem`, `$audioTracks`, `$subtitleTracks`, `$subtitleCues`, `clock.$sourceTime`, `$nativeSubtitleRenditionsServed`), tracks display aspect ratio, formats track/codec labels, syncs AVKit subtitle selection, and coordinates resume/track persistence. |
| `NookPlay/Features/LocalVideo/MKV/MKVPlayerView.swift` | Hosts `SystemVideoPlayer` on `.loopback` routes and `AetherPlayerSurface` + auto-hiding glass transport controls on `.software` routes. Handles entering/exiting **Nook** (dismissing the main window on `.software`) and 180° SBS VR (on `.loopback`). |
| `NookPlay/Features/LocalVideo/MKV/MKVSubtitleOverlayView.swift` | Renders `.text`, styled `.richText` (`bold`/`italic`/`underline`/`strikethrough`/color), and decoded `.image` (PGS/DVB/DVD bitmap) cues aligned to the aspect-fitted video rectangle using `SwiftUI` `Text` interpolation. |
| `NookPlay/Features/LocalVideo/MKV/MKVAudioTracksInfoView.swift` | Custom `"Audio"` tab installed inside `AVPlayerViewController.customInfoViewControllers` alongside `"Position"`, providing exact single-selection checkmarks, language + track titles, and codec/channel badges (`Atmos`, `DTS:X`, `7.1`, `5.1`, `2.0`). |
| `NookPlay/Features/LocalVideo/MKV/MKVTrackPreferencesStore.swift` | `actor` persisting global subtitle default-on (`UserDefaults`: `mkvSubtitlesEnabledByDefault`, defaulting to `true`) and per-video `audioTrackID`, `subtitleTrackID`, `subtitleLanguage`, and `subtitlesEnabled` (`Application Support/NookPlay/mkv-track-preferences.json`). |
| `NookPlay/Features/LocalVideo/MKV/MKVTheaterSpillRenderer.swift` | Renders subtle, stripe-free floor and ceiling wood-grain light spill for `.software` MKVs inside Nook using the bundled `maple_plywood_basecolor.png` texture and live `AetherEngine.installVideoFrameTap` frames composited on the GPU. |

Additional minimal integration points:
- `AppModel.swift` & `ContentView.swift` — separate `activeMKVViewModel` / `isMKVPlayerPresented` state and dedicated `.fullScreenCover`.
- `LocalVideoPickerView.swift` & `MediaServerBrowserView.swift` — route only MKV items to `presentMKVPlayer(...)`.
- `SystemVideoPlayer.swift` — optional `overlayContent: AnyView? = nil` (`contentOverlayView`) and `extraInfoTab: PlayerInfoTab? = nil` (`customInfoViewControllers`), both defaulting to `nil`.
- `ImmersivePlayerView.swift` — mounts `mkv-software-screen`, `mkv-software-controls`, and `MKVTheaterSpillRenderer` only when `isSoftwareMKVInTheater` is `true`.

---

## Dual Playback Routes

### 1. `.loopback` Route (Native `AVPlayer`)
Used automatically for Apple-supported video codecs (**H.264, HEVC, HDR10, HLG, Dolby Vision**, and hardware-decodable AV1), including MKVs with **DTS / DTS-HD MA / TrueHD / Atmos / FLAC / PCM** audio (which AetherEngine bridges automatically).

- AetherEngine demuxes with FFmpeg and serves local HLS/fMP4 over loopback.
- `engine.$currentAVPlayer` is handed directly to `SystemVideoPlayer` (`AVPlayerViewController`).
- **Native Nook docking** (`DockingRegionComponent`), **live `ND_realitykit_light_spill_diffuse`**, the **Position** seat tab, native transport controls, and **180° SBS VR** (`StereoVideoRenderer`) all work identically to MP4 playback.

> **Observer timing detail:** `AetherEngine.$currentAVPlayer` emits before `player.currentItem` is attached. `MKVPlayerViewModel` therefore subscribes to **`engine.$currentAVPlayerItem`** to attach both `presentationSize` KVO and `AVPlayerItem.mediaSelectionDidChangeNotification` observers reliably.

### 2. `.software` Route (`AetherPlayerSurface`)
Used automatically when Apple's `AVPlayer` / `VideoToolbox` cannot decode the video codec (for example, **SMPTE VC-1**, software **AV1**, **VP9**, or **MPEG-2**).

- **Windowed:** `AetherPlayerSurface` (`AVSampleBufferDisplayLayer`) renders with an aspect-fitted `MKVSubtitleOverlayView` and auto-hiding top/bottom glass controls (audio & subtitle menus, play/pause, ±10 s skip, scrubber, **Nook** toggle, close).
- **Inside Nook (`.full` immersion):**
  - `MKVPlayerView` dismisses `main-window` (restored on exit or Digital Crown press).
  - `ImmersivePlayerView` disables `DockingRegionComponent` and hides the `AVPlayer`-only `Ground`/`Ceiling` nodes.
  - A `mkv-software-screen` RealityKit `Attachment` displays `AetherPlayerSurface` + `MKVSubtitleOverlayView`, measured via `visualBounds(relativeTo:).extents` to fit tightly against the floor and ceiling (`softwareScreenGapMeters = 0.06 m`).
  - A floating `mkv-software-controls` attachment (`[0, 0.90, -1.52]`, tilted `-π/12` rad around X) provides playback scrubbing, **Audio** and **Subtitle** pickers, an inline **Seat** (`Distance` / `Height`) panel, **Exit Nook**, and **Close Video** (5 s auto-hide, toggled by tapping the screen).

*(Route detection strictly checks `videoRoute == .software` so transient startup states on `.loopback` never trigger software-mode teardown of `DockingRegionComponent`.)*

---

## Subtitles

### Text Subtitles (SRT / ASS / WebVTT)
- On `.loopback`: `LoadOptions.prepareNativeSubtitles = true` and **`LoadOptions.eagerNativeSubtitleReaders = true`** expose every text track as a native HLS WebVTT rendition and populate segments immediately so AVKit never caches empty `.vtt` files.
- On `.software`: rendered directly via `MKVSubtitleOverlayView` against `engine.clock.$sourceTime` (AetherEngine stamps cues in raw source PTS), preserving bold, italic, underline, strikethrough, RGB color, and ASS vertical alignment.

### Bitmap Subtitles (PGS / DVD / DVB)
- Calling `setNativeSubtitleRendering(true)` on a bitmap track arms AetherEngine's Vision OCR worker (`subtitleOCRLeadSeconds = 240`), pulling hundreds of MB and stalling selection for up to 4 minutes.
- To make bitmap subtitles **instant and pixel-accurate**:
  - `MKVPlayerViewModel.activateSubtitle(trackID:on:)` keeps `setNativeSubtitleRendering(false)` and calls **`setNativeSubtitleSelected(track: ordinal, markerOnly: true)`** so AVKit's menu shows the checkmark and offers **Off** with **zero OCR wait**.
  - `MKVSubtitleOverlayView` draws the decoded `CGImage` at its authored `canvasSize` coordinates.
  - On `.loopback`, `MKVSubtitleOverlayView` is hosted inside **`AVPlayerViewController.contentOverlayView`** (via `SystemVideoPlayer.overlayContent`), which stays visible and pixel-locked to the video plane **both in the window and inside docked Nook**.

### Syncing AVKit's Built-In Subtitle Menu
- When no host selection is active, AetherEngine's `nativeLegibleDeselectPin` reverts manual AVKit taps and emits `engine.systemCaptionRequest`. `MKVPlayerViewModel` subscribes to `systemCaptionRequest` to activate and persist the chosen track immediately.
- Once a selection is active, the pin stands down; `MKVPlayerViewModel` observes `AVPlayerItem.mediaSelectionDidChangeNotification` (via `engine.$currentAVPlayerItem`) to catch both **Off** and direct **Track A → Track B** switches (with a `0.4 s` re-entrancy guard `suppressMediaSelectionSyncUntil`).

---

## Audio Track Selection & Formatting

- On `.loopback`, `LoadOptions.nativeAudioTrackMenu` is intentionally kept `false`: AVKit's loopback audio menu strips codec/channel info, falls back to the device locale for untagged tracks, and can show all untagged tracks checked.
- Instead, **`MKVAudioTracksInfoView`** mounts as a custom **`Audio`** tab in `AVPlayerViewController.customInfoViewControllers` (visible in both the window and docked Nook alongside **`Position`**):
  - Single checkmark driven strictly by `activeAudioTrackIndex == track.id`.
  - Combined `language · title` heading (`displayLanguage(for:)` ignores empty/`"und"` values; falls back to `"Track N"` when untagged).
  - Readable codec & channel details (`TrueHD Atmos 7.1`, `E-AC-3 Atmos`, `DTS:X`, `DTS 5.1`, `AC-3 5.1`, `PCM 24-bit 2.0`, `FLAC`, `ALAC`, `AAC`, `Opus`, etc.) plus trailing badges (`Atmos`, `DTS:X`, `7.1`, `5.1`, `2.0`).
- The same formatting helpers power the **Audio** menus on `.software` routes.

---

## Track Preferences & Default-On Subtitles

- **`MKVTrackPreferencesStore`** persists:
  - Global `mkvSubtitlesEnabledByDefault` in `UserDefaults` (defaults to **`true`**, updated whenever subtitles are turned on or off).
  - Per-video `MKVTrackPreference` (`audioTrackID`, `subtitleTrackID`, `subtitleLanguage`, `subtitlesEnabled`) in `Application Support/NookPlay/mkv-track-preferences.json`, keyed by `PlaybackItemID.storageKey`.
- Marked `nonisolated` so its synthesized `init()` compiles cleanly inside the actor under approachable concurrency.
- On load:
  - Saved `audioTrackID` passes straight to `engine.load(..., audioSourceStreamIndex:)` (zero extra reload).
  - Saved `subtitleTrackID` passes to `options.initialSubtitleTrackID` (and `subtitleLanguage` to `options.nativeSubtitlePreferredLanguages` so AVKit marks the saved track `DEFAULT=YES`).
  - With no per-video override and global default **on**, `Locale.preferredLanguages` (fallback `"en"`) drives initial selection, falling back to the container default or first subtitle track if none match.

---

## Software-Mode Nook Light Spill (`MKVTheaterSpillRenderer`)

Because `Scene.reality`'s `ND_realitykit_light_spill_diffuse` node only reacts to a docked `AVPlayer`, `.software` MKVs output pure `#000000` on the original `Ground` and `Ceiling` planes. `MKVTheaterSpillRenderer` replaces them visually while `.software` Nook mode is active (restoring `Ground` and `Ceiling` untouched afterwards):

- **Real wood texture:** Bundles `NookPlay/Resources/maple_plywood_basecolor.png` (`1024×1024`, exported from `RealityAssets/.../Scene.import/textures/plywood_maple_lum_bc...`), trims `6%` off each border to eliminate dark panel seams, and maps it once across each plane (no tiling grid).
- **Stripe-free diffuse wash:** Consumes `AetherEngine.installVideoFrameTap(maxFPS: 12, maxWidth: 48)`, averages the bottom (`58%–100%`) strip for the floor and top (`0%–42%`) strip for the ceiling (X-mirrored for the `180°` Z-rotated ceiling), runs a two-pass horizontal box blur (`radius: 11`), and blends smoothly into a room average with depth.
- **GPU compositing:** Pre-bakes `wood × ellipticalAttenuation × 0.56` once, then multiplies it against the blurred glow each frame via Core Image (`CIContext(mtlDevice:)` + `CIMultiplyCompositing`) into `512×512` `bgra8Unorm_srgb` `LowLevelTexture`s.
- **Geometry:** Planes pin their back edge cleanly at `z = screenZ` (`backEdgeBehindScreenMeters = 0.0`) and span `2.0×` screen width (minimum `36 m`) × `38 m` depth so side and viewer edges fade smoothly to `#000000` without peeking behind the screen.

---

## Licensing & Bundled Frameworks

- NookPlay uses **AetherEngine `7.87.0`** (`LGPL-3.0 + App Store / DRM Exception`), **FFmpegBuild `4.4.0`** (`LGPL-2.1+` dynamic frameworks embedded in `NookPlay.app/Frameworks/`), **LibDovi `2.3.0`** (`MIT`), and **Anime4K** (`MIT` kernels inside AetherEngine).
- Optional codec traits (`TrueHDObjectAudio`, `DTSXObjectAudio`, `DualLayerDolbyVision`, `BitstreamMediaClock`) and `AetherEngineSMB` are **not** enabled.
- All verbatim license texts are bundled under `NookPlay/Resources/Licenses/` and viewable in the **About** tab (`AboutView.swift`). See [THIRD_PARTY_LICENSES.md](../THIRD_PARTY_LICENSES.md) and [LICENSE](../LICENSE).

---

## Known Limitations

- **Software-mode ambient spill on DV Profile 5 / AV1 Profile 10:** On `.software` routes, ambient spill uses `installVideoFrameTap` (which returns `nil` during Dolby Vision Profile 5 / AV1 Profile 10 software frames; in that case the subtle wood-grain fallback glow remains active).
- **Real-device validation:** Hardware loopback routing, AVKit `contentOverlayView` docking, and `visualBounds` attachment alignment should be validated on Apple Vision Pro.
