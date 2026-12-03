"""FastAPI backend that receives frames from the phone app and serves the dashboard.

Owner: Streaming and glasses lead (Aryan).

In plain words, this is the "middle" of the system:

  iPhone app / browser camera  --JPEG frames over WebSocket-->  this server
  this server: decode -> pipeline (detectors, blur, fail-closed gate) -> safe frame
  safe frame  --> dashboard and iPhone app previews, and --> ffmpeg -> Twitch / Kick
  raw frame   --> the dashboard's raw preview ONLY. Raw never goes to the publisher.

Frames live in memory only and are replaced by the next one; nothing is written to disk.

Run from the repo root:
    python -m server.app            # this computer only: http://localhost:8000
    python -m server.app --lan      # phones on the same Wi-Fi too (HTTPS). The iPhone app finds it by itself.

Pages:    /  dashboard     /relay  browser camera relay
Inputs:   WS /ws/ingest   (binary JPEG per message, server answers "ok")   or   POST /api/ingest
Previews: WS /ws/preview  (viewer sends "next", gets the newest frame: no delay builds up)
"""

import argparse
import asyncio
import atexit
import hashlib
import ipaddress
import json
import os
import shutil
import socket
import ssl
import subprocess
import threading
import time
from pathlib import Path
from typing import Optional

import cv2
import numpy as np
from fastapi import FastAPI, Request, WebSocket, WebSocketDisconnect
from fastapi.responses import FileResponse, JSONResponse, StreamingResponse
from fastapi.staticfiles import StaticFiles
from pydantic import BaseModel

from pipeline.pipeline import Pipeline
from pipeline.preview import test_pattern
from pipeline.publish import Publisher, ffmpeg_available, load_stream_config
from server import recorder as rec

ROOT = Path(__file__).resolve().parent.parent
DASHBOARD = ROOT / "dashboard"
# Dev HTTPS certificate lives outside the repo so its private key can never be committed.
CERT_DIR = Path.home() / ".glassguard" / "certs"
MAX_FRAME_BYTES = 4 * 1024 * 1024
# Previews are only for looking at, so they are sent smaller than the real frame.
# Fewer bytes per frame = less delay on Wi-Fi. The stream itself still uses full size.
PREVIEW_MAX_SIDE = 960
PREVIEW_QUALITY = 75
BONJOUR_TYPE = "_glassguard._tcp"


def preview_jpeg(img):
    h, w = img.shape[:2]
    scale = PREVIEW_MAX_SIDE / max(h, w)
    if scale < 1:
        img = cv2.resize(img, (int(w * scale), int(h * scale)), interpolation=cv2.INTER_AREA)
    ok, buf = cv2.imencode(".jpg", img, [cv2.IMWRITE_JPEG_QUALITY, PREVIEW_QUALITY])
    return buf.tobytes() if ok else None


