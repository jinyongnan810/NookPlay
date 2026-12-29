#!/usr/bin/env python3
"""Mac companion HTTP Range server exposing a live DVD/Blu-ray disc to NookPlay.

- Auto-detects mounted Blu-ray (`BDMV/`) or DVD (`VIDEO_TS/`) volumes under `/Volumes`.
- Decrypts Blu-ray `.m2ts` streams on the fly using MakeMKV's `libmmbd_new.dylib`.
- Optionally decrypts DVD `.VOB` streams on the fly if `libdvdcss` is installed.
- Serves `/v1/disc` + HTTP `Range`-capable `/v1/files/<path>` for AetherEngine's `HTTPDiscDirectoryReader`.
- Advertises `_nookplay-disc._tcp` via macOS `dns-sd` so NookPlay discovers it automatically.
"""

import argparse
import ctypes
import hashlib
import html
import json
import os
import re
import shutil
import signal
import socket
import subprocess
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import quote, unquote

# AACS aligned unit size in bytes (32 × 192-byte M2TS packets).
AACS_UNIT_SIZE = 6144
# DVD sector size in bytes used by libdvdcss.
DVD_SECTOR_SIZE = 2048
# Read/decrypt batch size aligned to both 6144 and 2048 (~2 MB) to minimize optical drive head thrashing.
STREAM_BATCH_BYTES = AACS_UNIT_SIZE * 340
# Keep-alive idle timeout for reused HTTP/1.1 connections (seconds).
KEEP_ALIVE_TIMEOUT_SECONDS = 30
# Serializes log output across concurrent HTTP handler threads.
_LOG_LOCK = threading.Lock()


def log(message: str) -> None:
    """Writes a single timestamped log line safely across concurrent threads."""
    timestamp = time.strftime("%H:%M:%S")
    with _LOG_LOCK:
        print(f"[{timestamp}] {message}", flush=True)
# Default MakeMKV libmmbd library path on macOS.
DEFAULT_LIBMMBD_PATH = "/Applications/MakeMKV.app/Contents/lib/libmmbd_new.dylib"
# Bonjour service type matched in NookPlay's Info.plist (`NSBonjourServices`).
BONJOUR_SERVICE_TYPE = "_nookplay-disc._tcp"
# HTTP Range header matcher supporting bytes=start-end, bytes=start-, and bytes=-suffix.
RANGE_RE = re.compile(r"^bytes=(\d*)-(\d*)$")
# Volumes ignored during auto-detection.
IGNORED_VOLUMES = {"Macintosh HD", "Recovery", "Preboot", "VM", "Update"}


def detect_primary_lan_ip() -> str:
    """Best-effort detection of the Mac's primary LAN IPv4 address."""
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
            sock.connect(("192.0.2.1", 80))
            return sock.getsockname()[0]
    except OSError:
        return "127.0.0.1"


def find_mounted_disc(explicit_path: str | None = None) -> tuple[str, str] | None:
    """Returns `(path, kind)` for the first mounted Blu-ray or DVD volume, or `None`."""
    if explicit_path:
        abs_path = os.path.abspath(explicit_path)
        if os.path.isdir(os.path.join(abs_path, "BDMV")):
            return abs_path, "bluray"
        if os.path.isdir(os.path.join(abs_path, "VIDEO_TS")):
            return abs_path, "dvd"
        return None

    volumes_root = "/Volumes"
    if not os.path.isdir(volumes_root):
        return None

    try:
        entries = sorted(os.listdir(volumes_root))
    except OSError:
        return None

    for name in entries:
        if name in IGNORED_VOLUMES or name.startswith("."):
            continue
        candidate = os.path.join(volumes_root, name)
        if not os.path.isdir(candidate):
            continue
        if os.path.isdir(os.path.join(candidate, "BDMV")):
            return candidate, "bluray"
        if os.path.isdir(os.path.join(candidate, "VIDEO_TS")):
            return candidate, "dvd"
    return None


def parse_range(header: str | None, file_size: int) -> tuple[int, int] | None:
    """Parses a single HTTP Range header into inclusive `(start, end)` bytes."""
    if not header:
        return None
    match = RANGE_RE.match(header.strip())
    if not match or file_size <= 0:
        return None
    start_s, end_s = match.groups()
    if not start_s and not end_s:
        return None
    if not start_s:
        suffix = int(end_s)
        if suffix <= 0:
            return None
        return max(0, file_size - suffix), file_size - 1
    start = int(start_s)
    end = int(end_s) if end_s else file_size - 1
    if start >= file_size or end < start:
        return None
    return start, min(end, file_size - 1)


