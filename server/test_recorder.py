"""Checks for the recorder: 14-day clean-up, safe download paths, and real playable files.

Owner: Aryan.
Run from the repo root:   python -m server.test_recorder
(uses a temporary folder, never your real recordings)
"""

import json
import subprocess
import tempfile
import time
from datetime import datetime, timedelta
from pathlib import Path

from pipeline.preview import test_pattern as moving_picture
from server import recorder as rec


def _make(folder, when, files=("blurred", "original")):
    d = Path(folder) / when.strftime(rec.FOLDER_FORMAT)
    d.mkdir(parents=True)
    for name in files:
        (d / f"{name}.mp4").write_bytes(b"x")
    return d


def test_old_recordings_are_deleted_after_14_days():
    with tempfile.TemporaryDirectory() as tmp:
        now = datetime(2026, 12, 20, 12, 0, 0)
        old = _make(tmp, now - timedelta(days=15))
        recent = _make(tmp, now - timedelta(days=13))
        (Path(tmp) / "not-a-recording").mkdir()   # anything else is left alone
        assert rec.delete_old(tmp, now=now) == 1
        assert not old.exists() and recent.exists() and (Path(tmp) / "not-a-recording").exists()


def test_download_paths_cannot_escape_the_folder():
    with tempfile.TemporaryDirectory() as tmp:
        d = _make(tmp, datetime.now())
        assert rec.recording_path(d.name, "blurred", tmp) == d / "blurred.mp4"
        assert rec.recording_path(d.name, "secret", tmp) is None
        assert rec.recording_path("../" + d.name, "blurred", tmp) is None
        assert rec.recording_path("..", "blurred", tmp) is None
        assert rec.delete_recording("..", tmp) is False and Path(tmp).exists()


def test_recording_makes_two_playable_videos():
    with tempfile.TemporaryDirectory() as tmp:
        r = rec.Recorder(tmp)
        r.start()
        began = time.monotonic()
        while time.monotonic() - began < 2:
            frame = moving_picture(time.monotonic() - began)
            r.write(frame, frame)
            time.sleep(1 / 30)
        r.stop()
        [item] = rec.list_recordings(tmp)
        assert set(item["files"]) == {"blurred", "original"} and item["days_left"] == 14
        for kind in ("blurred", "original"):
            probe = subprocess.run(["ffprobe", "-v", "error", "-show_entries", "stream=codec_name,width,height:format=duration",
                                    "-of", "json", str(rec.recording_path(item["id"], kind, tmp))],
                                   capture_output=True, text=True, check=True)
            info = json.loads(probe.stdout)
            assert info["streams"][0]["codec_name"] == "h264", info
            assert 1.0 < float(info["format"]["duration"]) < 4.0, info


if __name__ == "__main__":
    tests = [(n, f) for n, f in sorted(globals().items()) if n.startswith("test_")]
    for name, fn in tests:
        fn()
        print(f"ok  {name}")
    print(f"\nall {len(tests)} tests passed")