class LiveSession:
    """Holds the newest input frame and the newest previews, and runs the pipeline in a worker thread.

    If frames arrive faster than the pipeline can handle, older ones are dropped and only
    the newest is processed, so the delay never builds up.
    """

    def __init__(self):
        self.pipeline = Pipeline()
        self.publisher = None
        self._cond = threading.Condition()
        self._pending = None          # (jpeg bytes or decoded frame, arrival time) waiting to be processed
        # Newest previews, replaced as ONE tuple so a reader never sees a mix of two frames:
        # (version, blurred jpeg, raw jpeg or None, arrival time, gate status)
        self.preview = (0, None, None, 0.0, None)
        self.last_input_at = 0.0
        self.dropped = 0
        self.sources = 0              # open camera connections
        self.last_result = None
        self.recorder = rec.Recorder()   # off until the streamer turns it on
        self.camera = None               # "webcam" / "test" while the laptop's own camera feeds the pipeline
        self._camera_stop = threading.Event()
        threading.Thread(target=self._worker, daemon=True).start()
        threading.Thread(target=self._watchdog, daemon=True).start()
        threading.Thread(target=self._cleanup_loop, daemon=True).start()

    def submit(self, jpeg_or_frame):
        """A new input frame: JPEG bytes (phone, browser) or an already-decoded image (laptop camera)."""
        with self._cond:
            if self._pending is not None:
                self.dropped += 1
            self._pending = (jpeg_or_frame, time.monotonic())
            self.last_input_at = time.monotonic()
            self._cond.notify()

    # ---- the laptop's own camera (started from the phone app's "Laptop webcam" choice) ----

    def start_camera(self, kind="webcam", index=0):
        """kind "webcam": this computer's camera. kind "test": a moving test picture (no camera needed)."""
        self.stop_camera()
        if kind == "webcam":
            cap = cv2.VideoCapture(index)
            if not cap.isOpened():
                raise RuntimeError("Couldn't open the laptop's camera. On macOS, allow camera access for "
                                   "the app that started the server (System Settings > Privacy & Security > Camera).")
        else:
            cap = None
        self._camera_stop = threading.Event()
        self.camera = kind
        threading.Thread(target=self._camera_loop, args=(cap, self._camera_stop), daemon=True).start()

    def stop_camera(self):
        self._camera_stop.set()
        self.camera = None

    def _camera_loop(self, cap, stop):
        began = time.monotonic()
        try:
            while not stop.is_set():
                if cap is None:
                    frame = test_pattern(time.monotonic() - began)
                    time.sleep(1 / 30)
                else:
                    ok, frame = cap.read()
                    if not ok:
                        time.sleep(0.05)
                        continue
                self.submit(frame)
        finally:
            if cap is not None:
                cap.release()

    def _cleanup_loop(self):
        """Delete recordings older than 14 days: now, then every hour."""
        while True:
            removed = rec.delete_old()
            if removed:
                print(f"  Deleted {removed} recording(s) older than {rec.KEEP_DAYS} days", flush=True)
            time.sleep(3600)

    def _worker(self):
        while True:
            with self._cond:
                while self._pending is None:
                    self._cond.wait()
                data, arrived = self._pending
                self._pending = None
            if isinstance(data, np.ndarray):
                frame = data
            else:
                frame = cv2.imdecode(np.frombuffer(data, np.uint8), cv2.IMREAD_COLOR)  # None if broken
            result = self.pipeline.process(frame, arrived_at=arrived)
            self._publish(result, raw_frame=frame, arrived=arrived)

    def _watchdog(self):
        """If the camera goes quiet, show a fully blurred hold frame so the streamer
        sees exactly what viewers see (the publisher does the same for the stream)."""
        while True:
            time.sleep(0.25)
            if self.preview[1] is not None and time.monotonic() - self.last_input_at > 1.0:
                if self.last_result is None or self.last_result.status != "missing":
                    self._publish(self.pipeline.missing_frame(), raw_frame=None, arrived=time.monotonic())

    def _publish(self, result, raw_frame, arrived):
        self.last_result = result
        if self.publisher is not None:
            self.publisher.send(result.frame)   # gated frame only
        if self.recorder.enabled:
            self.recorder.write(result.frame, raw_frame)   # only when the streamer turned recording on
        safe = preview_jpeg(result.frame)
        raw = preview_jpeg(raw_frame) if raw_frame is not None else None
        if safe is not None:
            self.preview = (self.preview[0] + 1, safe, raw, arrived, result.status)

    def status(self):
        s = self.pipeline.stats.snapshot()
        r = self.last_result
        return {
            "input": {
                "connected": self.sources > 0 or (time.monotonic() - self.last_input_at) < 2,
                "connections": self.sources,
                "seconds_since_frame": round(time.monotonic() - self.last_input_at, 1) if self.last_input_at else None,
                "dropped": self.dropped,
                "laptop_camera": self.camera,
            },
            "recording": self.recorder.status(),
            "pipeline": {**s, "last_status": r.status if r else None, "last_reason": r.reason if r else "",
                         "last_boxes": len(r.boxes) if r else 0},
            "settings": self.pipeline.settings(),
            "stream": self.publisher.status() if self.publisher else
                      {"state": "idle", "ffmpeg": ffmpeg_available(), **load_stream_config().public_info()},
        }


session = LiveSession()
app = FastAPI(title="GlassGuard backend")
app.mount("/static", StaticFiles(directory=DASHBOARD), name="static")


@app.middleware("http")
async def always_fresh(request, call_next):
    """Tell browsers to check for a newer version of every page and script before using a
    saved copy. Without this, a browser can keep showing an old dashboard after an update.
    Unchanged files are not downloaded again (the browser just gets "not modified")."""
    response = await call_next(request)
    response.headers.setdefault("Cache-Control", "no-cache")
    return response


# ---------- pages ----------

@app.get("/")
def dashboard_page():
    return FileResponse(DASHBOARD / "index.html")


