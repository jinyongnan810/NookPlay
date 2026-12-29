# DVD & Blu-ray Live Streaming Support

NookPlay streams physical **Blu-ray (`BDMV/`)** and **DVD-Video (`VIDEO_TS/`)** discs directly from a Mac's optical drive—with **no ripping step**—by pairing a lightweight macOS companion server (`tools/disc-server/disc_server.py`) with **[AetherEngine](https://github.com/superuser404notfound/AetherEngine) `7.87.0`** (`HTTPDiscDirectoryReader` + disc title/chapter APIs).

> **Why a Mac companion server is required:** Vision Pro cannot attach a USB optical drive, and AetherEngine intentionally does not ship CSS / AACS / BD+ decryption (nor interactive menus, BD-J, or multi-angle). MakeMKV `v2.1.0` also removed its built-in HTTP `Stream` server (`port 51000`), so the companion server calls MakeMKV's `libmmbd_new.dylib` directly via Python `ctypes`.

---

## Architecture Overview

```text
Optical Drive (USB on Mac)
         │
         ▼
tools/disc-server/disc_server.py  (macOS, zero pip dependencies)
 • Auto-detects mounted BDMV/ or VIDEO_TS/ under /Volumes
 • Decrypts Blu-ray .m2ts on the fly via libmmbd_new.dylib
   (6144-byte AACS aligned units)
 • Caches .mpls / .clpi / .bdmv / .ifo / .bup in RAM
 • Advertises _nookplay-disc._tcp via macOS /usr/bin/dns-sd
 • Serves GET /v1/disc, GET /v1/files/<path> (HTTP Range),
   and GET /stream/<file>
         │
         ▼  LAN (HTTP + Bonjour)
NookPlay (visionOS) — Server Tab
 • DiscServerDiscovery (NetServiceBrowser, MainActor.assumeIsolated)
 • DiscServerClient (GET /v1/disc manifest)
 • DirectStreamURLSheet ("Open URL" / "Save as Disc Server")
         │
         ▼  AnyPlayableMediaSource
   ┌─────┴────────────────────────────────────┐
   │ discDescriptor != nil                    │ discDescriptor == nil
   ▼                                          ▼
HTTPDiscDirectoryReader              Direct HTTP(S) URL
(engine.load(source: .custom(...)))  (engine.load(url:...))
 • Full HTTP Range seeking            • Toggleable options.isLive
 • Titles & chapters                  • Skips resume persistence
 • Disc track languages                 when isLiveStream == true
   └─────┬────────────────────────────────────┘
         ▼
    AetherEngine
   ┌─────┴──────────────────────────┐
   │ .loopback (H.264 / HEVC / HDR) │ .software (MPEG-2 / VC-1)
   ▼                                ▼
SystemVideoPlayer (AVPlayer)    AetherPlayerSurface
 • Native Nook docking &        • Windowed + Nook screen
   system environment docking     attachment & MKVTheaterSpillRenderer
 • Custom tabs: Position,       • Disc (Titles & Chapters) menus
   Audio, and Disc                in window & Nook controls
```

---

## Module Layout

### macOS Companion Server

| File | Responsibility |
| :--- | :--- |
| `tools/disc-server/disc_server.py` | Zero-dependency Python 3 HTTP `Range` server. Auto-detects `/Volumes/*` containing `BDMV/` or `VIDEO_TS/`, decrypts Blu-ray `.m2ts` via MakeMKV's `libmmbd_new.dylib`, caches navigation metadata in RAM, handles eject/swap, and broadcasts `_nookplay-disc._tcp` via `/usr/bin/dns-sd`. |
| `tools/disc-server/README.md` | Setup, `make up` / `make down` commands, log/PID locations, Vision Pro connection steps, and troubleshooting. |
| `Makefile` | Adds `make up` and `make down` targets (configurable via `DISC_SERVER_PORT`, defaulting to `8080`, PID at `/tmp/nookplay-disc-server.pid`, logs at `/tmp/nookplay-disc-server.log`). |

### visionOS App

