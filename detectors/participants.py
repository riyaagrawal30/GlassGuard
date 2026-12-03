"""Guest vs. bystander classifier for tracked faces (XGBoost). Baseline to beat: the largest face is the guest.

Training and the live pipeline must compute features the same way, so both use track_features() below.
Features only use what a face tracker gives: boxes, track IDs and time. Nothing about speaking, identity or pixels.

  rows (one face per frame) --track_features()--> one row of numbers per track --XGBoost--> P(guest)

Train:     python -m training.participants.train
Evaluate:  python -m eval.run_eval --split val

Owner: Data and evaluation lead.
detect() is still a placeholder. How the pipeline calls this (filtering the faces category by track ID) is
still to be agreed with the streaming and faces leads.
"""

import json
from pathlib import Path

import numpy as np

MODEL_PATH = Path(__file__).resolve().parent.parent / "models" / "participants_xgb.json"
MAX_DURATION_S = 10.0  # AVA tracks are cut at about 10 s, so longer live tracks are capped to match training

FEATURES = [
    "area_mean",           # how big the face is (share of the frame)
    "area_max",
    "height_mean",         # face height, share of frame height
    "area_cv",             # how much the size changes (std / mean): walking towards or away
    "cx_mean", "cy_mean",  # where the face is
    "center_dist_mean",    # distance from the frame centre
    "cx_std", "cy_std",    # how much it moves around
    "speed_mean",          # frame-to-frame movement of the box centre, per second
    "duration_s",          # how long the track lasts (capped)
    "faces_in_frame_mean", # how crowded its frames are
    "alone_share",         # share of its frames where it is the only face
    "largest_share",       # share of its frames where it is the largest face (the baseline's signal)
    "area_ratio_mean",     # its size divided by the largest face in the same frame
    "area_rank_mean",      # 1 = largest in the frame, 2 = second largest, ...
]


def track_features(rows):
    """rows: one face per frame with video_id, t, x1, y1, x2, y2, track_id, frame.
    Returns a DataFrame indexed by track_id with the FEATURES columns."""
    r = rows[["t", "x1", "y1", "x2", "y2", "track_id", "frame"]].copy()
    r["h"] = r["y2"] - r["y1"]
    r["area"] = (r["x2"] - r["x1"]) * r["h"]
    r["cx"] = (r["x1"] + r["x2"]) / 2
    r["cy"] = (r["y1"] + r["y2"]) / 2
    r["center_dist"] = np.hypot(r["cx"] - 0.5, r["cy"] - 0.5)

    # Compare each face with the other faces in the same frame.
    in_frame = r.groupby("frame")["area"]
    r["faces_in_frame"] = in_frame.transform("size")
    r["area_ratio"] = r["area"] / in_frame.transform("max")
    r["is_largest"] = (r["area_ratio"] == 1.0).astype(float)
    r["is_alone"] = (r["faces_in_frame"] == 1).astype(float)
    r["area_rank"] = in_frame.rank(ascending=False, method="min")

    # Movement between consecutive frames of the same track.
    r = r.sort_values(["track_id", "t"])
    by_track = r.groupby("track_id")
    dt = by_track["t"].diff()
    step = np.hypot(by_track["cx"].diff(), by_track["cy"].diff())
    r["speed"] = (step / dt).where(dt > 0)

    f = by_track.agg(
        area_mean=("area", "mean"), area_max=("area", "max"), area_std=("area", "std"),
        height_mean=("h", "mean"),
        cx_mean=("cx", "mean"), cy_mean=("cy", "mean"), center_dist_mean=("center_dist", "mean"),
        cx_std=("cx", "std"), cy_std=("cy", "std"), speed_mean=("speed", "mean"),
        t_first=("t", "min"), t_last=("t", "max"),
        faces_in_frame_mean=("faces_in_frame", "mean"), alone_share=("is_alone", "mean"),
        largest_share=("is_largest", "mean"), area_ratio_mean=("area_ratio", "mean"),
        area_rank_mean=("area_rank", "mean"),
    )
    f["area_cv"] = f["area_std"] / f["area_mean"]
    f["duration_s"] = (f["t_last"] - f["t_first"]).clip(upper=MAX_DURATION_S)
    return f[FEATURES]


def load_model():
    """Return (XGBoost model, threshold) saved by training/participants/train.py."""
    from xgboost import XGBClassifier

    if not MODEL_PATH.exists():
        raise FileNotFoundError(f"{MODEL_PATH} not found. Train it with: python -m training.participants.train")
    model = XGBClassifier()
    model.load_model(MODEL_PATH)
    meta = json.loads(MODEL_PATH.with_suffix(".meta.json").read_text())
    if meta["features"] != FEATURES:
        raise ValueError("The saved model was trained on different features. Retrain it.")
    return model, meta["threshold"]


def guest_probability(model, rows):
    """Return a Series: track_id -> P(guest)."""
    import pandas as pd

    features = track_features(rows)
    return pd.Series(model.predict_proba(features)[:, 1], index=features.index)


def detect(frame):
    """frame is an OpenCV image (height x width x 3).
    Return a list of boxes to blur: (x1, y1, x2, y2, label), e.g. label 'bystander'."""
    return []