@app.get("/relay")
def relay_page():
    return FileResponse(DASHBOARD / "relay.html")


@app.get("/manifest.webmanifest")
def manifest():
    return FileResponse(DASHBOARD / "manifest.webmanifest", media_type="application/manifest+json")


@app.get("/sw.js")
def service_worker():
    # Served from the root so it may control every page (the "installable app" part).
    return FileResponse(DASHBOARD / "sw.js", media_type="application/javascript")


# ---------- frames in ----------

@app.websocket("/ws/ingest")
async def ingest_ws(ws: WebSocket):
    await ws.accept()
    session.sources += 1
    who = ws.client.host if ws.client else "?"
    print(f"  Camera connected from {who}", flush=True)   # so you can see the phone got through
    try:
        while True:
            msg = await ws.receive()
            if msg.get("type") == "websocket.disconnect":
                break
            data = msg.get("bytes")
            if data and len(data) <= MAX_FRAME_BYTES:
                session.submit(data)
                await ws.send_text("ok")   # lets the phone send the next frame (simple flow control)
    except WebSocketDisconnect:
        pass
    finally:
        session.sources -= 1
        print(f"  Camera disconnected ({who})", flush=True)


@app.post("/api/ingest")
async def ingest_http(request: Request):
    """Fallback for browsers that refuse a WebSocket to a self-signed server (some iPhones)."""
    data = await request.body()
    if not data or len(data) > MAX_FRAME_BYTES:
        return JSONResponse({"error": "empty or too large"}, status_code=400)
    session.submit(data)
    return {"ok": True}


# ---------- frames out (previews) ----------

@app.websocket("/ws/preview")
async def preview_ws(ws: WebSocket):
    """Pull-based preview, used by the dashboard and the iPhone app.

    The viewer sends "next" (or "next raw" to also get the raw frame). The server answers
    with a small JSON header, then the newest blurred JPEG (then the raw JPEG). Only one
    frame is ever on its way, so a slow connection shows fewer frames per second instead
    of falling further and further behind (which is what the old MJPEG previews did).
    """
    await ws.accept()
    last = -1
    try:
        while True:
            want = await ws.receive_text()
            deadline = time.monotonic() + 1.0
            while session.preview[0] == last and time.monotonic() < deadline:
                await asyncio.sleep(0.005)   # wait for a frame newer than the one the viewer has
            version, safe, raw, arrived, status = session.preview
            if safe is None:
                await ws.send_text(json.dumps({"empty": True}))
                continue
            send_raw = "raw" in want and raw is not None
            await ws.send_text(json.dumps({"version": version, "status": status, "raw": send_raw,
                                           "age_ms": round((time.monotonic() - arrived) * 1000)}))
            await ws.send_bytes(safe)
            if send_raw:
                await ws.send_bytes(raw)
            last = version
    except WebSocketDisconnect:
        pass


async def _mjpeg(pick):
    """Motion-JPEG, kept for tools like an OBS Browser/Media source on this computer.
    Not used by the dashboard any more: on slow links it piles up delay."""
    last = -1
    while True:
        version, safe, raw, _, _ = session.preview
        jpg = pick(safe, raw)
        if version != last and jpg is not None:
            last = version
            yield b"--frame\r\nContent-Type: image/jpeg\r\nContent-Length: " + str(len(jpg)).encode() + b"\r\n\r\n" + jpg + b"\r\n"
        await asyncio.sleep(1 / 30)


def _mjpeg_response(pick):
    return StreamingResponse(_mjpeg(pick), media_type="multipart/x-mixed-replace; boundary=frame",
                             headers={"Cache-Control": "no-store"})


@app.get("/video/blurred.mjpg")
def video_blurred():
    return _mjpeg_response(lambda safe, raw: safe)


@app.get("/video/raw.mjpg")
def video_raw():
    # Raw is for the streamer's own preview only. It is never sent to the publisher.
    return _mjpeg_response(lambda safe, raw: raw or safe)


# ---------- controls ----------

@app.get("/api/status")
def status():
    return session.status()


class Settings(BaseModel):
    enabled: Optional[dict[str, bool]] = None
    blur_strength: Optional[int] = None


@app.post("/api/settings")
def update_settings(s: Settings):
    session.pipeline.update_settings(enabled=s.enabled, blur_strength=s.blur_strength)
    return session.pipeline.settings()


class StreamStart(BaseModel):
    test_mode: bool = True   # Twitch bandwidth test: video reaches Twitch but nobody can watch it


