"""Builds video-level train/val/test splits into data/splits/splits.csv.
Whole videos are held out together; no random frame splits.

Why: AVA has about 25 rows per second per face, and neighbouring frames are almost identical.
If one frame of a video were in train and the next in test, the model would have seen the answer.

Splits:
  train      AVA "train" folder, all but N_VAL videos   -> fit the participant classifier
  val        AVA "train" folder, N_VAL videos (seeded)   -> choose features, settings and threshold
  test       AVA "val" folder (33 videos)                -> score once at the end
  real_test  Pexels street clips in data/test_clips/     -> score once at the end (do the movie-trained model's results hold on street footage?)
Note: our "val" split is NOT the AVA folder called "val". AVA's val folder is our test set.

Run from the repo root:  python3 -m eval.make_splits

Owner: Data and evaluation lead.
"""

import csv
import random
from collections import Counter
from pathlib import Path

DATA = Path(__file__).resolve().parent.parent / "data"
OUT = DATA / "splits" / "splits.csv"
SEED = 42  # fixed, so everyone on the team gets the same split
N_VAL = 20


def list_ava_videos(folder):
    """Return the sorted video IDs of every CSV in data/ava_activespeaker/<folder>/.
    File names look like "-5KQ66BBWC4-activespeaker.csv". IDs can contain "-", so strip the suffix instead of splitting."""
    files = (DATA / "ava_activespeaker" / folder).glob("*-activespeaker.csv")
    return sorted(p.name.removesuffix("-activespeaker.csv") for p in files)


def list_test_clips():
    """Return the sorted names of the Pexels clips that have a labels file in data/test_clips/tracks/."""
    files = (DATA / "test_clips" / "tracks").glob("*_labels.csv")
    return sorted(p.name.removesuffix("_labels.csv") for p in files)


def make_splits():
    """Return a list of (source, video_id, split) rows."""
    train_folder = list_ava_videos("train")
    val_folder = list_ava_videos("val")
    clips = list_test_clips()
    if not train_folder or not val_folder:
        raise SystemExit("No AVA files found. See data/ava_activespeaker/README.md for how to download them.")

    rng = random.Random(SEED)
    val_videos = set(rng.sample(train_folder, N_VAL))

    rows = []
    for video in train_folder:
        rows.append(("ava", video, "val" if video in val_videos else "train"))
    for video in val_folder:
        rows.append(("ava", video, "test"))
    for clip in clips:
        rows.append(("pexels", clip, "real_test"))
    return rows


def check_no_leak(rows):
    """Stop if any video appears in two splits (for example, in both AVA folders)."""
    seen = {}
    for source, video, split in rows:
        key = (source, video)
        if key in seen:
            raise SystemExit(f"Leak: {source} video {video} is in both {seen[key]} and {split}")
        seen[key] = split


def main():
    rows = make_splits()
    check_no_leak(rows)
    OUT.parent.mkdir(parents=True, exist_ok=True)
    with open(OUT, "w", newline="") as f:
        writer = csv.writer(f)
        writer.writerow(["source", "video_id", "split"])
        writer.writerows(rows)
    counts = Counter(split for _, _, split in rows)
    print(f"Wrote {OUT.relative_to(DATA.parent)}: " + ", ".join(f"{s} {counts[s]}" for s in ["train", "val", "test", "real_test"]))


if __name__ == "__main__":
    main()
