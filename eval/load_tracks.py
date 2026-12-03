"""Loads face tracks for one split into a single table, the same way for AVA and for the Pexels clips.

Every row is one face in one frame:
  video_id   AVA video ID or Pexels clip name
  t          seconds from the start of the video
  x1 y1 x2 y2  face box, 0-1 of the frame width / height
  track_id   unique across all videos
  label      "guest" or "bystander", one label per track (the same on every row of that track)

Labels (Louie, 12/2):
  AVA     a track that is SPEAKING_* in any frame is a guest, otherwise a bystander.
  Pexels  hand labels from data/test_clips/tracks/*_labels.csv; "not_person" tracks (faces on billboards) are dropped.
The raw per-frame speaking label is dropped after this, so no feature can use it.

Owner: Data and evaluation lead.
"""

import pandas as pd

from eval.make_splits import DATA, OUT as SPLITS_CSV

AVA_COLUMNS = ["video_id", "t", "x1", "y1", "x2", "y2", "speaking_label", "track_id"]
KEEP = ["video_id", "t", "x1", "y1", "x2", "y2", "track_id", "label"]


def videos_in_split(split):
    """Return {source: [video_id, ...]} for one split, read from data/splits/splits.csv."""
    if not SPLITS_CSV.exists():
        raise SystemExit("data/splits/splits.csv is missing. Run: python -m eval.make_splits")
    splits = pd.read_csv(SPLITS_CSV, keep_default_na=False)  # keep_default_na: an ID like "NaN" stays a string
    chosen = splits[splits["split"] == split]
    if chosen.empty:
        raise SystemExit(f"No videos in split {split!r}. Splits are: {sorted(splits['split'].unique())}")
    return chosen.groupby("source")["video_id"].apply(list).to_dict()


def load_ava(video_ids):
    frames = []
    for video in video_ids:
        # Our train and val come from AVA's "train" folder, our test from AVA's "val" folder.
        path = DATA / "ava_activespeaker" / "train" / f"{video}-activespeaker.csv"
        if not path.exists():
            path = DATA / "ava_activespeaker" / "val" / f"{video}-activespeaker.csv"
        frames.append(pd.read_csv(path, header=None, names=AVA_COLUMNS, dtype={"video_id": str}))
    rows = pd.concat(frames, ignore_index=True)
    speaks = rows["speaking_label"].str.startswith("SPEAKING")
    ever_speaks = speaks.groupby(rows["track_id"]).transform("max")
    rows["label"] = ever_speaks.map({True: "guest", False: "bystander"})
    return rows[KEEP]


def load_pexels(clips):
    frames = []
    folder = DATA / "test_clips" / "tracks"
    for clip in clips:
        rows = pd.read_csv(folder / f"{clip}_tracks.csv")
        labels = pd.read_csv(folder / f"{clip}_labels.csv")
        rows = rows.merge(labels[["track_id", "label"]], on="track_id", how="inner")
        rows = rows[rows["label"] != "not_person"]
        rows = rows.rename(columns={"clip": "video_id"})
        rows["track_id"] = clip + ":" + rows["track_id"].astype(str)  # make IDs unique across clips
        frames.append(rows)
    return pd.concat(frames, ignore_index=True)[KEEP]


def load_split(split):
    """Return every face row of one split ("train", "val", "test" or "real_test")."""
    loaders = {"ava": load_ava, "pexels": load_pexels}
    parts = [loaders[source](videos) for source, videos in videos_in_split(split).items()]
    rows = pd.concat(parts, ignore_index=True)
    # One frame = one video at one moment. AVA times have two decimals, Pexels times three.
    rows["frame"] = rows["video_id"] + "@" + rows["t"].round(3).astype(str)
    return rows
