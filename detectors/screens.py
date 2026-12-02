"""Locate TVs, laptops, and phones with pretrained YOLOv8."""

from pathlib import Path

from detectors.yolo import YoloDetector

_model_path = Path(__file__).resolve().parents[1] / "models" / "screen_yolov8n.onnx"
_detector = YoloDetector(_model_path, class_count=80, class_ids=(62, 63, 67), label="screen")


def detect(frame):
    """Return screen boxes for the blur pipeline."""
    return _detector.detect(frame)
