"""Scores the participant classifier (XGBoost, if models/participants_xgb.json exists) against its baseline,
one prediction per face track.

Baseline: "the largest face is the guest". In every frame, the face with the biggest box is marked largest.
A track is predicted guest if it is the largest face in at least half of its frames.

Metrics (guest = positive class):
  precision, recall, F1   for the guest class
  leak rate               bystander tracks predicted guest / all bystander tracks
                          (a stranger's face would stay unblurred: the privacy failure we care about most)
  over-blur rate          guest tracks predicted bystander / all guest tracks
                          (the guest gets blurred by mistake: annoying, but safe)

Run from the repo root:  python -m eval.run_eval --split val
Use val while building. Score test and real_test once, at the end.

Owner: Data and evaluation lead.
"""

import argparse

import pandas as pd

from detectors import participants
from eval.load_tracks import load_split


def largest_face_baseline(rows):
    """Return a Series: track_id -> True if the baseline calls the track a guest."""
    area = (rows["x2"] - rows["x1"]) * (rows["y2"] - rows["y1"])
    is_largest = area == area.groupby(rows["frame"]).transform("max")
    share_largest = is_largest.groupby(rows["track_id"]).mean()
    return share_largest >= 0.5


def track_labels(rows):
    """Return a Series: track_id -> True if the track is labeled guest."""
    return rows.groupby("track_id")["label"].first() == "guest"


def score(is_guest, predicted_guest):
    """Compare true and predicted guest flags (two Series indexed by track_id)."""
    predicted_guest = predicted_guest.reindex(is_guest.index)
    tp = int((predicted_guest & is_guest).sum())
    fp = int((predicted_guest & ~is_guest).sum())
    fn = int((~predicted_guest & is_guest).sum())
    tn = int((~predicted_guest & ~is_guest).sum())
    precision = tp / (tp + fp) if tp + fp else 0.0
    recall = tp / (tp + fn) if tp + fn else 0.0
    f1 = 2 * precision * recall / (precision + recall) if precision + recall else 0.0
    return {
        "tracks": len(is_guest), "guests": tp + fn, "bystanders": fp + tn,
        "precision": precision, "recall": recall, "f1": f1,
        "leak_rate": fp / (fp + tn) if fp + tn else 0.0,
        "over_blur_rate": fn / (tp + fn) if tp + fn else 0.0,
        "tp": tp, "fp": fp, "fn": fn, "tn": tn,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--split", default="val", choices=["train", "val", "test", "real_test"])
    args = parser.parse_args()

    rows = load_split(args.split)
    is_guest = track_labels(rows)
    result = score(is_guest, largest_face_baseline(rows))

    print(f"Split {args.split}: {rows['video_id'].nunique()} videos, {result['tracks']:,} tracks "
          f"({result['guests']:,} guests, {result['bystanders']:,} bystanders)")
    report("Baseline: largest face = guest", result)

    try:
        model, threshold = participants.load_model()
    except FileNotFoundError as missing:
        print(f"\nXGBoost: skipped ({missing})")
        return
    p_guest = participants.guest_probability(model, rows)
    print()
    report(f"XGBoost participant classifier (threshold {threshold:.2f})", score(is_guest, p_guest >= threshold))


def report(title, result):
    print(title)
    print(f"  precision {result['precision']:.3f}  recall {result['recall']:.3f}  F1 {result['f1']:.3f}")
    print(f"  leak rate {result['leak_rate']:.1%}  over-blur rate {result['over_blur_rate']:.1%}")
    print(f"  confusion: TP {result['tp']}  FP {result['fp']}  FN {result['fn']}  TN {result['tn']}")


if __name__ == "__main__":
    main()
