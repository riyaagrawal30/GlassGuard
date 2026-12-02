"""Run fixed-size YOLOv8 ONNX exports and return blur boxes."""

from math import ceil, floor
from threading import Lock

import cv2
import numpy as np

_INPUT_SIZE = 640
_SCORE_THRESHOLD = 0.25
_NMS_THRESHOLD = 0.45


class YoloDetector:
    def __init__(self, model_path, class_count, class_ids, label):
        self._model_path = model_path
        self._class_count = class_count
        self._class_ids = class_ids
        self._label = label
        self._model = None
        self._lock = Lock()

    def detect(self, frame):
        """Return boxes in original frame coordinates when weights are installed."""
        if self._model is None and not self._model_path.is_file():
            return []

        height, width = frame.shape[:2]
        scale = _INPUT_SIZE / max(width, height)
        resized_width = max(1, round(width * scale))
        resized_height = max(1, round(height * scale))
        left = (_INPUT_SIZE - resized_width) // 2
        top = (_INPUT_SIZE - resized_height) // 2

        # Pad the resized frame to a square so objects keep their aspect ratios.
        canvas = np.full((_INPUT_SIZE, _INPUT_SIZE, 3), 114, dtype=np.uint8)
        canvas[top:top + resized_height, left:left + resized_width] = cv2.resize(
            frame, (resized_width, resized_height)
        )
        blob = cv2.dnn.blobFromImage(canvas, scalefactor=1 / 255, swapRB=True)
        with self._lock:
            if self._model is None:
                self._model = cv2.dnn.readNetFromONNX(str(self._model_path))
            self._model.setInput(blob)
            predictions = self._model.forward()

        if predictions.ndim != 3 or predictions.shape[:2] != (1, 4 + self._class_count):
            raise ValueError(f"Unexpected YOLOv8 output shape: {predictions.shape}")
        if not np.isfinite(predictions).all():
            raise ValueError("YOLOv8 output contains non-finite values")

        candidates = []
        scores = []
        scale_x, scale_y = resized_width / width, resized_height / height
        class_scores = predictions[0, 4:]
        class_ids = class_scores.argmax(axis=0)
        best_scores = class_scores.max(axis=0)
        eligible = (best_scores >= _SCORE_THRESHOLD) & np.isin(class_ids, self._class_ids)
        for (cx, cy, box_width, box_height), score in zip(
            predictions[0, :4, :].T[eligible], best_scores[eligible]
        ):
            # Undo the padding and resize, rounding outward to cover the object edges.
            x1 = max(0, floor((cx - box_width / 2 - left) / scale_x))
            y1 = max(0, floor((cy - box_height / 2 - top) / scale_y))
            x2 = min(width, ceil((cx + box_width / 2 - left) / scale_x))
            y2 = min(height, ceil((cy + box_height / 2 - top) / scale_y))
            if x1 < x2 and y1 < y2:
                candidates.append((x1, y1, x2 - x1, y2 - y1))
                scores.append(float(score))

        # Keep the strongest prediction when several boxes cover the same object.
        kept = cv2.dnn.NMSBoxes(candidates, scores, _SCORE_THRESHOLD, _NMS_THRESHOLD)
        boxes = []
        for index in np.asarray(kept).flatten():
            x, y, box_width, box_height = candidates[index]
            boxes.append((x, y, x + box_width, y + box_height, self._label))
        return boxes
