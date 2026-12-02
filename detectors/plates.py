"""Locate license plates with pretrained YOLOv8."""

from pathlib import Path

from detectors.yolo import YoloDetector

_model_path = Path(__file__).resolve().parents[1] / "models" / "license_plate_yolov8.onnx"
_detector = YoloDetector(_model_path, class_count=1, class_ids=(0,), label="plate")


def detect(frame):
    """Return plate boxes for the blur pipeline."""
    return _detector.detect(frame)
