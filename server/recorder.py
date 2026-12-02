"""Saves the stream to video files for editors (blurred + original). Owner: Aryan.

In plain words: when the streamer turns recording ON (it is off by default), every frame that
goes through the pipeline is written to two MP4 files:
    blurred.mp4   what viewers saw (the fail-closed gate's output)
    original.mp4  the camera, unblurred, so an editor can re-cut or re-blur later
Each recording session gets its own folder, named by date and time, in ~/.glassguard/recordings
(outside the repo, so a video can never be committed by accident). Folders older than 14 days
are deleted automatically.

Privacy: the product doc says nothing is saved unless the streamer turns on recording. The
original file is raw video, so it stays on this computer, can only be downloaded from this
computer (see server/app.py), and is deleted after 14 days. CLAUDE.md's "never store raw
frames" rule needs the team's OK for this opt-in exception.

Needs ffmpeg (brew install ffmpeg). Files are H.264 MP4, which YouTube and editors accept.
"""

import os
import queue
import shutil
import subprocess
import threading
import time
from datetime import datetime
from pathlib import Path

import cv2
import numpy as np

RECORDINGS_DIR = Path(os.getenv("GLASSGUARD_RECORDINGS", Path.home() / ".glassguard" / "recordings"))
KEEP_DAYS = 14
FOLDER_FORMAT = "%Y-%m-%d_%H-%M-%S"


