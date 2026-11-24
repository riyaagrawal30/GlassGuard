"""FastAPI backend that receives frames from the phone app and serves the dashboard.

Owner: Streaming and glasses lead (Aryan).

In plain words, this is the "middle" of the system:

  phone / laptop camera  --JPEG frames over WebSocket-->  this server
  this server: decode -> pipeline (detectors, blur, fail-closed gate) -> safe frame
  safe frame  --> dashboard (blurred preview)  and  --> ffmpeg -> Twitch / Kick
  raw frame   --> dashboard (raw preview) ONLY. Raw never goes to the publisher.

Frames live in memory only and are replaced by the next one; nothing is written to disk.

Run from the repo root:
    python -m server.app            # this computer only: http://localhost:8000
    python -m server.app --lan      # phones on the same Wi-Fi too (HTTPS, self-signed certificate)

Pages:   /  dashboard     /relay  camera relay (open on the phone)
Inputs:  WS /ws/ingest (binary JPEG per message)   or   POST /api/ingest (JPEG body, fallback)
"""

import argparse
import asyncio
import socket
import subprocess
import threading
import time
from pathlib import Path

import cv2
import numpy as np
from fastapi import FastAPI, Request, WebSocket, WebSocketDisconnect
from fastapi.responses import FileResponse, JSONResponse, StreamingResponse
from fastapi.staticfiles import StaticFiles
from pydantic import BaseModel

from pipeline.pipeline import Pipeline
from pipeline.publish import Publisher, ffmpeg_available, load_stream_config

ROOT = Path(__file__).resolve().parent.parent
DASHBOARD = ROOT / "dashboard"
# Dev HTTPS certificate lives outside the repo so its private key can never be committed.
CERT_DIR = Path.home() / ".glassguard" / "certs"
MAX_FRAME_BYTES = 4 * 1024 * 1024


class LiveSession:
    """Holds the newest input frame and the newest outputs, and runs the pipeline in a worker thread.

    If frames arrive faster than the pipeline can handle, older ones are dropped and only
    the newest is processed, so the delay never builds up.
    """

    def __init__(self):
        self.pipeline = Pipeline()
        self.publisher = None
        self._cond = threading.Condition()
        self._pending = None          # (jpeg bytes, arrival time) waiting to be processed
        self.raw_jpeg = None          # newest raw frame, for the dashboard's raw panel only
        self.safe_jpeg = None         # newest gated frame
        self.version = 0              # goes up every time safe_jpeg changes
        self.last_input_at = 0.0
        self.dropped = 0
        self.sources = 0              # open camera connections
        self.last_result = None
        threading.Thread(target=self._worker, daemon=True).start()
        threading.Thread(target=self._watchdog, daemon=True).start()

    def submit(self, jpeg):
        with self._cond:
            if self._pending is not None:
                self.dropped += 1
            self._pending = (jpeg, time.monotonic())
            self.last_input_at = time.monotonic()
            self._cond.notify()

    def _worker(self):
        while True:
            with self._cond:
                while self._pending is None:
                    self._cond.wait()
                jpeg, arrived = self._pending
                self._pending = None
            frame = cv2.imdecode(np.frombuffer(jpeg, np.uint8), cv2.IMREAD_COLOR)  # None if broken
            result = self.pipeline.process(frame, arrived_at=arrived)
            self._publish(result, raw_jpeg=jpeg if frame is not None else None)

    def _watchdog(self):
        """While streaming, if the camera goes quiet the publisher already sends hold frames.
        This also shows a hold frame on the dashboard so the streamer sees what viewers see."""
        while True:
            time.sleep(0.25)
            if self.safe_jpeg is not None and time.monotonic() - self.last_input_at > 1.0:
                if self.last_result is None or self.last_result.status != "missing":
                    self._publish(self.pipeline.missing_frame(), raw_jpeg=None)

    def _publish(self, result, raw_jpeg):
        self.last_result = result
        ok, buf = cv2.imencode(".jpg", result.frame, [cv2.IMWRITE_JPEG_QUALITY, 80])
        self.raw_jpeg = raw_jpeg
        if ok:
            self.safe_jpeg = buf.tobytes()
            self.version += 1
        if self.publisher is not None:
            self.publisher.send(result.frame)   # gated frame only

    def status(self):
        s = self.pipeline.stats.snapshot()
        r = self.last_result
        return {
            "input": {
                "connected": self.sources > 0 or (time.monotonic() - self.last_input_at) < 2,
                "connections": self.sources,
                "seconds_since_frame": round(time.monotonic() - self.last_input_at, 1) if self.last_input_at else None,
                "dropped": self.dropped,
            },
            "pipeline": {**s, "last_status": r.status if r else None, "last_reason": r.reason if r else "",
                         "last_boxes": len(r.boxes) if r else 0},
            "settings": self.pipeline.settings(),
            "stream": self.publisher.status() if self.publisher else
                      {"state": "idle", "ffmpeg": ffmpeg_available(), **load_stream_config().public_info()},
        }


