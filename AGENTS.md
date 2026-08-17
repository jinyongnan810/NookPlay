# AGENTS.md

This file is the authoritative operating guide and architectural reference for AI agents working in the **NookPlay** repository. It defines project goals, codebase architecture, technology stack, coding standards, visionOS design principles, and verification workflows.

---

## 1. Project Overview

**NookPlay** is a native **visionOS** media player application tailored for **Apple Vision Pro**. It provides a clean, frictionless experience for watching video across three primary sources:

1. **Local Video**: Playing movies imported from the Files app (`UIDocumentPicker` / `.fileImporter`) or the Photos library (`PhotosPicker`) with session-managed security scoping and temporary caching.
2. **Web Video**: Browsing and watching video streams inside a native lightweight WebKit browser (`WKWebView`) with inline playback support.
3. **Media Server (DLNA / UPnP)**: Discovering local media servers via UPnP/SSDP multicast discovery, browsing ContentDirectory containers, and streaming media directly over the local network.

### Guiding Principles
- **Native visionOS UX**: Adhere to Apple Human Interface Guidelines for spatial computing. Favor system components (e.g. `AVPlayerViewController`, native sidebar tabs, standard visionOS button styling) over bespoke controls.
- **Full-Bleed Media Presentation**: Present media in clean, distraction-free fullscreen presentations (`fullScreenCover`) with seamless transition into spatial/immersive environments (`ImmersiveSpace`).
- **Structured Concurrency & Strict Safety**: Built targeting Swift 6.2 with strict concurrency checks enabled. No data races, no unstructured leaks, and no unvalidated `@unchecked Sendable` escapes.
- **Resilient & Sandboxed**: Defensive security-scoped file management, robust error handling, and clean cache eviction for imported assets.

---

## 2. Codebase Architecture & Directory Structure

```text
NookPlay/
├── App/
│   ├── NookPlayApp.swift            # App entry point, WindowGroup & ImmersiveSpace scene definitions, launch cleanup
│   ├── AppModel.swift               # Shared @Observable app state (navigation path, active player, immersive state)
│   └── AppRoute.swift               # Navigation destination enum for top-level routing
│
├── Core/
│   ├── Models/
│   │   ├── PlaybackItemID.swift     # Strongly-typed identifier for media items
│   │   ├── PlaybackSourceType.swift # Source discriminator (local, web, dlna)
│   │   └── ResumeEntry.swift        # Codable model for saving playback position & metadata
│   ├── Playback/
│   │   └── PlayableMediaSource.swift# Core protocol abstraction (PlayableMediaSource, AnyPlayableMediaSource)
│   └── Persistence/
│       └── PlaybackProgressStore.swift # UserDefaults-backed persistence for resume progress and recents
│
├── Features/
│   ├── LocalVideo/
│   │   ├── LocalPlayableMedia.swift     # PlayableMediaSource implementation for local files & photos
│   │   ├── LocalVideoPickerView.swift   # Files import & Photos picker UI, recents list
│   │   └── LocalVideoAccessManager.swift# Actor & security-scoped URL lifecycle, temporary cache cleanup
│   ├── WebVideo/
│   │   ├── WebEntryView.swift           # URL address input and bookmarks UI
│   │   ├── WebBrowserView.swift         # Web container view with navigation bar
│   │   ├── WebBrowserViewModel.swift    # @Observable coordinator for web browsing & URL normalization
│   │   ├── WKWebViewContainer.swift     # UIViewRepresentable wrapping WKWebView
│   │   └── WebPlayableMedia.swift       # PlayableMediaSource adapter for web-extracted streams
│   ├── MediaServer/
│   │   ├── MediaServerView.swift        # Top-level DLNA discovery & server list view
│   │   ├── MediaServerBrowserView.swift # Folder/container browsing view
│   │   ├── MediaServerViewModel.swift   # State coordinator for server discovery and hierarchy navigation
│   │   ├── DLNAServiceDiscovery.swift   # SSDP UDP multicast discovery & description XML parser
│   │   ├── DLNAContentDirectoryBrowser.swift # SOAP ContentDirectory:Browse query executor & DIDL parser
│   │   ├── DLNABrowseModels.swift       # Data models for containers, items, and XML representations
│   │   └── DLNAPlayableMedia.swift      # PlayableMediaSource implementation for DLNA endpoints
│   └── Player/
│       ├── PlayerView.swift             # Fullscreen player container view with immersive controls
│       ├── PlayerViewModel.swift        # Playback lifecycle, AVPlayer state, periodic progress saving
│       ├── SystemVideoPlayer.swift      # UIViewControllerRepresentable wrapping AVPlayerViewController
│       ├── ImmersivePlayerView.swift    # RealityKit / ImmersiveSpace player presentation
│       └── DemoMediaSource.swift        # Sample/preview fallback media source
│
├── Packages/
│   └── RealityKitContent/           # Reality Composer Pro package assets
│
└── NookPlayTests/
    └── NookPlayTests.swift          # Unit tests using Swift Testing (`import Testing`)
```

---

## 3. Technology Stack & Platform Specifications

