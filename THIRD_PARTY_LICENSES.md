# Third-Party Licenses

NookPlay itself is licensed under the [MIT License](LICENSE).

For MKV playback, NookPlay links the following open-source libraries at the exact versions pinned in [Package.resolved](NookPlay.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved). Full license texts are bundled in `NookPlay/Resources/Licenses/` and viewable inside the app under **About**.

| Component | Version | License | Linkage | Source |
| :--- | :--- | :--- | :--- | :--- |
| **AetherEngine** | `7.87.0` | LGPL-3.0 + App Store / DRM Exception | Static (SPM) | [Tag `7.87.0`](https://github.com/superuser404notfound/AetherEngine/releases/tag/7.87.0) |
| **FFmpegBuild** (`libavcodec`, `libavformat`, `libavutil`, `libswresample`, `libswscale`, `libavfilter`, `libzvbi`) | `4.4.0` | LGPL-2.1-or-later (`libzvbi`: LGPL-2.0+ / MIT `ure.c`) | Dynamic frameworks | [Tag `4.4.0`](https://github.com/superuser404notfound/FFmpegBuild/releases/tag/4.4.0) |
| **dav1d** (via FFmpegBuild) | bundled in `4.4.0` | BSD-2-Clause | Dynamic (inside FFmpegBuild) | [FFmpegBuild `LICENSES/`](https://github.com/superuser404notfound/FFmpegBuild/tree/4.4.0/LICENSES) |
| **zimg** (via FFmpegBuild) | bundled in `4.4.0` | WTFPL | Dynamic (inside FFmpegBuild) | [FFmpegBuild `LICENSES/`](https://github.com/superuser404notfound/FFmpegBuild/tree/4.4.0/LICENSES) |
| **LibDovi** (`dolby_vision` crate from `dovi_tool`) | `2.3.0` | MIT (dual MIT OR Apache-2.0, consumed under MIT) | Static | [Tag `2.3.0`](https://github.com/superuser404notfound/LibDovi/releases/tag/2.3.0) |
| **Anime4K** (Metal kernels inside AetherEngine) | bundled in `7.87.0` | MIT | Compiled in | [Anime4K](https://github.com/bloc97/Anime4K) |

## Not Linked

The following optional dependencies appear in upstream metadata or `Package.resolved` but are **not** linked into the `NookPlay` target:

- `AetherEngineSMB` / `SMBClient` (MIT)
- `LibTrueHD` (`TrueHDObjectAudio` trait disabled)
- `DTSXObjectAudio` trait disabled

## Bundled License Files

- `NookPlay/Resources/Licenses/NookPlay-MIT.txt`
- `NookPlay/Resources/Licenses/AetherEngine-LGPL-3.0-Exception.txt`
- `NookPlay/Resources/Licenses/FFmpegBuild-LGPL-2.1.txt`
- `NookPlay/Resources/Licenses/dav1d-BSD-2-Clause.txt`
- `NookPlay/Resources/Licenses/zimg-WTFPL.txt`
- `NookPlay/Resources/Licenses/libzvbi-ure-MIT.txt`
- `NookPlay/Resources/Licenses/LibDovi-MIT.txt`
- `NookPlay/Resources/Licenses/Anime4K-MIT.txt`

## Notes

- No modifications were made to AetherEngine, FFmpegBuild, or LibDovi.
- FFmpeg frameworks remain dynamically embedded inside `NookPlay.app/Frameworks/`.