| File | Responsibility |
| :--- | :--- |
| `NookPlay/Core/Models/PlaybackSourceType.swift` | Adds `case disc` so resume entries and track preferences are scoped per disc fingerprint. |
| `NookPlay/Core/Playback/PlayableMediaSource.swift` | Adds `isLiveStream: Bool = false` and pure-Foundation `DiscStreamKind`, `DiscStreamFile`, `DiscStreamDescriptor`, and `discDescriptor` on `AnyPlayableMediaSource` (keeping `Core/` free of `AetherEngine` imports). |
| `NookPlay/Features/DiscServer/DiscServerModels.swift` | Defines `DiscServerEndpoint`, `DiscManifestStatus`, `DiscManifest`, `DiscManifestFile`, and `makeMediaSource(baseURL:fallbackName:)` (resolving relative paths to percent-encoded `/v1/files/...` URLs). |
| `NookPlay/Features/DiscServer/DiscServerClient.swift` | Queries `GET /v1/disc` with a `15 s` timeout (to accommodate optical drive spin-up) and decodes `DiscManifest`. |
| `NookPlay/Features/DiscServer/DiscServerDiscovery.swift` | `@MainActor @Observable` `NetServiceBrowser` discovering `_nookplay-disc._tcp`, resolving IPv4 addresses via `getnameinfo(NI_NUMERICHOST)`, and using `MainActor.assumeIsolated` in delegate callbacks to satisfy Swift 6 `Sendable` checks. |
| `NookPlay/Features/DiscServer/DiscServerSectionView.swift` | `DiscServerViewModel` + `DiscServerSectionView` rendering the **Disc Drives** section on the **Server** tab, managing Bonjour + manual server URLs (`discServerManualBaseURL` in `UserDefaults`), manifest refreshes, and swipe-to-remove. |
| `NookPlay/Features/LocalVideo/MKV/MKVDiscInfoView.swift` | Custom `"Disc"` tab hosted inside `AVPlayerViewController.customInfoViewControllers` displaying selectable **Titles** (duration, chapter count, playlist) and **Chapters** (start timestamps). |
| `NookPlay/Features/MediaServer/MediaServerView.swift` | Hosts `DiscServerSectionView` above DLNA servers, observes Bonjour discoveries at the always-mounted parent view to auto-fetch `/v1/disc`, and adds the **Open URL** toolbar sheet (`DirectStreamURLSheet`) with **Live stream** toggle and **Save as Disc Server**. |
| `NookPlay/Features/LocalVideo/MKV/MKVPlayerViewModel.swift` | Instantiates `HTTPDiscDirectoryReader` for `discDescriptor` sources, sets `options.isLive = mediaSource.isLiveStream` (skipping resume save/restore when live), mirrors `engine.$discTitles`, `$selectedDiscTitle`, and `$discChapters`, and exposes `selectDiscTitle(id:)` / `selectDiscChapter(id:)`. |
| `NookPlay/Features/Player/SystemVideoPlayer.swift` | Generalizes `extraInfoTab` to `extraInfoTabs: [PlayerInfoTab]` (keyed by tab title) so **Position**, **Audio**, and **Disc** coexist inside `AVPlayerViewController`. |
| `NookPlay/Features/LocalVideo/MKV/MKVPlayerView.swift` | Extracts `nativeInfoTabs` for `.loopback` routes and adds a **Disc** (Titles + Chapters) menu on `.software` routes. |
| `NookPlay/Features/Player/ImmersivePlayerView.swift` | Adds a **Disc** (Titles + Chapters) menu to `mkv-software-controls` when playing a disc on `.software` inside **Nook**. |
| `NookPlay/Info.plist` | Declares `_nookplay-disc._tcp` under `NSBonjourServices` alongside `_nookplayauth._tcp` (`NSAllowsLocalNetworking = true` is already enabled). |

---

## Mac Companion Server (`tools/disc-server/disc_server.py`)

### HTTP Endpoints