class _VideoFile:
    """One MP4 file at a steady 30 frames per second, written by ffmpeg through a pipe.

    Camera frames don't arrive at an exact rate, so each frame is placed by the time it
    arrived: if frames come slower than 30 fps the last picture is repeated, if faster some
    are skipped. That way the video always plays at real speed (what editors need).
    Frames go through a queue and a writer thread, so a slow disk never slows the live stream.
    """

    FPS = 30

    def __init__(self, path, width, height):
        self.path, self.size = path, (width, height)
        self.skipped = 0
        self._start = None
        self._written = 0          # output frames so far
        self._last = None          # last frame, repeated to fill gaps
        self._queue = queue.Queue(maxsize=60)
        self._proc = subprocess.Popen(
            ["ffmpeg", "-hide_banner", "-loglevel", "error", "-y",
             "-f", "rawvideo", "-pix_fmt", "bgr24", "-s", f"{width}x{height}", "-r", str(self.FPS), "-i", "pipe:0",
             "-c:v", "libx264", "-preset", "veryfast", "-crf", "20", "-pix_fmt", "yuv420p",
             "-movflags", "+faststart", str(path)],
            stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self._thread = threading.Thread(target=self._write_loop, daemon=True)
        self._thread.start()

    def write(self, frame, at):
        """Add a frame that arrived at time `at` (time.monotonic())."""
        if frame.shape[1::-1] != self.size:   # keep every frame the size the file started with
            frame = cv2.resize(frame, self.size, interpolation=cv2.INTER_AREA)
        frame = np.ascontiguousarray(frame).tobytes()
        if self._start is None:
            self._start = at
        due = int((at - self._start) * self.FPS) + 1   # output frames that should exist by now
        if due <= self._written:
            return                                      # arrived faster than 30 fps: skip
        if self._last is not None and due - self._written > 1:
            self._put(self._last, due - self._written - 1)   # repeat the previous picture over the gap
        self._put(frame, 1)
        self._written = due
        self._last = frame

    def _put(self, data, copies):
        try:
            self._queue.put_nowait((data, copies))
        except queue.Full:
            self.skipped += copies

    def _write_loop(self):
        while True:
            item = self._queue.get()
            if item is None:
                break
            data, copies = item
            try:
                for _ in range(copies):
                    self._proc.stdin.write(data)
            except (BrokenPipeError, OSError):
                break

    def close(self):
        self._queue.put(None)
        self._thread.join(timeout=10)
        try:
            self._proc.stdin.close()
        except OSError:
            pass
        try:
            self._proc.wait(timeout=30)   # ffmpeg finishes the file (writes the index) here
        except subprocess.TimeoutExpired:
            self._proc.kill()


class Recorder:
    """Records the blurred and original video while `enabled` is on."""

    def __init__(self, folder=RECORDINGS_DIR):
        self.folder = Path(folder)
        self._lock = threading.Lock()
        self._files = {}          # "blurred" / "original" -> _VideoFile
        self.session = None       # folder of the current recording, or None
        self.started_at = None

    @property
    def enabled(self):
        return self.session is not None

    def start(self):
        with self._lock:
            if self.session is not None:
                return
            if not shutil.which("ffmpeg"):
                raise RuntimeError("ffmpeg is not installed (brew install ffmpeg)")
            self.folder.mkdir(parents=True, exist_ok=True)
            self.session = self.folder / datetime.now().strftime(FOLDER_FORMAT)
            self.session.mkdir(exist_ok=True)
            self.started_at = time.time()

    def stop(self):
        with self._lock:
            files, self._files = self._files, {}
            self.session, self.started_at = None, None
        for f in files.values():   # outside the lock: finishing a file can take a moment
            f.close()

    def write(self, blurred, original=None):
        """Add one frame. `original` may be None (e.g. a hold frame when the camera is gone)."""
        now = time.monotonic()
        with self._lock:
            if self.session is None:
                return
            for name, frame in (("blurred", blurred), ("original", original)):
                if frame is None:
                    continue
                if name not in self._files:
                    h, w = frame.shape[:2]
                    self._files[name] = _VideoFile(self.session / f"{name}.mp4", w - w % 2, h - h % 2)
                self._files[name].write(frame, now)

    def status(self):
        return {"enabled": self.enabled,
                "seconds": round(time.time() - self.started_at) if self.started_at else 0,
                "keep_days": KEEP_DAYS}


def list_recordings(folder=RECORDINGS_DIR):
    """Every saved session, newest first, with file sizes and days until it is deleted."""
    folder = Path(folder)
    out = []
    if not folder.exists():
        return out
    for d in sorted(folder.iterdir(), reverse=True):
        started = _started(d)
        if started is None:
            continue
        files = {name: (d / f"{name}.mp4").stat().st_size
                 for name in ("blurred", "original") if (d / f"{name}.mp4").exists()}
        age_days = (datetime.now() - started).total_seconds() / 86400
        out.append({"id": d.name, "started": started.isoformat(timespec="seconds"),
                    "files": files, "days_left": max(0, round(KEEP_DAYS - age_days, 1))})
    return out


def delete_old(folder=RECORDINGS_DIR, keep_days=KEEP_DAYS, now=None):
    """Delete recording folders older than `keep_days`. Returns how many were deleted."""
    folder = Path(folder)
    if not folder.exists():
        return 0
    now = now or datetime.now()
    deleted = 0
    for d in folder.iterdir():
        started = _started(d)
        if started is not None and (now - started).total_seconds() > keep_days * 86400:
            shutil.rmtree(d, ignore_errors=True)
            deleted += 1
    return deleted


def recording_path(recording_id, kind, folder=RECORDINGS_DIR):
    """Path of one file, or None. Only accepts real recording folders (no ../ tricks)."""
    if kind not in ("blurred", "original"):
        return None
    d = Path(folder) / recording_id
    if _started(d) is None or d.parent != Path(folder):
        return None
    path = d / f"{kind}.mp4"
    return path if path.exists() else None


def delete_recording(recording_id, folder=RECORDINGS_DIR):
    """Delete one recording folder. Returns False if there's no such recording."""
    d = Path(folder) / recording_id
    if _started(d) is None or d.parent != Path(folder):
        return False
    shutil.rmtree(d, ignore_errors=True)
    return True


def _started(d):
    """A folder's start time from its name (2026-12-02_14-03-11), or None if it isn't one of ours."""
    if not d.is_dir():
        return None
    try:
        return datetime.strptime(d.name, FOLDER_FORMAT)
    except ValueError:
        return None
