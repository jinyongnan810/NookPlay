# Custom Environments

NookPlay renders its custom **flat 2D theater environment** and **stereoscopic 180° SBS material** using **Reality Composer Pro 3.1** (standalone authoring format) and pre-exported `.reality` runtime archives bundled inside `NookPlay.app`.

---

## Repository Layout

| Path | Role |
| :--- | :--- |
| `RealityAssets/RealityKitContent.realitycomposerpro` | Source Reality Composer Pro 3.1 authoring project (kept **outside** `NookPlay/` so Xcode's `PBXFileSystemSynchronizedRootGroup` does not copy authoring files into the app bundle). |
| `NookPlay/Resources/Scene.reality` | Exported runtime scene for flat 2D docked theater playback (`Video_Dock`, `Ground`, and `Maple_Plywood` shader). |
| `NookPlay/Resources/StereoVideoMaterial.reality` | Exported carrier entity (`plane`) carrying the `StereoVideoMaterial` shader graph for 180° SBS VR playback. |
| `NookPlay/Features/Player/ImmersivePlayerView.swift` | Loads `Scene.reality`, mirrors `Ground` onto the ceiling, scales spill footprint, and updates seat/aspect-ratio layout. |
| `NookPlay/Features/Player/TheaterSeatSettings.swift` | Defines `TheaterSeatPosition` and `TheaterSeatHeight` presets and `TheaterSeatControlsView`. |
| `NookPlay/Features/Player/StereoVideoRenderer.swift` | Loads `StereoVideoMaterial.reality`, extracts the embedded `ShaderGraphMaterial`, and binds per-eye `LowLevelTexture` frames. |

> The legacy `Packages/RealityKitContent/` Swift package (`.rkassets` + `realityKitContentBundle`) was removed after migration. All runtime assets now load from `Bundle.main`.

---

## Runtime Assets & Loading

### 1. Flat 2D Theater (`Scene.reality`)

- Loaded via `Entity(named: "Scene")` inside `ImmersivePlayerView`.
- Contains two key entities under `Root`:
  - **`Video_Dock` → `Player`**: carries `DockingRegionComponent` (fixed **`2.4:1`** bounding region, width **`30 m`**, height **`12.5 m`**; default center `(0, 8, -22)`).
    - visionOS aspect-fits any docked video inside `30 × 12.5 m`, so portrait (`9:16`), `4:3`, `16:9`, and `2.4:1` videos all cap at **`12.5 m`** tall.
  - **`Ground`**: `50 m × 50 m` horizontal mesh (`local x ∈ [-2.5, 2.5]`, `y = 0`, `local z ∈ [-2.0, 3.0]`, scale `(10, 10, 10)`, positioned at `(0, 0, -22)`).
    - Uses `Maple_Plywood` material with `ND_realitykit_light_spill_diffuse` for live docked-video light spill.

#### Runtime Ceiling Mirror & Spill Scaling

Instead of duplicating `Ground` inside RCP 3.1, `ImmersivePlayerView.installTheaterSpillIfNeeded(in:)` configures both surfaces at runtime:

- **Spill footprint scaling** (from `Ground`'s base scale):
  - `spillWidthScale = 1.35` (widens glow across the docked video width).
  - `spillDepthScale = 1.45` (extends glow forward toward the viewer).
  - Because `local z = 0` is the entity origin and aligns with the screen plane, scaling `Z` leaves the bright edge pinned cleanly at the screen.
- **Inverted ceiling clone**:
  - Clones `Ground` recursively as `Ceiling` with the same scale.
  - Rotates **`180°` around Z** (`simd_quatf(angle: .pi, axis: [0, 0, 1]) * ground.orientation`) — **not X** — so normals flip downward while preserving the asymmetric `local z ∈ [-2.0, 3.0]` footprint aligned with the floor.
  - *(Note: rotating around Z mirrors the diffuse spill horizontally on the ceiling, which is soft and unobtrusive.)*
- **Tight screen clearance (`screenGapMeters = 0.12`)**:
  - `renderedHeight = min(12.5, 30 / aspectRatio)`
  - `dockCenterY = floorY + 0.12 + renderedHeight / 2`
  - `ceilingY = dockCenterY + renderedHeight / 2 + 0.12`
  - Positions floor, screen, and ceiling with a `12 cm` gap on both top and bottom.

#### Moving Seat Position & Height (`TheaterSeatSettings.swift`, `SystemVideoPlayer.swift`, `AppModel.swift`)

Users can reposition their seat inside the flat 2D theater without leaving playback:

| Preset | Type | World Coordinate |
| :--- | :--- | :--- |
| `front` | `TheaterSeatPosition` | `z = -12.5 m` *(closest row, larger apparent screen)* |
| `middle` *(default)* | `TheaterSeatPosition` | `z = -17.0 m` *(balanced mid-theater row)* |
| `behind` | `TheaterSeatPosition` | `z = -22.0 m` *(original `Scene.reality` depth)* |
| `ground` *(default)* | `TheaterSeatHeight` | `floorY = 0.0 m` *(floor-level seating)* |
| `balcony` | `TheaterSeatHeight` | `floorY = -5.0 m` *(shifts room down for balcony feel)* |

- **In-player UI:** `SystemVideoPlayer` attaches a retained `UIHostingController<TheaterSeatControlsView>` (titled **`"Position"`**) to `AVPlayerViewController.customInfoViewControllers` during flat 2D playback, exposing segmented **Distance** and **Height** pickers. The custom tab is cleared automatically when leaving flat 2D mode.
- **Persistence:** `AppModel.theaterSeatPosition` and `AppModel.theaterSeatHeight` persist to `UserDefaults` under `"theaterSeatPosition"` and `"theaterSeatHeight"` and restore on launch.
- **Coordinated entity movement:** Rather than moving the viewer camera, `ImmersivePlayerView.updateTheaterLayout(for:position:height:animated:)` computes and moves all three theater entities together:
  - `Video_Dock`: `[dockBaseCenter.x, floorY + 0.12 + screenHeight / 2, targetZ]`
  - `Ground`: `[dockBaseCenter.x, floorY, targetZ]`
  - `Ceiling`: `[dockBaseCenter.x, dockCenterY + screenHeight / 2 + 0.12, targetZ]`
- **Animation & guardrails:**
  - Distance and height changes (`onChange` of `theaterSeatPosition` / `theaterSeatHeight`) animate smoothly via RealityKit `Entity.move(to:relativeTo:duration:timingFunction:)` (`seatMoveDuration = 0.45 s`, `.easeInOut`).
  - Initial setup and `videoAspectRatio` changes snap immediately (`animated: false`).
  - Moves smaller than `0.001 m` (`simd_distance`) are skipped to avoid redundant transforms.
- **Component restoration:** `ImmersivePlayerView` caches the `DockingRegionComponent` from `Player` (`savedDockingRegionComponent`) on setup and restores it in `.onDisappear`.

---

### 2. Stereo 180° SBS Material (`StereoVideoMaterial.reality`)

- In RCP 3.1, the migrated `StereoVideoMaterial` entity had no mesh or material binding, so a carrier entity (`StereoVideoMaterial` → `plane`) with the `StereoVideoMaterial` shader graph assigned in its `Model Component` is exported to `NookPlay/Resources/StereoVideoMaterial.reality`.
- `StereoVideoRenderer.loadStereoMaterial()` loads `Entity(named: "StereoVideoMaterial")` and recursively finds the first `ShaderGraphMaterial` inside `ModelComponent.materials` (throwing `StereoMaterialLoadError.missingShaderGraphMaterial` if missing). This avoids relying on internal USD prim paths that RCP 3.1 does not guarantee.
- Public shader inputs: `leftEye` and `rightEye` (driven by per-eye `bgra8Unorm_srgb` `LowLevelTexture` instances using `ND_realitykit_geometry_switch_cameraindex_color3` → `ND_realitykit_unlit_surfaceshader`).
- `AVPlayerItemVideoOutput` uses visionOS 27's type-safe `CVPixelBufferAttributes` (`32BGRA`, `[.metalTexture]`) and `pixelBufferAndDisplayTime(forItemTime:)` with `withUnsafeBuffer`, retaining `CVReadOnlyPixelBuffer` in `commandBuffer.addCompletedHandler` until GPU work completes.

---

## `Maple_Plywood` Theater Spill Shader

The original migrated `Maple_Plywood.tm_material` (using `UsdPreviewSurface`) produced three artifacts inside a dark void:
1. **Harsh rectangular mirror:** `ND_realitykit_light_spill_specular` (`Mix_1` → `Add` and `Separate4.outa` → `MTLFma`) drew an unattenuated bright rectangle with `alpha = 1`.
2. **Flat grey floor & visible quad edges:** `UsdPreviewSurface` reflected default overhead IBL/Fresnel skybox light even with `Diffuse Color = (0, 0, 0)` and `opacityThreshold = 0`.
3. **Jagged oval cutout:** Setting `opacityThreshold > 0` (e.g. `0.001`) turned `opacity` into a binary discard cutout instead of smooth blending.

### Current Shader Pipeline (`Scene.import/materials/Maple_Plywood.tm_material`)

Switching to `ND_realitykit_unlit_surfaceshader` (`applyPostProcessToneMap = false`) eliminates all three issues while keeping 100% live docked-video spill:

```text
BaseColor + Basecolor_Tint (Mix) ─┐
                                  ├─► Multiply (color3) ─► Multiply (× 2.5) ─┐
Reflection_Diffuse RGB (Swizzle_2)┘                                          ├─► AttenuationMultiply ─► UnlitSurface.color ─► Surface
                                                                             │   (applyPostProcessToneMap = false)
Read_AttenuationUV ─► Image (DefaultAttenuationMap, clamp/clamp) ─► Sep3.R ──┘
```

- **Removed / disconnected:**
  - `Mix_1` deleted (specular rectangle removed from `emissiveColor`).
  - `Separate4.outa → MTLFma.c` disconnected (specular rectangle removed from `opacity`).
  - `Mix → PreviewSurface.diffuseColor` disconnected (no flat IBL lighting).
  - `PreviewSurface → Surface` replaced by `UnlitSurface → Surface`.
- **Result:**
  - Identical wood grain on both floor and ceiling.
  - Pure `#000000` outside the falloff pool (invisible against the void, no edge or cutout artifacts).
  - Live brightness and color follow bright vs. dark video scenes.

### Measured `DefaultAttenuationMap.exr` Falloff Curve

`DefaultAttenuationMap.exr` (`512 × 512`, smooth oval mask in the RGB channels) maps along `Ground`'s local `Z` axis as follows (at `scale.z = 10`, `position.z = -22`):

| Local `z` | World `z` | `attenuationUV.v` | Center Value |
| ---: | ---: | ---: | ---: |
| `-0.125` | `-23.2 m` *(behind screen)* | `0.924` | `0.00` |
| `0.000` | `-22.0 m` *(screen plane)* | `0.900` | `0.56` |
| `+0.083` | `-21.2 m` *(peak glow)* | `0.889` | **`1.00`** |
| `+0.500` | `-17.0 m` | `0.819` | `0.55` |
| `+1.125` | `-10.8 m` | `0.714` | `0.24` |
| `+1.750` | `-4.5 m` | `0.609` | `0.11` |
| `+2.375` | `+1.8 m` | `0.504` | `0.05` |
| `+3.000` | `+8.0 m` *(viewer side)* | `0.399` | `0.00` |

> Always sample `DefaultAttenuationMap` with **U/V Address Mode = `Clamp`**, because `Ground`'s back tail reaches `v = 1.239` at `local z = -2.0`.

---

## Reality Composer Pro 3.1 Workflow & Tooling

### Authoring & Exporting

Reality Composer Pro 3.1 is a standalone macOS app decoupled from Xcode. Unlike RCP 2's `.rkassets` package, Xcode no longer auto-compiles `.realitycomposerpro` bundles:

1. **Iterate without exporting:** Click the **`Simulate > ...`** control in RCP 3.1's Launch Control bar, choose **Run with Xcode**, and link `NookPlay.xcodeproj`. Use RCP 3.1's Play button to preview live on Simulator or Apple Vision Pro.
2. **Export for standalone Xcode builds / commits:**
   - Control-click **`Scene`** in the Project Browser → **Export To > Reality** → overwrite `NookPlay/Resources/Scene.reality`.
   - Control-click **`StereoVideoMaterial`** (the carrier entity with the `plane` mesh) → **Export To > Reality** → overwrite `NookPlay/Resources/StereoVideoMaterial.reality`.
3. **Note on `.reality` files:** Exported `.reality` files are AES-encrypted RAD Zip archives, so their internal hierarchy cannot be inspected directly from the command line.

### CLI & Automation Status

- **No MCP server or AppleScript (`.sdef`):** RCP 3.1 exposes no public MCP server, headless editor, or CLI exporter.
- **`realitytool` (legacy only):** `/Applications/Xcode.app/Contents/Developer/usr/bin/realitytool compile` only accepts `.rkassets` / `.skybox` folders, not `.realitycomposerpro`.
- **`rcpmerge` (bundled git merge driver):** `/Applications/RealityComposerPro.app/Contents/usr/bin/rcpmerge` ships inside RCP 3.1 strictly for merging `.realitycomposerpro` files across git branches:

```bash
git config merge.rcpmerge.name "RealityComposerPro merge driver"
git config merge.rcpmerge.driver \
  "/Applications/RealityComposerPro.app/Contents/usr/bin/rcpmerge -p local %O %A %B %A"
```

With `.gitattributes`:

```gitattributes
*.realitycomposerpro/** merge=rcpmerge
*.realitycomposerpro/**/*.tm_buffers/** -merge=rcpmerge
```

### Migration Gotchas Recorded

- **No default save location:** Migrating an older `.realitycomposerpro` package leaves it unsaved with no default path; save it outside `NookPlay/` (here, `RealityAssets/RealityKitContent.realitycomposerpro`).
- **Dropped `Ground` transform override:** Migration reset `Scene`'s `Ground` transform override from `position = (0, 0, -22), scale = (10, 10, 10)` back to defaults; it was restored in `Scene.import/Scene.tm_entity` via RCP 3.1's Inspector.
- **Standalone `Ground` preview looks invisible:** Without a docked video emitting light spill, `Ground` is blank in standalone preview; edit `Ground` inside the **`Scene`** entity tab (not the standalone `Ground` tab).
- **Stale `previewVideo` path:** `Scene.import/__Scene.tm_entity` retains an editor-only `docking_region_preview_video` metadata path pointing to `/Volumes/Extreme SSD/...`; it does not affect runtime playback.