| Endpoint | Method | Purpose |
| :--- | :--- | :--- |
| `/` | `GET`, `HEAD` | Human-readable HTML page showing the mounted disc label, fingerprint, and clickable `/stream/<file>` URLs. |
| `/v1/disc` | `GET`, `HEAD` | JSON manifest with `status` (`ready` / `empty` / `error`), `serverName`, `kind` (`bluray` / `dvd`), `label`, `fingerprint`, `error`, `files` (`[{ path, size }]`), and `streams`. Always returned with `Cache-Control: no-store`. |
| `/v1/files/<path>` | `GET`, `HEAD` | Serves decrypted file bytes for any relative path under `BDMV/` or `VIDEO_TS/` with full HTTP `Range` (`206 Partial Content`, `Accept-Ranges: bytes`, `Content-Range`, `416` on invalid range). |
| `/stream/<file>` | `GET`, `HEAD` | Shortcut serving `BDMV/STREAM/<file>` (or `VIDEO_TS/<file>`) with identical `Range` and decryption logic for direct **Open URL** testing. |

### On-the-Fly AACS Decryption

* Loads `/Applications/MakeMKV.app/Contents/lib/libmmbd_new.dylib` via `ctypes.CDLL` using the `libaacs`-compatible symbols: `aacs_open`, `aacs_select_title`, `aacs_decrypt_unit`, `aacs_get_mkb_version`, and `aacs_close`.
* **Unit alignment:** AACS encrypts `.m2ts` files in **6144-byte aligned units** (`32 × 192`-byte M2TS packets). For any HTTP `Range: bytes=start-end`, the server:
  1. Rounds `start` down to the nearest `6144`-byte boundary.
  2. Reads in batches aligned to `6144` bytes (`84 × 6144 ≈ 516 KB` max per read under `drive_lock`).
  3. Decrypts each complete `6144`-byte unit in place via `aacs_decrypt_unit`.
  4. Slices off the leading/trailing bytes outside `[start, end]` before writing to the socket.
* Handles `Range: bytes=0-0` probes cleanly with `206 Partial Content`, satisfying `HTTPDiscIOReader`'s response-head validation (which rejects `200 OK` on media clips).
* **Metadata RAM cache:** Small unencrypted files (`.mpls`, `.clpi`, `.bdmv`, `.ifo`, `.bup`, up to `4 MB` each) are read into memory once on disc insert so AetherEngine's playlist scan never seeks the physical laser head repeatedly.
* **Disc identity & swap handling:** Re-checks `/Volumes` at most every `2 s`, closes the old `libmmbd` handle on eject/swap, returns `410 Gone` for vanished files, and computes a deterministic 16-hex-char SHA-256 `fingerprint` from `kind`, `label`, and sorted `(path, size)` entries.

### Server Lifecycle (`Makefile`)

* **`make up`**: Launches `python3 -u tools/disc-server/disc_server.py --port $(DISC_SERVER_PORT)` with `nohup`, redirecting output to `/tmp/nookplay-disc-server.log` and storing the PID in `/tmp/nookplay-disc-server.pid`. Skips launching if already alive.
* **`make down`**: Sends `SIGTERM` so Python shuts down `dns-sd` and closes `libmmbd` cleanly. Because `aacs_open(...)` runs in C and can temporarily defer signal delivery while the optical drive initializes, `make down` waits up to `~1.8 s`, falls back to `SIGKILL` if still alive, and cleans up any matching `dns-sd -R.*_nookplay-disc._tcp` helper.

---

## Direct Stream URL & Virtual Disc Flows

### Virtual Disc Mode (`HTTPDiscDirectoryReader`)

