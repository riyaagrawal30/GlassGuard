"""Locate license plates with the single-class YOLOv8 ONNX baseline."""

from math import ceil, floor
from pathlib import Path
from threading import Lock

import cv2
import numpy as np

_MODEL_PATH = Path(__file__).resolve().parents[1] / "models" / "license_plate_yolov8.onnx"
_INPUT_SIZE = 640
_SCORE_THRESHOLD = 0.25
_NMS_THRESHOLD = 0.45
_model = None
_model_lock = Lock()


def detect(frame):
    """Return whole-plate boxes in the original frame's pixel coordinates."""
    global _model
    if _model is None and not _MODEL_PATH.is_file():
        return []

    height, width = frame.shape[:2]
    scale = _INPUT_SIZE / max(width, height)
    resized_width = max(1, round(width * scale))
    resized_height = max(1, round(height * scale))
    left = (_INPUT_SIZE - resized_width) // 2
    top = (_INPUT_SIZE - resized_height) // 2

    # Pad the resized frame to a square so the plate keeps its aspect ratio.
    canvas = np.full((_INPUT_SIZE, _INPUT_SIZE, 3), 114, dtype=np.uint8)
    canvas[top:top + resized_height, left:left + resized_width] = cv2.resize(
        frame, (resized_width, resized_height)
    )
    blob = cv2.dnn.blobFromImage(canvas, scalefactor=1 / 255, swapRB=True)
    with _model_lock:
        if _model is None:
            _model = cv2.dnn.readNetFromONNX(str(_MODEL_PATH))
        _model.setInput(blob)
        predictions = _model.forward()

    if predictions.ndim != 3 or predictions.shape[:2] != (1, 5):
        raise ValueError(f"Unexpected YOLOv8 plate output shape: {predictions.shape}")
    if not np.isfinite(predictions).all():
        raise ValueError("YOLOv8 plate output contains non-finite values")

    candidates = []
    scores = []
    scale_x, scale_y = resized_width / width, resized_height / height
    for cx, cy, box_width, box_height, score in predictions[0].T:
        if score < _SCORE_THRESHOLD:
            continue
        # Undo the padding and resize, rounding outward to cover the plate edges.
        x1 = max(0, floor((cx - box_width / 2 - left) / scale_x))
        y1 = max(0, floor((cy - box_height / 2 - top) / scale_y))
        x2 = min(width, ceil((cx + box_width / 2 - left) / scale_x))
        y2 = min(height, ceil((cy + box_height / 2 - top) / scale_y))
        if x1 < x2 and y1 < y2:
            candidates.append((x1, y1, x2 - x1, y2 - y1))
            scores.append(float(score))

    # Keep the strongest prediction when several boxes cover the same plate.
    kept = cv2.dnn.NMSBoxes(candidates, scores, _SCORE_THRESHOLD, _NMS_THRESHOLD)
    boxes = []
    for index in np.asarray(kept).flatten():
        x, y, box_width, box_height = candidates[index]
        boxes.append((x, y, x + box_width, y + box_height, "plate"))
    return boxes