@app.post("/api/stream/start")
def stream_start(body: StreamStart):
    # The key is read from .env on the server. It is never sent to or from the browser.
    if session.publisher is not None:
        session.publisher.stop()
    pub = Publisher(load_stream_config(), twitch_bandwidth_test=body.test_mode)
    pub.start()
    session.publisher = pub if pub.state != "error" else None
    return pub.status()


@app.post("/api/stream/stop")
def stream_stop():
    if session.publisher is not None:
        session.publisher.stop()
        st = session.publisher.status()
        session.publisher = None
        return st
    return {"state": "idle"}


# ---------- the laptop's own camera (the phone app's "Laptop webcam" choice) ----------

class Source(BaseModel):
    camera: str = "off"   # "webcam" (this computer's camera), "test" (moving test picture) or "off"
    index: int = 0        # which camera, if the computer has more than one


@app.post("/api/source")
def set_source(s: Source):
    if s.camera == "off":
        session.stop_camera()
    elif s.camera in ("webcam", "test"):
        try:
            session.start_camera(s.camera, s.index)
        except RuntimeError as e:
            return JSONResponse({"error": str(e)}, status_code=409)
    else:
        return JSONResponse({"error": "camera must be webcam, test or off"}, status_code=400)
    return {"camera": session.camera}


# ---------- recordings (opt-in, deleted after 14 days) ----------

def from_this_computer(request: Request):
    """Recordings include the ORIGINAL (unblurred) video, so listing, downloading and deleting
    them only works from the laptop itself, never from another device on the Wi-Fi."""
    host = request.client.host if request.client else ""
    return host in ("127.0.0.1", "::1", "::ffff:127.0.0.1")


class RecordingSwitch(BaseModel):
    enabled: bool


@app.post("/api/recording")
def set_recording(r: RecordingSwitch):
    try:
        session.recorder.start() if r.enabled else session.recorder.stop()
    except RuntimeError as e:
        return JSONResponse({"error": str(e)}, status_code=409)
    return session.recorder.status()


@app.get("/api/recordings")
def list_recordings(request: Request):
    local = from_this_computer(request)
    return {"local": local, "keep_days": rec.KEEP_DAYS, "recording": session.recorder.status(),
            "recordings": rec.list_recordings() if local else []}


@app.get("/recordings/{recording_id}/{kind}.mp4")
def download_recording(recording_id: str, kind: str, request: Request):
    if not from_this_computer(request):
        return JSONResponse({"error": "Download recordings on the laptop itself."}, status_code=403)
    path = rec.recording_path(recording_id, kind)
    if path is None:
        return JSONResponse({"error": "No such recording."}, status_code=404)
    return FileResponse(path, media_type="video/mp4", filename=f"GlassGuard {recording_id} {kind}.mp4")


@app.delete("/api/recordings/{recording_id}")
def delete_recording(recording_id: str, request: Request):
    if not from_this_computer(request):
        return JSONResponse({"error": "Delete recordings on the laptop itself."}, status_code=403)
    if session.recorder.enabled and session.recorder.session and session.recorder.session.name == recording_id:
        return JSONResponse({"error": "That recording is still in progress."}, status_code=409)
    return {"deleted": rec.delete_recording(recording_id)}


# Finish any recording properly (so the MP4 files are playable) when the server shuts down.
atexit.register(session.recorder.stop)


# ---------- running it ----------

def lan_addresses():
    """This computer's addresses that a phone on the same network can connect to.

    IPv4 first (most Wi-Fi), then IPv6. Some phone hotspots (for example T-Mobile's) only
    hand out IPv6 addresses; there the Mac's IPv4 address is a 192.0.0.x translation
    address that only works on the Mac itself, so it is left out.
    """
    found = []
    for family, probe in ((socket.AF_INET, "10.255.255.255"), (socket.AF_INET6, "2001:4860:4860::8888")):
        s = socket.socket(family, socket.SOCK_DGRAM)
        try:
            s.connect((probe, 1))   # sends nothing: it just asks which address we would use
            ip = s.getsockname()[0]
        except OSError:
            continue
        finally:
            s.close()
        addr = ipaddress.ip_address(ip)
        if addr.is_loopback or addr.is_link_local or ip.startswith("192.0.0."):
            continue
        found.append(ip)
    return found or ["127.0.0.1"]


