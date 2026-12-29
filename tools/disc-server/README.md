# NookPlay Mac Disc Server

Lightweight zero-dependency macOS companion server that exposes a physical Blu-ray or DVD drive to **NookPlay** on Apple Vision Pro without ripping the disc first.

## Requirements

- macOS with Python 3 (no `pip` packages required)
- **Blu-ray (AACS):** [MakeMKV](https://www.makemkv.com/) installed and activated once on your Mac (uses `/Applications/MakeMKV.app/Contents/lib/libmmbd_new.dylib` for on-the-fly decryption)
- **DVD:** Unencrypted `VIDEO_TS` discs work out of the box (CSS-encrypted retail DVDs require a separate `libdvdcss` path)

## Usage

```bash
python3 tools/disc-server/disc_server.py
```

By default, the server:
1. Auto-detects any mounted `BDMV/` or `VIDEO_TS/` volume under `/Volumes` (and handles disc eject/swaps automatically).
2. Caches small metadata files (`.mpls`, `.clpi`, `.bdmv`, `.IFO`) in RAM so AetherEngine's disc scan never thrashes the optical drive.
3. Advertises `_nookplay-disc._tcp` via Bonjour so the **Server** tab in NookPlay discovers it automatically.
4. Serves full HTTP `Range` (`206 Partial Content`) responses on:
   - `GET /v1/disc` — JSON disc manifest consumed by `HTTPDiscDirectoryReader`.
   - `GET /v1/files/<path>` — Decrypted file bytes aligned to 6144-byte AACS units.
   - `GET /stream/<file>` — Direct stream URL shortcut (also compatible with **Open URL**).

### Options

```bash
python3 tools/disc-server/disc_server.py /Volumes/DISC_NAME --port 8080 --name "Mac Studio"
```
