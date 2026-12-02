"""Runs every detector on a frame, blurs the returned boxes, and applies the fail-closed gate
(a late, missing or failed frame becomes a fully blurred frame).

Owner: Streaming and glasses lead (Aryan).

In plain words:
  frame in  ->  ask every detector "what should be hidden?"  ->  blur those boxes
            ->  the GATE checks nothing went wrong  ->  safe frame out

The gate is the most important part. Its one promise: whatever Pipeline.process()
returns is safe to broadcast. If a detector crashes, returns garbage, or takes
too long, or the frame is missing or broken, the gate returns a FULLY blurred
frame instead. It never hands back the raw frame.

How teammates plug in: each file in detectors/ has detect(frame) that returns
[(x1, y1, x2, y2, label), ...]. To add one, add a line to DETECTORS below.
"""

import threading
import time
from collections import Counter, deque
from dataclasses import dataclass, field

import numpy as np

from detectors import faces, plates, red_team, screens, text_plates
from pipeline.blur import DEFAULT_STRENGTH, blur_boxes, blur_full, placeholder_frame


def fixed_box_detect(frame):
    """Demo "detector" for the first task: always returns one box in the middle of the frame.

    It follows the same detect(frame) rule as the real detectors, so it proves the
    whole path (detector -> blur -> gate -> preview/stream) works before any model exists.
    """
    h, w = frame.shape[:2]
    return [(int(w * 0.3), int(h * 0.3), int(w * 0.7), int(h * 0.7), "demo_box")]


# Category name -> the detect(frame) functions in that category.
# The dashboard's toggles switch whole categories on and off.
# The participant classifier (detectors/participants.py) is not listed: when it is
# ready (Nov 29) it will decide which FACE boxes belong to guests and can be unblurred,
# so it filters the faces category rather than adding boxes of its own.
DETECTORS = {
    "faces": [faces.detect],
    "text_plates": [text_plates.detect, plates.detect, screens.detect],
    "location": [red_team.detect],
    "demo_box": [fixed_box_detect],
}

# The fixed box is a demo aid, so it starts switched off in the live server.
# Everything that protects privacy starts switched on.
DEFAULT_ENABLED = {"faces": True, "text_plates": True, "location": True, "demo_box": False}

# Frames slower than this (from arrival to blurred output) are treated as late
# and fully blurred. Change it with Pipeline(frame_budget_ms=...).
DEFAULT_FRAME_BUDGET_MS = 500


@dataclass
class GateResult:
    """What the pipeline hands back for every frame."""

    frame: np.ndarray            # ALWAYS safe to broadcast
    status: str                  # "ok", or why it was fully blurred: "late", "error", "invalid", "missing"
    boxes: list = field(default_factory=list)
    latency_ms: float = 0.0      # arrival -> safe frame ready
    reason: str = ""             # human-readable detail when status != "ok"

    @property
    def fail_closed(self):
        return self.status != "ok"


class Stats:
    """Live numbers for the dashboard: frames per second, latency, fail-closed count."""

    def __init__(self, window=300):
        self._lock = threading.Lock()
        self._latencies = deque(maxlen=window)
        self._times = deque(maxlen=window)
        self.frames = 0
        self.fail_closed = Counter()

    def record(self, result):
        with self._lock:
            self.frames += 1
            self._latencies.append(result.latency_ms)
            self._times.append(time.monotonic())
            if result.fail_closed:
                self.fail_closed[result.status] += 1

    def snapshot(self):
        with self._lock:
            lat = np.array(self._latencies) if self._latencies else None
            # Frames per second = how many frames finished in the last 2 seconds, divided by 2.
            now = time.monotonic()
            fps = sum(1 for t in self._times if now - t <= 2.0) / 2.0
            return {
                "frames": self.frames,
                "fps": round(fps, 1),
                "latency_p50_ms": round(float(np.percentile(lat, 50)), 1) if lat is not None else None,
                "latency_p95_ms": round(float(np.percentile(lat, 95)), 1) if lat is not None else None,
                "fail_closed_total": sum(self.fail_closed.values()),
                "fail_closed_by_reason": dict(self.fail_closed),
            }