1. `DiscServerDiscovery` finds `_nookplay-disc._tcp` on the LAN (or the user saves `http://<mac-ip>:8080` via **Open URL → Save as Disc Server**).
2. `MediaServerView` observes `discViewModel.discovery.discoveredServers` and fetches `GET /v1/disc` automatically.
3. Tapping **Play** builds an `AnyPlayableMediaSource` with `PlaybackSourceType.disc` (keyed by the disc's `fingerprint`) and a populated `DiscStreamDescriptor`.
4. `MKVPlayerViewModel` constructs `HTTPDiscDirectoryReader(files:preferredPlaylist:httpHeaders:)` and calls `engine.load(source: .custom(directoryReader), ...)`.
5. AetherEngine parses `BDMV/PLAYLIST/*.mpls` or `VIDEO_TS/*.IFO` directly over HTTP, backfills track languages, populates `discTitles` and `discChapters`, seeks via EP maps / `VTS_TMAPT`, and serves PGS/DVD bitmap subtitles through NookPlay's existing overlay pipeline.

### Direct URL Mode (**Open URL**)

* Accessible from the **Server** tab toolbar (`link.badge.plus`) even when no DLNA or Bonjour servers are present.
* Persists the last URL (`directStreamLastURL`) and **Live stream** toggle (`directStreamIsLive`).
* When **Live stream** is enabled, `MKVPlayerViewModel` sets `options.isLive = true` and skips both restoring and saving resume progress.
* Uses `onDismiss` deferred launch so dismissing the sheet and presenting the fullscreen player cover never collide on visionOS.

---

## Docking Behavior (Nook vs. System Environments)

Because AetherEngine routes each disc's main video codec automatically, docking depends on the disc's codec rather than the transport:

| Disc format | Typical codec | AetherEngine route | NookPlay **Nook** | Apple **system environments** |
| :--- | :--- | :--- | :--- | :--- |
| Blu-ray / UHD BD | H.264, HEVC (incl. HDR10 / DV) | `.loopback` (`AVPlayer`) | Yes — native `DockingRegionComponent` + live spill | **Yes** (real `AVPlayer`) |
| DVD | MPEG-2 | `.software` (`AetherPlayerSurface`) | **Yes** — RealityKit attachment + `MKVTheaterSpillRenderer` | **No** (no `AVPlayer` backend) |
| Older Blu-ray | VC-1 | `.software` (`AetherPlayerSurface`) | **Yes** — RealityKit attachment + `MKVTheaterSpillRenderer` | **No** |

---

## Verified Test Case

Tested end-to-end against a physical encrypted Blu-ray (`24_S6_D3`, AACS MKB v57, `BD-RE MATSHITA BD-MLT UJ260AF`):

* **Files indexed:** 586 BDMV files (324 metadata files cached in RAM, fingerprint `a6514f0d48ef1da2`).
* **Decryption sanity check:** `32/32` valid `0x47` M2TS sync bytes per 6144-byte AACS unit via `libmmbd_new.dylib`.
* **HTTP `Range` probe:** `206 Partial Content`, `Accept-Ranges: bytes`, `Content-Range: bytes 0-0/9626714112`.
* **Stream contents (`ffprobe`):** `h264` `1920×1080`, 2 × `ac3` 5.1, 3 × `hdmv_pgs_subtitle`, duration `2629.7 s`.
* **Bonjour:** `_nookplay-disc._tcp.local` verified via `dns-sd -B`.
* **Playback:** Confirmed playing in NookPlay on Vision Pro.

---

## Known Limitations & Deferred Work

* **CSS-encrypted retail DVDs:** Unencrypted `VIDEO_TS` folders are served directly, but CSS-encrypted retail DVDs require integrating `libdvdcss` on the Mac companion server.
* **BD+ Blu-rays:** Discs using `BDSVM/` (BD+) have not been wired through `bdplus_*` calls yet; AACS-only discs work via `aacs_decrypt_unit`.
* **No disc menus, BD-J, or multi-angle:** Matches AetherEngine's disc reader scope; title and chapter selection is handled through NookPlay's **Disc** tab / menu.
* **System-environment docking for MPEG-2 / VC-1:** Would require optional live VideoToolbox H.264/HEVC transcoding on the Mac companion server.
* **MakeMKV activation & packaging:** MakeMKV must be installed and launched once on the Mac so its evaluation/registration is active; `libmmbd_new.dylib` is loaded at runtime and is not bundled. Packaging as a standalone Mac menu bar `.app` (Swift `NWListener` + `DiskArbitration` + runtime `dlopen`) is deferred until the feature is ready for release.
* **Per-title resume on multi-episode discs:** Resume progress is currently keyed per disc `fingerprint` rather than `(fingerprint, discPlaylist)`.
