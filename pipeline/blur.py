"""Blurs the boxes returned by the detectors.

Owner: Streaming and glasses lead (Aryan).

In plain words: this file knows how to make part of an image unreadable.
- blur_boxes() hides each box a detector found (a face, a plate, a sign...).
- blur_full() hides the WHOLE frame. The fail-closed gate uses it whenever
  something goes wrong, so viewers see mush instead of a raw frame.

How a region is hidden: we shrink it down to a handful of big tiles (a mosaic),
blow it back up, then soften it with a Gaussian blur. A plain Gaussian blur on
its own can sometimes be partly undone; throwing away the detail with the
mosaic first cannot.
"""

import cv2
import numpy as np

# Strength runs from 1 (light) to 10 (heavy). It sets how many mosaic tiles fit
# across the short side of a box: strength 1 -> 20 tiles, strength 10 -> 2 tiles.
MIN_STRENGTH = 1
MAX_STRENGTH = 10
DEFAULT_STRENGTH = 6


def _tiles_for(strength):
    strength = int(np.clip(strength, MIN_STRENGTH, MAX_STRENGTH))
    return max(2, 22 - 2 * strength)


def _mosaic(region, tiles):
    """Turn an image region into a soft mosaic with `tiles` tiles across its short side."""
    h, w = region.shape[:2]
    if h == 0 or w == 0:
        return region
    scale = tiles / min(h, w)
    small_w = max(1, int(round(w * scale)))
    small_h = max(1, int(round(h * scale)))
    small = cv2.resize(region, (small_w, small_h), interpolation=cv2.INTER_AREA)
    blocky = cv2.resize(small, (w, h), interpolation=cv2.INTER_NEAREST)
    # Soften the tile edges. The kernel must be odd and grows with the region.
    k = max(3, (min(h, w) // tiles) | 1)
    return cv2.GaussianBlur(blocky, (k, k), 0)


def clamp_box(box, width, height):
    """Clip a box to the image. Returns (x1, y1, x2, y2) as ints, or None if nothing is left."""
    x1, y1, x2, y2 = (int(round(float(v))) for v in box[:4])
    x1, x2 = sorted((x1, x2))
    y1, y2 = sorted((y1, y2))
    x1, y1 = max(0, x1), max(0, y1)
    x2, y2 = min(width, x2), min(height, y2)
    if x2 <= x1 or y2 <= y1:
        return None
    return x1, y1, x2, y2


def blur_boxes(frame, boxes, strength=DEFAULT_STRENGTH, pad=0.08):
    """Return a copy of `frame` with every box blurred.

    boxes: list of (x1, y1, x2, y2, label, ...) from the detectors.
    pad:   grow each box by this fraction of its size, so the edge of a face
           or a plate is not left sharp when the detector's box is a bit tight.
    """
    out = frame.copy()
    h, w = out.shape[:2]
    tiles = _tiles_for(strength)
    for box in boxes:
        x1, y1, x2, y2 = (float(v) for v in box[:4])
        px, py = (x2 - x1) * pad, (y2 - y1) * pad
        clamped = clamp_box((x1 - px, y1 - py, x2 + px, y2 + py), w, h)
        if clamped is None:
            continue
        cx1, cy1, cx2, cy2 = clamped
        out[cy1:cy2, cx1:cx2] = _mosaic(out[cy1:cy2, cx1:cx2], tiles)
    return out


def blur_full(frame, label="PRIVACY HOLD"):
    """Hide the whole frame. Used by the fail-closed gate.

    Always uses a very coarse mosaic (it ignores the streamer's strength
    setting), then writes a small label so viewers know it is on purpose.
    """
    if frame is None or frame.ndim != 3 or frame.size == 0:
        return placeholder_frame(label=label)
    out = _mosaic(frame, tiles=6)
    out = cv2.GaussianBlur(out, (0, 0), sigmaX=max(8, min(out.shape[:2]) / 20))
    if label:
        _draw_label(out, label)
    return out


def placeholder_frame(width=1280, height=720, label="PRIVACY HOLD"):
    """A plain grey frame, for when there is no image at all to blur."""
    out = np.full((height, width, 3), 40, dtype=np.uint8)
    if label:
        _draw_label(out, label)
    return out


def _draw_label(img, text):
    h, w = img.shape[:2]
    scale = max(0.5, w / 1280)
    thickness = max(1, int(2 * scale))
    (tw, th), _ = cv2.getTextSize(text, cv2.FONT_HERSHEY_SIMPLEX, scale, thickness)
    x, y = (w - tw) // 2, (h + th) // 2
    cv2.rectangle(img, (x - 12, y - th - 12), (x + tw + 12, y + 12), (0, 0, 0), -1)
    cv2.putText(img, text, (x, y), cv2.FONT_HERSHEY_SIMPLEX, scale, (255, 255, 255), thickness, cv2.LINE_AA)
