"""Detect text regions for the blur pipeline using PP-OCRv3."""

from pathlib import Path
from threading import Lock

import cv2

_MODEL_PATH = (
    Path(__file__).resolve().parents[1] / "models" / "text_detection_en_ppocrv3_2023may.onnx"
)
_model = None
_model_lock = Lock()


def _load_model():
    if not _MODEL_PATH.is_file():
        raise FileNotFoundError(f"Text detector weights missing: {_MODEL_PATH.name}. See README.md.")

    model = cv2.dnn_TextDetectionModel_DB(str(_MODEL_PATH))
    model.setBinaryThreshold(0.3)
    model.setPolygonThreshold(0.5)
    model.setMaxCandidates(200)
    model.setUnclipRatio(2.0)
    # Match OpenCV Zoo's preprocessing for these weights.
    model.setInputSize((736, 736))
    model.setInputMean((123.675, 116.28, 103.53))
    model.setInputScale(tuple(1 / (255 * std) for std in (0.229, 0.224, 0.225)))
    return model


def detect(frame):
    """Return text boxes as (x1, y1, x2, y2, label) in frame coordinates."""
    global _model
    with _model_lock:
        if _model is None:
            _model = _load_model()
        polygons, _ = _model.detect(frame)

    height, width = frame.shape[:2]
    boxes = []
    for polygon in polygons:
        x, y, box_width, box_height = cv2.boundingRect(polygon)
        x1, y1 = max(0, x), max(0, y)
        x2, y2 = min(width, x + box_width), min(height, y + box_height)
        if x1 < x2 and y1 < y2:
            boxes.append((x1, y1, x2, y2, "text"))
    return boxes
