"""Sends the blurred video to Twitch or Kick over RTMP(S). Reads RTMP_URL and STREAM_KEY from .env and never prints or logs the key.

Owner: Streaming and glasses lead (Aryan).

In plain words: we start ffmpeg (a video encoder program) and pipe our blurred
frames into it one by one. ffmpeg compresses them to H.264 and pushes them to the
platform's RTMP server, exactly like OBS would.

Safety rules built in:
- Only frames that came out of the pipeline's gate are ever passed to send().
- The publisher writes frames at a steady rate (e.g. 30 per second). If no new
  safe frame arrived in time, it writes a fully blurred "hold" frame instead of
  freezing or guessing (fail-closed on the output side too).
- The stream key is read from .env, is never printed, and is scrubbed out of
  anything ffmpeg prints before we show it. Note: it is still visible to other
  programs on this computer in the ffmpeg command line (e.g. `ps`), like with OBS.

Needs ffmpeg installed:  brew install ffmpeg
OBS is the other option (see pipeline/README.md); it does not need this file.
"""

import os
import shutil
import subprocess
import threading
import time
from collections import deque
from dataclasses import dataclass

import cv2
import numpy as np
from dotenv import load_dotenv

from pipeline.blur import blur_full, placeholder_frame

# Encrypted RTMPS on port 443: the key isn't sent in the clear, and it gets through
# networks (like campus Wi-Fi) that block RTMP's usual port 1935.
TWITCH_DEFAULT_URL = "rtmps://live.twitch.tv:443/app"


@dataclass
class StreamConfig:
    platform: str
    rtmp_url: str
    _stream_key: str

    @property
    def has_key(self):
        return bool(self._stream_key)

    def target(self, twitch_bandwidth_test=False):
        """Full ingest address. Used only to start ffmpeg; never print it."""
        key = self._stream_key
        if twitch_bandwidth_test and self.platform == "twitch":
            # Twitch accepts the video but does not show it to anyone. Safe for testing.
            key += "?bandwidthtest=true"
        return self.rtmp_url.rstrip("/") + "/" + key

    def redact(self, text):
        return text.replace(self._stream_key, "****") if self._stream_key else text

    def __repr__(self):  # so an accidental print() never shows the key
        return f"StreamConfig(platform={self.platform!r}, rtmp_url={self.rtmp_url!r}, key={'set' if self.has_key else 'missing'})"

    __str__ = __repr__

    def public_info(self):
        """What the dashboard may see: no key, only whether one is set."""
        return {"platform": self.platform, "rtmp_url": self.rtmp_url, "key_configured": self.has_key}


def load_stream_config():
    """Read STREAM_PLATFORM, RTMP_URL and STREAM_KEY from .env (or the environment)."""
    load_dotenv()
    platform = (os.getenv("STREAM_PLATFORM") or "twitch").split("#")[0].strip().lower()
    url = (os.getenv("RTMP_URL") or "").strip()
    if not url and platform == "twitch":
        url = TWITCH_DEFAULT_URL
    return StreamConfig(platform=platform, rtmp_url=url, _stream_key=(os.getenv("STREAM_KEY") or "").strip())


def ffmpeg_available():
    return shutil.which("ffmpeg") is not None


def fit_to_canvas(frame, width, height):
    """Resize a frame to fit inside width x height without stretching, padding with black.
    Glasses video is portrait (720x1280), so on a landscape stream it gets black bars at the sides."""
    h, w = frame.shape[:2]
    if (w, h) == (width, height):
        return frame
    scale = min(width / w, height / h)
    new_w, new_h = max(1, int(w * scale)), max(1, int(h * scale))
    resized = cv2.resize(frame, (new_w, new_h), interpolation=cv2.INTER_AREA)
    canvas = np.zeros((height, width, 3), dtype=np.uint8)
    x, y = (width - new_w) // 2, (height - new_h) // 2
    canvas[y:y + new_h, x:x + new_w] = resized
    return canvas