session = LiveSession()
app = FastAPI(title="GlassGuard backend")
app.mount("/static", StaticFiles(directory=DASHBOARD), name="static")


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


@app.post("/api/ingest")
async def ingest_http(request: Request):
    """Fallback for browsers that refuse a WebSocket to a self-signed server (some iPhones)."""
    data = await request.body()
    if not data or len(data) > MAX_FRAME_BYTES:
        return JSONResponse({"error": "empty or too large"}, status_code=400)
    session.submit(data)
    return {"ok": True}


# ---------- frames out (dashboard previews) ----------

async def _mjpeg(get_jpeg):
    """Motion-JPEG: a never-ending HTTP response of JPEGs. An <img> tag can show it directly."""
    last = -1
    while True:
        if session.version != last and get_jpeg() is not None:
            last = session.version
            jpg = get_jpeg()
            yield b"--frame\r\nContent-Type: image/jpeg\r\nContent-Length: " + str(len(jpg)).encode() + b"\r\n\r\n" + jpg + b"\r\n"
        await asyncio.sleep(1 / 30)


def _mjpeg_response(get_jpeg):
    return StreamingResponse(_mjpeg(get_jpeg), media_type="multipart/x-mixed-replace; boundary=frame",
                             headers={"Cache-Control": "no-store"})


@app.get("/video/blurred.mjpg")
def video_blurred():
    return _mjpeg_response(lambda: session.safe_jpeg)


@app.get("/video/raw.mjpg")
def video_raw():
    # Raw is for the streamer's own preview only. It is never sent to the publisher.
    return _mjpeg_response(lambda: session.raw_jpeg or session.safe_jpeg)


# ---------- controls ----------

@app.get("/api/status")
def status():
    return session.status()


class Settings(BaseModel):
    enabled: dict[str, bool] | None = None
    blur_strength: int | None = None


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


# ---------- running it ----------

def lan_ip():
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.connect(("10.255.255.255", 1))  # no packet is sent; this just picks the Wi-Fi interface
        return s.getsockname()[0]
    except OSError:
        return "127.0.0.1"
    finally:
        s.close()


def ensure_dev_cert(ip):
    """Make a self-signed HTTPS certificate for this computer's LAN address (once).
    Phones only allow camera access on HTTPS pages, so --lan needs this."""
    CERT_DIR.mkdir(parents=True, exist_ok=True)
    cert, key = CERT_DIR / f"{ip}.pem", CERT_DIR / f"{ip}-key.pem"
    if not cert.exists() or not key.exists():
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "365",
                        "-keyout", str(key), "-out", str(cert), "-subj", "/CN=GlassGuard dev",
                        "-addext", f"subjectAltName=IP:{ip},DNS:localhost,IP:127.0.0.1"],
                       check=True, capture_output=True)
        key.chmod(0o600)
    return str(cert), str(key)


def main():
    import uvicorn

    ap = argparse.ArgumentParser(description="GlassGuard backend")
    ap.add_argument("--lan", action="store_true", help="let phones on the same Wi-Fi connect (HTTPS)")
    ap.add_argument("--port", type=int, default=8000)
    args = ap.parse_args()

    if args.lan:
        ip = lan_ip()
        cert, key = ensure_dev_cert(ip)
        print(f"\n  Dashboard:  https://{ip}:{args.port}/")
        print(f"  Phone:      https://{ip}:{args.port}/relay")
        print("  Your browser will warn about the certificate (it is self-made). Choose 'visit anyway'.\n")
        uvicorn.run(app, host="0.0.0.0", port=args.port, ssl_certfile=cert, ssl_keyfile=key, log_level="warning")
    else:
        print(f"\n  Dashboard:  http://localhost:{args.port}/")
        print(f"  Camera:     http://localhost:{args.port}/relay   (this computer's webcam)\n")
        uvicorn.run(app, host="127.0.0.1", port=args.port, log_level="warning")


if __name__ == "__main__":
    main()