class Pipeline:
    def __init__(self, detectors=None, enabled=None, blur_strength=DEFAULT_STRENGTH,
                 frame_budget_ms=DEFAULT_FRAME_BUDGET_MS):
        self.detectors = detectors if detectors is not None else DETECTORS
        if enabled is None:  # the built-in list has defaults; a custom list starts all on
            enabled = DEFAULT_ENABLED if detectors is None else {}
        self.enabled = dict(enabled)
        for name in self.detectors:
            self.enabled.setdefault(name, True)
        self.blur_strength = blur_strength
        self.frame_budget_ms = frame_budget_ms
        self.stats = Stats()
        self._settings_lock = threading.Lock()
        self._last_safe = None  # last frame we put out; only ever a blurred one

    # ---- settings (called by the dashboard, from another thread) ----

    def update_settings(self, enabled=None, blur_strength=None):
        with self._settings_lock:
            if enabled:
                for name, on in enabled.items():
                    if name in self.detectors:
                        self.enabled[name] = bool(on)
            if blur_strength is not None:
                self.blur_strength = int(blur_strength)

    def settings(self):
        with self._settings_lock:
            return {"enabled": dict(self.enabled), "blur_strength": self.blur_strength,
                    "frame_budget_ms": self.frame_budget_ms}

    # ---- the main entry point ----

    def process(self, frame, arrived_at=None):
        """Run the detectors, blur, and apply the gate. Returns a GateResult whose
        .frame is always safe to broadcast, whatever happens inside."""
        arrived_at = time.monotonic() if arrived_at is None else arrived_at
        try:
            result = self._process_unsafe(frame, arrived_at)
        except Exception as exc:  # anything unexpected: fail closed
            result = self._fail_closed(frame, arrived_at, "error", f"{type(exc).__name__}: {exc}")
        self.stats.record(result)
        self._last_safe = result.frame
        return result

    def missing_frame(self):
        """Called when no new frame arrived in time. Returns a fully blurred hold frame."""
        result = self._fail_closed(self._last_safe, time.monotonic(), "missing", "no new frame")
        self.stats.record(result)
        return result

    # ---- internals ----

    def _process_unsafe(self, frame, arrived_at):
        if not _is_valid_frame(frame):
            return self._fail_closed(None, arrived_at, "invalid", "frame is missing or not an HxWx3 image")

        settings = self.settings()
        h, w = frame.shape[:2]
        boxes = []
        for name, funcs in self.detectors.items():
            if not settings["enabled"].get(name):
                continue
            for detect in funcs:
                # A detector gets a copy, so a buggy one cannot scribble on the frame we blur.
                found = detect(frame.copy())
                boxes.extend(_check_boxes(found, w, h, detect))

        # Late? Then the boxes may no longer line up with where things are. Fail closed.
        elapsed_ms = (time.monotonic() - arrived_at) * 1000
        if elapsed_ms > self.frame_budget_ms:
            return self._fail_closed(frame, arrived_at, "late",
                                     f"took {elapsed_ms:.0f} ms (budget {self.frame_budget_ms} ms)")

        safe = blur_boxes(frame, boxes, strength=settings["blur_strength"])
        return GateResult(frame=safe, status="ok", boxes=boxes,
                          latency_ms=(time.monotonic() - arrived_at) * 1000)

    def _fail_closed(self, frame, arrived_at, status, reason):
        try:
            safe = blur_full(frame) if _is_valid_frame(frame) else placeholder_frame()
        except Exception:
            safe = placeholder_frame()
        return GateResult(frame=safe, status=status, latency_ms=(time.monotonic() - arrived_at) * 1000,
                          reason=reason)


def _is_valid_frame(frame):
    return (isinstance(frame, np.ndarray) and frame.ndim == 3 and frame.shape[2] == 3
            and frame.shape[0] > 0 and frame.shape[1] > 0 and frame.dtype == np.uint8)


def _check_boxes(found, width, height, detect):
    """Make sure a detector returned a list of (x1, y1, x2, y2, label, ...) with numbers.
    Anything else raises, which makes the gate fail closed for that frame."""
    name = getattr(detect, "__module__", "?") + "." + getattr(detect, "__name__", "?")
    if found is None:
        raise ValueError(f"{name} returned None instead of a list")
    checked = []
    for box in found:
        if len(box) < 5:
            raise ValueError(f"{name} returned a box without a label: {box!r}")
        coords = [float(v) for v in box[:4]]
        if not all(np.isfinite(coords)):
            raise ValueError(f"{name} returned a box with NaN/inf: {box!r}")
        checked.append((*coords, str(box[4]), *box[5:]))
    return checked