class Publisher:
    """Pushes safe frames to an RTMP server at a fixed frame rate using ffmpeg."""

    def __init__(self, config, width=1280, height=720, fps=30, bitrate_kbps=3000,
                 max_gap_ms=500, twitch_bandwidth_test=True):
        self.config = config
        self.width, self.height, self.fps = width, height, fps
        self.bitrate_kbps = bitrate_kbps
        self.max_gap_ms = max_gap_ms
        self.twitch_bandwidth_test = twitch_bandwidth_test
        self._latest = None
        self._latest_at = 0.0
        self._lock = threading.Lock()
        self._proc = None
        self._thread = None
        self._running = False
        self.state = "idle"            # idle -> starting -> live -> stopped / error
        self.error = ""
        self.frames_sent = 0
        self.hold_frames = 0           # frames we filled with a blurred hold because input was late
        self._log = deque(maxlen=20)   # last lines from ffmpeg, key already removed

    # ---- public ----

    def start(self):
        if self._running:
            return
        if not ffmpeg_available():
            self._set_error("ffmpeg is not installed (brew install ffmpeg)")
            return
        if not self.config.has_key or not self.config.rtmp_url:
            self._set_error("RTMP_URL / STREAM_KEY missing in .env")
            return
        self.state, self.error = "starting", ""
        self.frames_sent = self.hold_frames = 0
        self._proc = subprocess.Popen(self._command(), stdin=subprocess.PIPE,
                                      stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        self._running = True
        threading.Thread(target=self._read_ffmpeg_output, daemon=True).start()
        self._thread = threading.Thread(target=self._write_loop, daemon=True)
        self._thread.start()

    def stop(self):
        self._running = False
        if self._thread:
            self._thread.join(timeout=2)
        if self._proc:
            try:
                self._proc.stdin.close()
            except Exception:
                pass
            try:
                self._proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self._proc.kill()
        self._proc = None
        if self.state != "error":
            self.state = "stopped"

    def send(self, safe_frame):
        """Hand over the newest frame from the pipeline's gate. Never pass a raw frame here."""
        with self._lock:
            self._latest = safe_frame
            self._latest_at = time.monotonic()

    def status(self):
        return {"state": self.state, "error": self.error, "frames_sent": self.frames_sent,
                "hold_frames": self.hold_frames, "test_mode": self.twitch_bandwidth_test,
                "log": list(self._log)[-5:], **self.config.public_info()}

    # ---- internals ----

    def _command(self):
        gop = self.fps * 2  # a keyframe every 2 seconds, which Twitch and Kick ask for
        return [
            "ffmpeg", "-hide_banner", "-loglevel", "warning",
            # input 1: raw BGR frames from Python on stdin
            "-f", "rawvideo", "-pix_fmt", "bgr24", "-s", f"{self.width}x{self.height}",
            "-r", str(self.fps), "-i", "pipe:0",
            # input 2: silent audio (platforms expect an audio track; glasses audio is out of scope)
            "-f", "lavfi", "-i", "anullsrc=channel_layout=stereo:sample_rate=44100",
            "-map", "0:v", "-map", "1:a",
            # H.264, constant bitrate, low-latency settings
            "-c:v", "libx264", "-preset", "veryfast", "-tune", "zerolatency", "-pix_fmt", "yuv420p",
            "-b:v", f"{self.bitrate_kbps}k", "-minrate", f"{self.bitrate_kbps}k",
            "-maxrate", f"{self.bitrate_kbps}k", "-bufsize", f"{self.bitrate_kbps * 2}k",
            "-g", str(gop), "-keyint_min", str(gop), "-sc_threshold", "0",
            "-c:a", "aac", "-b:a", "128k",
            "-f", "flv", self.config.target(self.twitch_bandwidth_test),
        ]

    def _write_loop(self):
        interval = 1.0 / self.fps
        next_t = time.monotonic()
        last_fresh = placeholder_frame(self.width, self.height)
        hold = None
        while self._running:
            with self._lock:
                frame, at = self._latest, self._latest_at
            if frame is not None and (time.monotonic() - at) * 1000 <= self.max_gap_ms:
                out = last_fresh = fit_to_canvas(frame, self.width, self.height)
                hold = None
            else:
                # No fresh safe frame: fail closed with a fully blurred hold frame.
                if hold is None:
                    hold = blur_full(last_fresh)
                out = hold
                self.hold_frames += 1
            try:
                self._proc.stdin.write(out.tobytes())
                self.frames_sent += 1
                if self.state == "starting" and self.frames_sent > self.fps:
                    self.state = "live"
            except (BrokenPipeError, OSError, ValueError):
                code = self._proc.poll() if self._proc else None
                self._set_error(f"ffmpeg stopped (exit code {code}); see log")
                self._running = False
                break
            next_t += interval
            time.sleep(max(0.0, next_t - time.monotonic()))

    def _read_ffmpeg_output(self):
        proc = self._proc
        for raw in iter(proc.stderr.readline, b""):
            line = self.config.redact(raw.decode(errors="replace").strip())
            if line:
                self._log.append(line)

    def _set_error(self, msg):
        self.state, self.error = "error", self.config.redact(msg)