class LibMMBDDecryptor:
    """Thread-safe wrapper around MakeMKV's `libmmbd_new.dylib` for AACS decryption."""

    def __init__(self, disc_path: str, lib_path: str = DEFAULT_LIBMMBD_PATH) -> None:
        self.disc_path = os.path.abspath(disc_path)
        self._lock = threading.Lock()
        self._handle: int | None = None
        if not os.path.isfile(lib_path):
            raise RuntimeError(f"MakeMKV library not found at {lib_path}")

        self._lib = ctypes.CDLL(lib_path)
        self._lib.aacs_open.argtypes = [ctypes.c_char_p, ctypes.c_char_p]
        self._lib.aacs_open.restype = ctypes.c_void_p
        self._lib.aacs_select_title.argtypes = [ctypes.c_void_p, ctypes.c_uint32]
        self._lib.aacs_select_title.restype = ctypes.c_int
        self._lib.aacs_decrypt_unit.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
        self._lib.aacs_decrypt_unit.restype = ctypes.c_int
        self._lib.aacs_get_mkb_version.argtypes = [ctypes.c_void_p]
        self._lib.aacs_get_mkb_version.restype = ctypes.c_int
        self._lib.aacs_close.argtypes = [ctypes.c_void_p]

        print(f"[disc-server] Unlocking Blu-ray via libmmbd: {self.disc_path}", flush=True)
        handle = self._lib.aacs_open(self.disc_path.encode("utf-8"), None)
        if not handle:
            raise RuntimeError(
                f"aacs_open failed for {self.disc_path}. "
                "Open MakeMKV once to activate/register it and keep the disc mounted."
            )
        self._handle = handle
        self._lib.aacs_select_title(self._handle, 0)
        mkb = self._lib.aacs_get_mkb_version(self._handle)
        print(f"[disc-server] Blu-ray unlocked (MKB v{mkb})", flush=True)

    def decrypt_units_inplace(self, buf: bytearray) -> None:
        """Decrypts each complete 6144-byte AACS unit in `buf` in place."""
        usable = (len(buf) // AACS_UNIT_SIZE) * AACS_UNIT_SIZE
        if usable <= 0:
            return
        c_buf = (ctypes.c_char * usable).from_buffer(buf)
        base_addr = ctypes.addressof(c_buf)
        with self._lock:
            if not self._handle:
                return
            for offset in range(0, usable, AACS_UNIT_SIZE):
                self._lib.aacs_decrypt_unit(self._handle, ctypes.c_void_p(base_addr + offset))

    def close(self) -> None:
        """Releases the underlying libmmbd handle."""
        with self._lock:
            if self._handle:
                try:
                    self._lib.aacs_close(self._handle)
                except Exception:
                    pass
                self._handle = None


class DiscSession:
    """Snapshot of the currently mounted disc, its indexed files, RAM metadata cache, and decryptor."""

    def __init__(self, disc_path: str, kind: str, libmmbd_path: str) -> None:
        self.disc_path = os.path.abspath(disc_path)
        self.kind = kind
        self.label = os.path.basename(self.disc_path)
        self.files: list[dict[str, object]] = []
        self.file_map: dict[str, str] = {}
        self.stream_files: list[dict[str, object]] = []
        self.metadata_cache: dict[str, bytes] = {}
        self.fingerprint = ""
        self.decryptor: LibMMBDDecryptor | None = None
        self.drive_lock = threading.Lock()
        self.error: str | None = None
        self._scan_with_retry()

        # Unlock encrypted Blu-ray discs via MakeMKV's libmmbd when readable and an AACS directory exists.
        if self.error:
            pass
        elif self.kind == "bluray" and os.path.isdir(os.path.join(self.disc_path, "AACS")):
            try:
                self.decryptor = LibMMBDDecryptor(self.disc_path, libmmbd_path)
            except Exception as exc:
                self.error = str(exc)
                print(f"[disc-server] WARNING: {exc}", flush=True)
        elif self.kind == "dvd":
            print(
                "[disc-server] DVD detected. Unencrypted VIDEO_TS files are served directly; "
                "CSS-encrypted retail DVDs require libdvdcss.",
                flush=True,
            )

    def _scan_with_retry(self, attempts: int = 5, delay: float = 1.0) -> None:
        """Retries disc indexing briefly in case macOS mounted BDMV/VIDEO_TS before entries settled."""
        for attempt in range(1, attempts + 1):
            walk_errors: list[str] = []
            self._scan(walk_errors)
            if self.files:
                return
            if walk_errors:
                self.error = f"Cannot read disc directory: {walk_errors[0]}"
                print(f"[disc-server] WARNING: {self.error}", flush=True)
                # Don't spin on a hard permission error.
                if "Operation not permitted" in walk_errors[0] or "Permission denied" in walk_errors[0]:
                    return
            if attempt < attempts:
                print(
                    f"[disc-server] Disc scan returned 0 files (attempt {attempt}/{attempts}); retrying…",
                    flush=True,
                )
                time.sleep(delay)

    def _scan(self, walk_errors: list[str] | None = None) -> None:
        self.files = []
        self.file_map = {}
        self.stream_files = []
        self.metadata_cache = {}

        root_name = "BDMV" if self.kind == "bluray" else "VIDEO_TS"
        root_dir = os.path.join(self.disc_path, root_name)
        digest = hashlib.sha256()
        digest.update(f"{self.kind}|{self.label}|".encode("utf-8"))

        def on_walk_error(exc: OSError) -> None:
            message = str(exc)
            print(f"[disc-server] os.walk error: {message}", flush=True)
            if walk_errors is not None:
                walk_errors.append(message)

        for dirpath, _, filenames in os.walk(root_dir, onerror=on_walk_error):
            for name in sorted(filenames):
                full_path = os.path.join(dirpath, name)
                rel_path = os.path.relpath(full_path, self.disc_path).replace(os.sep, "/")
                try:
                    size = os.path.getsize(full_path)
                except OSError:
                    continue
                self.files.append({"path": rel_path, "size": size})
                self.file_map[rel_path] = full_path
                digest.update(f"{rel_path}:{size}\n".encode("utf-8"))

                lower = rel_path.lower()
                if (self.kind == "bluray" and rel_path.startswith("BDMV/STREAM/") and lower.endswith(".m2ts")) or (
                    self.kind == "dvd" and lower.endswith(".vob")
                ):
                    self.stream_files.append({"name": name, "path": rel_path, "size": size})

        self.files.sort(key=lambda e: str(e["path"]))
        self.stream_files.sort(key=lambda e: int(e["size"]), reverse=True)
        self.fingerprint = digest.hexdigest()[:16]

        # Cache small unencrypted navigation/playlist files in RAM so scanning never thrashes the laser.
        cached = 0
        for rel_path, full_path in self.file_map.items():
            lower = rel_path.lower()
            if lower.endswith((".mpls", ".clpi", ".bdmv", ".ifo", ".bup")):
                try:
                    size = os.path.getsize(full_path)
                    if 0 < size <= 4 * 1024 * 1024:
                        with open(full_path, "rb") as f:
                            self.metadata_cache[rel_path] = f.read()
                        cached += 1
                except OSError:
                    pass

        print(
            f"[disc-server] Indexed {self.kind.upper()} '{self.label}' "
            f"(id={self.fingerprint}, {len(self.files)} files, {cached} metadata files cached)",
            flush=True,
        )

    def close(self) -> None:
        if self.decryptor:
            self.decryptor.close()
            self.decryptor = None


class DiscManager:
    """Tracks the active optical disc and transparently handles insert, eject, and disc swaps."""

    def __init__(self, explicit_path: str | None, libmmbd_path: str) -> None:
        self._explicit_path = explicit_path
        self._libmmbd_path = libmmbd_path
        self._lock = threading.Lock()
        self._session: DiscSession | None = None
        self._last_probe_time: float = 0.0
        self.refresh(force=True)

    def current(self) -> DiscSession | None:
        """Returns the active `DiscSession`, checking for eject/insert at most every 2 seconds."""
        now = time.monotonic()
        if now - self._last_probe_time >= 2.0:
            self.refresh(force=False)
        with self._lock:
            return self._session

    def refresh(self, force: bool = False) -> DiscSession | None:
        """Re-scans `/Volumes` and reloads the session only when the disc changes."""
        with self._lock:
            self._last_probe_time = time.monotonic()
            found = find_mounted_disc(self._explicit_path)
            if found is None:
                if self._session is not None:
                    print(f"[disc-server] Disc ejected: {self._session.label}", flush=True)
                    self._session.close()
                    self._session = None
                return None

            disc_path, kind = found
            if (
                not force
                and self._session is not None
                and self._session.disc_path == os.path.abspath(disc_path)
                and self._session.kind == kind
                and os.path.isdir(disc_path)
                and len(self._session.files) > 0
            ):
                return self._session

            if self._session is not None:
                self._session.close()
                self._session = None

            self._session = DiscSession(disc_path, kind, self._libmmbd_path)
            return self._session

    def close(self) -> None:
        with self._lock:
            if self._session is not None:
                self._session.close()
                self._session = None


class BonjourAdvertiser:
    """Publishes `_nookplay-disc._tcp` on macOS using the built-in `dns-sd` CLI."""

    def __init__(self, name: str, port: int) -> None:
        self._proc: subprocess.Popen | None = None
        self._name = name
        self._port = port

    def start(self) -> None:
        dns_sd = shutil.which("dns-sd")
        if not dns_sd:
            print("[disc-server] dns-sd not found; skipping Bonjour advertisement.", flush=True)
            return
        try:
            self._proc = subprocess.Popen(
                [dns_sd, "-R", self._name, BONJOUR_SERVICE_TYPE, "local", str(self._port)],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            print(
                f"[disc-server] Advertising Bonjour service '{self._name}' ({BONJOUR_SERVICE_TYPE}) on port {self._port}",
                flush=True,
            )
        except OSError as exc:
            print(f"[disc-server] Failed to start Bonjour advertisement: {exc}", flush=True)

    def stop(self) -> None:
        if self._proc and self._proc.poll() is None:
            self._proc.terminate()
            try:
                self._proc.wait(timeout=2)
            except subprocess.TimeoutExpired:
                self._proc.kill()
        self._proc = None


def make_handler(manager: DiscManager, server_name: str):
    """Builds the HTTP handler class connected to `manager`."""

    class DiscHTTPHandler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        timeout = KEEP_ALIVE_TIMEOUT_SECONDS

        def log_message(self, format: str, *args) -> None:
            rng = self.headers.get("Range")
            suffix = f" [Range: {rng}]" if rng else ""
            log(f"[http] {self.address_string()} - {format % args}{suffix}")

        def do_HEAD(self) -> None:
            self._handle(send_body=False)

        def do_GET(self) -> None:
            self._handle(send_body=True)

        def _send_json(self, status: int, payload: dict, send_body: bool) -> None:
            data = json.dumps(payload, indent=2).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Cache-Control", "no-store")
            self.send_header("Connection", "keep-alive")
            self.end_headers()
            if send_body:
                self.wfile.write(data)

        def _send_index(self, session: DiscSession | None, send_body: bool) -> None:
            host = self.headers.get("Host") or f"{detect_primary_lan_ip()}:8080"
            if session is None:
                body_html = (
                    "<h1>NookPlay Disc Server</h1>"
                    "<p>No DVD or Blu-ray disc is currently mounted in <code>/Volumes</code>.</p>"
                )
            else:
                items_html = []
                for item in session.stream_files[:20]:
                    name = str(item["name"])
                    size_gb = int(item["size"]) / (1024 ** 3)
                    stream_url = f"http://{host}/stream/{quote(name)}"
                    items_html.append(
                        f"<li><a href='/stream/{html.escape(name)}'>{html.escape(name)}</a> "
                        f"({size_gb:.2f} GB) — <code>{html.escape(stream_url)}</code></li>"
                    )
                err_html = (
                    f"<p style='color:#c00'><strong>Error:</strong> {html.escape(session.error)}</p>"
                    if session.error
                    else ""
                )
                body_html = (
                    f"<h1>{html.escape(server_name)} — {html.escape(session.label)} ({session.kind.upper()})</h1>"
                    f"{err_html}"
                    f"<p>Fingerprint: <code>{html.escape(session.fingerprint)}</code> | "
                    f"Manifest: <a href='/v1/disc'>/v1/disc</a></p>"
                    f"<ul>{''.join(items_html)}</ul>"
                )
            data = (
                "<!doctype html><html><head><meta charset='utf-8'>"
                f"<title>{html.escape(server_name)}</title></head><body>{body_html}</body></html>"
            ).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Connection", "keep-alive")
            self.end_headers()
            if send_body:
                self.wfile.write(data)

        def _handle(self, send_body: bool) -> None:
            raw_path = unquote(self.path.split("?", 1)[0])
            session = manager.current()

            # Route 1: Human-readable status & direct stream links.
            if raw_path in ("/", "/index.html"):
                self._send_index(session, send_body)
                return

            # Route 2: Disc manifest consumed by NookPlay (`HTTPDiscDirectoryReader`).
            if raw_path == "/v1/disc":
                if session is None:
                    self._send_json(
                        200,
                        {"status": "empty", "serverName": server_name, "files": [], "streams": []},
                        send_body,
                    )
                    return
                if session.error:
                    status = "error"
                    error_message = session.error
                elif not session.files:
                    status = "error"
                    error_message = "No readable disc files found yet. Try refreshing."
                else:
                    status = "ready"
                    error_message = None
                self._send_json(
                    200,
                    {
                        "status": status,
                        "serverName": server_name,
                        "kind": session.kind,
                        "label": session.label,
                        "fingerprint": session.fingerprint,
                        "error": error_message,
                        "files": session.files,
                        "streams": session.stream_files,
                    },
                    send_body,
                )
                return

            if session is None:
                self.send_error(404, "No disc mounted")
                return

            # Route 3: Direct stream shortcut (/stream/00668.m2ts) or full disc path (/v1/files/BDMV/...).
            if raw_path.startswith("/stream/"):
                filename = os.path.basename(raw_path[len("/stream/"):])
                prefix = "BDMV/STREAM/" if session.kind == "bluray" else "VIDEO_TS/"
                rel_path = f"{prefix}{filename}"
            elif raw_path.startswith("/v1/files/"):
                rel_path = raw_path[len("/v1/files/"):].lstrip("/")
            else:
                self.send_error(404, "Not found")
                return

            full_path = session.file_map.get(rel_path)
            if not full_path:
                self.send_error(404, f"File not found: {rel_path}")
                return

            lower = rel_path.lower()
            is_bluray_m2ts = session.kind == "bluray" and lower.endswith(".m2ts")
            content_type = "video/mp2t" if is_bluray_m2ts else "application/octet-stream"
            needs_decrypt = is_bluray_m2ts and session.decryptor is not None

            if not needs_decrypt and rel_path in session.metadata_cache:
                self._serve_memory(session.metadata_cache[rel_path], content_type, send_body)
                return

            self._serve_file(session, full_path, content_type, needs_decrypt, send_body)

        def _serve_memory(self, data: bytes, content_type: str, send_body: bool) -> None:
            total = len(data)
            rng_header = self.headers.get("Range")
            rng = parse_range(rng_header, total)
            if rng_header and rng is None:
                self.send_response(416)
                self.send_header("Content-Range", f"bytes */{total}")
                self.send_header("Content-Length", "0")
                self.send_header("Connection", "keep-alive")
                self.end_headers()
                return

            if rng is not None:
                start, end = rng
                chunk = data[start:end + 1]
                self.send_response(206)
                self.send_header("Content-Range", f"bytes {start}-{end}/{total}")
            else:
                chunk = data
                self.send_response(200)

            self.send_header("Accept-Ranges", "bytes")
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(chunk)))
            self.send_header("Connection", "keep-alive")
            self.end_headers()
            if send_body:
                try:
                    self.wfile.write(chunk)
                except (BrokenPipeError, ConnectionResetError):
                    self.close_connection = True

        def _read_exact_units(self, f, drive_lock: threading.Lock, target_size: int, decrypt: bool) -> bytearray:
            """Reads up to `target_size` bytes, filling short reads so AACS units stay 6144-byte aligned."""
            buf = bytearray()
            while len(buf) < target_size:
                need = target_size - len(buf)
                with drive_lock:
                    raw = f.read(need)
                if not raw:
                    break
                buf.extend(raw)
                # Without decryption, return immediately so streaming latency stays minimal.
                if not decrypt:
                    break
            return buf

        def _serve_file(
            self,
            session: DiscSession,
            full_path: str,
            content_type: str,
            decrypt: bool,
            send_body: bool,
        ) -> None:
            try:
                file_size = os.path.getsize(full_path)
            except OSError:
                self.send_error(410, "Disc file unavailable (ejected?)")
                return

            rng_header = self.headers.get("Range")
            rng = parse_range(rng_header, file_size)
            if rng_header and rng is None:
                self.send_response(416)
                self.send_header("Content-Range", f"bytes */{file_size}")
                self.send_header("Content-Length", "0")
                self.send_header("Connection", "keep-alive")
                self.end_headers()
                return

            if rng is not None:
                start, end = rng
                status = 206
            else:
                start, end = 0, file_size - 1
                status = 200

            length = end - start + 1
            self.send_response(status)
            self.send_header("Accept-Ranges", "bytes")
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(length))
            if status == 206:
                self.send_header("Content-Range", f"bytes {start}-{end}/{file_size}")
            self.send_header("Connection", "keep-alive")
            self.end_headers()

            if not send_body or length <= 0:
                return

            # Align reads to 6144-byte AACS units so partial HTTP Ranges decrypt identically to full files.
            aligned_pos = (start // AACS_UNIT_SIZE) * AACS_UNIT_SIZE if decrypt else start
            skip_head = start - aligned_pos
            remaining = length

            try:
                with open(full_path, "rb", buffering=0) as f:
                    f.seek(aligned_pos)
                    while remaining > 0:
                        need = skip_head + remaining
                        if decrypt:
                            batch = min(need, STREAM_BATCH_BYTES)
                            read_size = ((batch + AACS_UNIT_SIZE - 1) // AACS_UNIT_SIZE) * AACS_UNIT_SIZE
                        else:
                            read_size = min(need, STREAM_BATCH_BYTES)

                        buf = self._read_exact_units(f, session.drive_lock, read_size, decrypt)
                        if not buf:
                            break

                        if decrypt and session.decryptor is not None:
                            session.decryptor.decrypt_units_inplace(buf)

                        slice_end = min(len(buf), skip_head + remaining)
                        out = memoryview(buf)[skip_head:slice_end]
                        self.wfile.write(out)
                        remaining -= len(out)
                        skip_head = 0
                if remaining > 0:
                    # Short body before promised Content-Length: close socket so client retries cleanly.
                    self.close_connection = True
                    log(
                        f"[disc-server] Short read on {os.path.basename(full_path)}: "
                        f"{remaining} bytes remaining at offset {end + 1 - remaining}"
                    )
            except (BrokenPipeError, ConnectionResetError):
                self.close_connection = True
            except OSError as exc:
                self.close_connection = True
                log(
                    f"[disc-server] Read error on {os.path.basename(full_path)} "
                    f"(range {start}-{end}): {exc}"
                )

    return DiscHTTPHandler


def main() -> None:
    parser = argparse.ArgumentParser(description="Live DVD/Blu-ray HTTP Range server for NookPlay")
    parser.add_argument(
        "disc_path",
        nargs="?",
        default=None,
        help="Optional mounted disc path (e.g. /Volumes/24_S6_D3). Auto-detects when omitted.",
    )
    parser.add_argument("--host", default="0.0.0.0", help="Bind address (default: 0.0.0.0)")
    parser.add_argument("--port", type=int, default=8080, help="HTTP port (default: 8080)")
    parser.add_argument(
        "--name",
        default=socket.gethostname().replace(".local", ""),
        help="Display name advertised via Bonjour",
    )
    parser.add_argument("--libmmbd", default=DEFAULT_LIBMMBD_PATH, help="Path to MakeMKV libmmbd_new.dylib")
    parser.add_argument("--no-bonjour", action="store_true", help="Disable _nookplay-disc._tcp Bonjour broadcast")
    args = parser.parse_args()

    manager = DiscManager(args.disc_path, args.libmmbd)
    server = ThreadingHTTPServer((args.host, args.port), make_handler(manager, args.name))
    server.daemon_threads = True

    bonjour = BonjourAdvertiser(args.name, args.port) if not args.no_bonjour else None
    if bonjour:
        bonjour.start()

    def shutdown(signum, frame):
        print("\n[disc-server] Shutting down…", flush=True)
        threading.Thread(target=server.shutdown, daemon=True).start()

    signal.signal(signal.SIGINT, shutdown)
    signal.signal(signal.SIGTERM, shutdown)

    lan_ip = detect_primary_lan_ip()
    print(f"[disc-server] Listening on http://{lan_ip}:{args.port}/ (manifest: /v1/disc)", flush=True)

    try:
        server.serve_forever()
    finally:
        if bonjour:
            bonjour.stop()
        server.server_close()
        manager.close()


if __name__ == "__main__":
    main()