def url_host(ip):
    """IPv6 addresses go in [brackets] inside a web address."""
    return f"[{ip}]" if ":" in ip else ip


def ensure_dev_cert(ips):
    """Make a self-signed HTTPS certificate for this computer's addresses (once per network).
    Phones only allow camera access on HTTPS pages, so --lan needs this."""
    CERT_DIR.mkdir(parents=True, exist_ok=True)
    stem = ips[0].replace(":", "-")
    cert, key = CERT_DIR / f"{stem}.pem", CERT_DIR / f"{stem}-key.pem"
    if not cert.exists() or not key.exists():
        san = ",".join(f"IP:{ip}" for ip in ips) + ",DNS:localhost,IP:127.0.0.1"
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "365",
                        "-keyout", str(key), "-out", str(cert), "-subj", "/CN=GlassGuard dev",
                        "-addext", f"subjectAltName={san}"],
                       check=True, capture_output=True)
        key.chmod(0o600)
    return str(cert), str(key)


def cert_fingerprint(cert_path):
    """SHA-256 of the certificate. The iPhone app only trusts a server whose certificate matches it."""
    der = ssl.PEM_cert_to_DER_cert(Path(cert_path).read_text())
    return hashlib.sha256(der).hexdigest()


def advertise(port, ips, fingerprint):
    """Announce this server on the Wi-Fi with Bonjour (the same thing AirPrint uses), so the
    iPhone app finds it without anyone typing an address. It lists every address; the app
    tries each and uses the first that answers. Uses macOS's built-in dns-sd tool.
    On other systems this is skipped and the app's "Enter address" option still works."""
    if not shutil.which("dns-sd"):
        return None
    # If an earlier server was killed hard, its announcement can still be running and telling
    # phones an old address. Clear out any leftover GlassGuard announcements first.
    subprocess.run(["pkill", "-f", f"dns-sd -R .* {BONJOUR_TYPE} "], capture_output=True)
    name = f"GlassGuard ({socket.gethostname().split('.')[0]})"
    dns_sd = ["dns-sd", "-R", name, BONJOUR_TYPE, "local", str(port),
              f"ip={ips[0]}", f"ips={','.join(ips)}", f"port={port}", f"sha256={fingerprint}"]
    # A tiny shell "babysitter" runs dns-sd and stops it within a second of this server
    # going away, even if the server is killed hard (when Python's own cleanup never runs).
    babysit = 'P=$1; shift; "$@" & D=$!; while kill -0 "$P" 2>/dev/null; do sleep 1; done; kill "$D"'
    proc = subprocess.Popen(["/bin/sh", "-c", babysit, "sh", str(os.getpid()), *dns_sd],
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    atexit.register(proc.terminate)
    return name


def main():
    import uvicorn

    ap = argparse.ArgumentParser(description="GlassGuard backend")
    ap.add_argument("--lan", action="store_true", help="let phones on the same Wi-Fi connect (HTTPS)")
    ap.add_argument("--port", type=int, default=8000)
    args = ap.parse_args()

    if args.lan:
        ips = lan_addresses()
        cert, key = ensure_dev_cert(ips)
        name = advertise(args.port, ips, cert_fingerprint(cert))
        host = url_host(ips[0])
        print(f"\n  Addresses:   {', '.join(ips)}")
        print(f"  Dashboard:   https://{host}:{args.port}/")
        print(f"  iPhone app:  open GlassGuard; it finds '{name}' by itself" if name else
              f"  iPhone app:  tap 'Enter address' and type {host}:{args.port}")
        print(f"  Browser:     https://{host}:{args.port}/relay  (accept the certificate warning)\n")
        # Listen on IPv4 AND IPv6 at once, so IPv6-only hotspots work too.
        if socket.has_dualstack_ipv6():
            sock = socket.create_server(("::", args.port), family=socket.AF_INET6, dualstack_ipv6=True)
        else:
            sock = socket.create_server(("0.0.0.0", args.port))
        config = uvicorn.Config(app, ssl_certfile=cert, ssl_keyfile=key, log_level="warning")
        uvicorn.Server(config).run(sockets=[sock])
    else:
        print(f"\n  Dashboard:  http://localhost:{args.port}/")
        print(f"  Camera:     http://localhost:{args.port}/relay   (or use the camera button on the dashboard)")
        print("  Phones:     restart with --lan\n")
        uvicorn.run(app, host="127.0.0.1", port=args.port, log_level="warning")


if __name__ == "__main__":
    main()
