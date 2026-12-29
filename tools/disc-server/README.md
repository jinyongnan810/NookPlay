# NookPlay Mac Disc Server

Lightweight zero-dependency macOS companion server that streams a physical Blu-ray or DVD drive to **NookPlay** on Apple Vision Pro without ripping the disc first.

## Requirements

- macOS with Python 3 (no `pip` packages required)
- **Blu-ray (AACS):** [MakeMKV](https://www.makemkv.com/) installed and launched at least once to activate/register its evaluation period or key (uses `/Applications/MakeMKV.app/Contents/lib/libmmbd_new.dylib` for on-the-fly decryption)
- **DVD:** Unencrypted `VIDEO_TS` discs work out of the box (CSS-encrypted retail DVDs require a separate `libdvdcss` path)
- Your Mac and Vision Pro must be on the same local network

## Quick Start

From the repository root:

```bash
# Start the server in the background (default port: 8080)
make up

# Optional: override the port
make up DISC_SERVER_PORT=9090

# Stop the server (also stops Bonjour advertisement)
make down
```

Logs and PID file live outside the repo:
- Logs: `/tmp/nookplay-disc-server.log` (check with `tail -f /tmp/nookplay-disc-server.log`)
- PID: `/tmp/nookplay-disc-server.pid`

## Connecting from NookPlay

1. Insert a Blu-ray or DVD into the drive connected to your Mac (auto-detected under `/Volumes`).
2. Run `make up`.
3. Open **NookPlay** on Vision Pro → **Server** tab.
4. Under **Disc Drives**, select your Mac and tap **Play**.
   - If Bonjour (`_nookplay-disc._tcp`) doesn't show up automatically, tap **Open URL**, enter `http://<your-mac-ip>:8080`, and tap **Save as Disc Server**.

## How It Works

1. Auto-detects mounted `BDMV/` or `VIDEO_TS/` volumes under `/Volumes` (handles ejects and disc swaps automatically).
2. Caches small navigation files (`.mpls`, `.clpi`, `.bdmv`, `.ifo`, `.bup`) in RAM so AetherEngine's disc scan doesn't thrash the optical drive.
3. Advertises `_nookplay-disc._tcp` via macOS `dns-sd` so NookPlay discovers it automatically.
4. Serves full HTTP `Range` (`206 Partial Content`) responses on:
   - `GET /v1/disc` — JSON disc manifest consumed by `HTTPDiscDirectoryReader`.
   - `GET /v1/files/<path>` — Decrypted file bytes aligned to 6144-byte AACS units.
   - `GET /stream/<file>` — Direct stream URL shortcut (also compatible with **Open URL**).

## Troubleshooting

- **Blu-ray fails to unlock / `evaluation` error:** Launch the MakeMKV app once, start the evaluation period or enter a key, then run `make down && make up`.
- **Running in foreground (for debugging):**
  ```bash
  python3 tools/disc-server/disc_server.py /Volumes/DISC_NAME --port 8080 --name "Mac Studio"
  ```
- **Nothing appears on Vision Pro:** Confirm the server is running (`cat /tmp/nookplay-disc-server.log`), verify Vision Pro has Local Network permission enabled for NookPlay, or use **Save as Disc Server** with your Mac's LAN IP.
