"""Checks that the pipeline and its fail-closed gate behave.

Owner: Streaming and glasses lead (Aryan).

In plain words: each test feeds the pipeline a fake frame and a fake detector
(a broken one, a slow one, a normal one) and checks what comes out. The key
check everywhere: the output is never the raw frame unless nothing needed hiding.

Run from the repo root:   python -m pipeline.test_pipeline
(also works with pytest if you have it: pytest pipeline/test_pipeline.py)
"""

import time

import numpy as np

from pipeline.blur import blur_boxes, blur_full
from pipeline.pipeline import Pipeline, fixed_box_detect
from pipeline.publish import StreamConfig, fit_to_canvas


def _noisy_frame(h=480, w=640, seed=0):
    # Random noise: any blur changes it a lot, so "was it blurred?" is easy to test.
    return np.random.default_rng(seed).integers(0, 256, (h, w, 3), dtype=np.uint8)


def _changed(a, b):
    return np.mean(np.abs(a.astype(int) - b.astype(int))) > 20


def test_box_is_blurred_and_rest_is_untouched():
    frame = _noisy_frame()
    p = Pipeline(detectors={"demo_box": [fixed_box_detect]})
    r = p.process(frame)
    assert r.status == "ok"
    x1, y1, x2, y2 = (int(v) for v in r.boxes[0][:4])
    assert _changed(frame[y1:y2, x1:x2], r.frame[y1:y2, x1:x2])        # inside: blurred
    assert np.array_equal(frame[:10, :10], r.frame[:10, :10])          # far corner: untouched
    assert np.array_equal(frame, _noisy_frame())                       # input not modified


def test_crashing_detector_fails_closed():
    def broken(frame):
        raise RuntimeError("model fell over")
    r = Pipeline(detectors={"x": [broken]}).process(_noisy_frame())
    assert r.status == "error" and "model fell over" in r.reason
    assert _changed(_noisy_frame(), r.frame)


def test_garbage_boxes_fail_closed():
    for bad in (None, [(1, 2, 3)], [(0, 0, float("nan"), 5, "face")], [("a", 0, 1, 1, "face")]):
        r = Pipeline(detectors={"x": [lambda f, bad=bad: bad]}).process(_noisy_frame())
        assert r.status == "error", bad
        assert _changed(_noisy_frame(), r.frame)


def test_slow_detector_fails_closed():
    def slow(frame):
        time.sleep(0.15)
        return []
    r = Pipeline(detectors={"x": [slow]}, frame_budget_ms=50).process(_noisy_frame())
    assert r.status == "late"
    assert _changed(_noisy_frame(), r.frame)


def test_invalid_and_missing_frames_give_a_hold_frame():
    p = Pipeline(detectors={})
    for bad in (None, np.zeros((10, 10), np.uint8), np.zeros((0, 0, 3), np.uint8)):
        r = p.process(bad)
        assert r.status == "invalid" and r.frame.ndim == 3
    assert p.missing_frame().status == "missing"
    assert p.stats.snapshot()["fail_closed_total"] == 4


def test_detector_cannot_modify_the_frame():
    def scribbler(frame):
        frame[:] = 0
        return []
    frame = _noisy_frame()
    r = Pipeline(detectors={"x": [scribbler]}).process(frame)
    assert r.status == "ok" and np.array_equal(r.frame, frame)


def test_toggles_switch_categories_off():
    p = Pipeline(detectors={"demo_box": [fixed_box_detect]})
    p.update_settings(enabled={"demo_box": False})
    assert p.process(_noisy_frame()).boxes == []


def test_blur_handles_boxes_outside_the_frame():
    frame = _noisy_frame()
    out = blur_boxes(frame, [(-50, -50, 30, 30, "face"), (600, 400, 900, 900, "plate"), (5, 5, 5, 5, "empty")])
    assert out.shape == frame.shape
    assert blur_full(frame).shape == frame.shape


def test_stream_key_never_shows():
    cfg = StreamConfig("twitch", "rtmp://live.twitch.tv/app", "live_secret_123")
    assert "live_secret_123" not in repr(cfg) and "live_secret_123" not in str(cfg)
    assert "live_secret_123" not in str(cfg.public_info())
    assert cfg.redact("pushing to rtmp://x/app/live_secret_123") == "pushing to rtmp://x/app/****"
    assert cfg.target(twitch_bandwidth_test=True).endswith("?bandwidthtest=true")


def test_portrait_frames_are_pillarboxed():
    out = fit_to_canvas(np.full((1280, 720, 3), 255, np.uint8), 1280, 720)
    assert out.shape == (720, 1280, 3)
    assert out[:, :100].max() == 0 and out[:, 640].min() == 255   # black bars, picture in the middle


if __name__ == "__main__":
    tests = [(n, f) for n, f in sorted(globals().items()) if n.startswith("test_")]
    for name, fn in tests:
        fn()
        print(f"ok  {name}")
    print(f"\nall {len(tests)} tests passed")