| Component | Technology | Notes |
|---|---|---|
| **Platform** | visionOS 2.0+ (Apple Vision Pro) | Target spatial computing runtime |
| **Language** | Swift 6.2 | Strict Concurrency Checking (`-strict-concurrency=complete`) |
| **UI Framework** | SwiftUI | `.tabViewStyle(.sidebarAdaptable)`, `.fullScreenCover`, `ImmersiveSpace` |
| **State Management** | Swift Observation (`@Observable`) | Modern observation; no legacy `ObservableObject` / `@Published` |
| **Video Engine** | AVFoundation & AVKit | `AVPlayer`, `AVPlayerItem`, `AVPlayerViewController` |
| **Web Rendering** | WebKit | `WKWebView` with inline playback configuration |
| **Networking** | `Network.framework` & `URLSession` | SSDP multicast (UDP 1900), SOAP/XML HTTP queries |
| **Code Formatter** | SwiftFormat | Configured in `.swiftformat` (`make lint`) |

---

## 4. Coding Standards & Conventions

### 4.1 Swift Concurrency Best Practices
1. **Strict Concurrency Compliance**: Ensure all code compiles cleanly under Swift 6 concurrency rules.
2. **Actor Isolation**:
   - Mark UI-bound models, ViewModels, and state coordinators with `@MainActor`.
   - Use background `actor` types for isolated disk/network operations (e.g. `LocalVideoAccessManager`).
3. **Structured Concurrency**:
   - Always prefer structured concurrency (`withTaskGroup`, `async let`) over detached or unstructured tasks (`Task { }`).
   - Unstructured `Task { }` is permitted only at UI action boundaries (e.g. button click or SwiftUI `.task` modifier).
4. **No Unsound Escapes**:
   - Never silence concurrency diagnostics by applying `@unchecked Sendable` unless the type employs provable thread-safe internal locking/isolation.
5. **Actor Reentrancy**:
   - Check and re-validate state assumptions across every `await` suspension point in actors and MainActor types.
6. **Skills Reference**: Consult `.agents/skills/swift-concurrency-pro` for detailed concurrency patterns, async streams, actor isolation, and migration checks.

### 4.2 Swift Observation & State Modeling
- Annotate model and view model classes with `@Observable`.
- In SwiftUI views, store model instances using `@State private var model = ...` (never `@StateObject`).
- Inject models into child hierarchies using `.environment(model)` and access them via `@Environment(ModelType.self)`.
- Mark non-observable internal properties (such as observer tokens, notification registrations, timers, and storage managers) with `@ObservationIgnored`.

### 4.3 visionOS Design & Playback Guidelines
- **Use System Video Player UI**: Rely on `AVPlayerViewController` via `SystemVideoPlayer.swift`. Avoid building custom on-screen transport bars unless an explicit custom UX is required.
- **Windowed to Immersive Transition**: Share the single `AVPlayer` instance across `PlayerView` (windowed) and `ImmersivePlayerView` (`ImmersiveSpace`) via `AppModel`.
- **Standard Button & Control Styling**:
  ```swift
  .buttonStyle(.bordered)
  .buttonBorderShape(.roundedRectangle(radius: 24))
  .controlSize(.large)
  ```
- **Window Sizing**: Avoid fragile hardcoded scene constraints or minimum size overrides that visionOS does not reliably support. Ensure layouts are fluid and adapt gracefully to varying window dimensions.

### 4.4 Security-Scoped Files & Temporary Resource Management
- **Lifecycle Management**: Wrap security-scoped file URLs using `LocalVideoAccessManager` with explicit begin/end accessing calls.
- **Photos Picker Cache**: Photo library videos must be copied into the designated temporary playback cache directory (`LocalPlaybackCache`) and assigned a stable identifier for resume progress.
- **Stale Cache Cleanup**: Invoke `LocalVideoAccessManager.removeStaleTemporaryPlaybackFiles()` on app launch and upon item release.
- **Session-First Scope**: Do not assume macOS-style persistent security-scoped bookmarks function across launches on visionOS without validating on hardware.

### 4.5 Code Documentation & Organization
- Add clear doc comments (`/// ...`) for all structs, classes, protocols, public/internal properties, and functions.
- Separate logical sections within types using `// MARK: - Section Name` markers:
  ```swift
  // MARK: - State
  // MARK: - Dependencies
  // MARK: - Initialization
  // MARK: - Public API
  // MARK: - Private Helpers
  ```
- Keep files focused on a single responsibility.

---

## 5. Build, Test, and Lint Commands

### Code Formatting & Linting
Format the codebase using the configured SwiftFormat rules:
```bash
make lint
# Or directly:
swiftformat . --exclude Pods,Generated
```

### Building

- **Xcode Tooling**: Always use Xcode MCP tools (`BuildProject`, `RunAllTests`, `AddInfoPlist`, `XcodeRM`, etc.) for building, testing, and project configuration.
  - Do not use `xcodebuild` or other command-line tools for building or testing unless explicitly instructed.
---

## 6. AI Agent Guidelines & Workflow

When fulfilling tasks in this repository, agents must adhere to the following workflow:

1. **Understand First**:
   - Read relevant domain files and architecture context in `Core/` and `Features/` before proposing changes.
   - Review `codex-notes.md` and `implementation-plan.md` for historical decisions, runtime quirks, and known limits.
2. **Follow Existing Conventions**:
   - Maintain `@Observable` patterns, `@MainActor` annotations, and doc comments.
   - Respect visionOS native aesthetics and full-bleed player design.
3. **Verify Concurrency & Safety**:
   - Check all async methods, continuations, actor boundaries, and protocol conformances for Swift 6 strict concurrency correctness.
   - Verify cancellation propagation when creating async tasks.
4. **Format & Verify**:
   - Run `make lint` / `swiftformat .` after making code modifications.
   - Verify code compiles and passes tests when environment permissions allow.
5. **Preserve Documentation**:
   - Keep existing inline comments, docstrings, and architectural markdown files up to date when modifying behavior.
