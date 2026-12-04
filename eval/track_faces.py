"""Finds and tracks faces in the real_test clips, so each track can be labeled by hand (guest / bystander).
This is how data/test_clips/tracks/ was made. It is an offline labeling tool, not part of the live pipeline.

For each clip:
  1. YuNet (OpenCV's pretrained face detector) finds the faces in every frame.
  2. A simple tracker links the boxes into tracks: a box joins the track whose last box overlaps it most
     (IoU >= IOU_MATCH, seen in the last MAX_GAP frames). Otherwise it starts a new track.
  3. Tracks shorter than MIN_LEN frames are dropped as detector noise.

It writes, into the output folder:
  <clip>_tracks.csv        one row per face per frame: clip, frame, t, x1, y1, x2, y2 (0-1, like AVA), score, track_id
  <clip>_labels.csv        one row per track, with an empty `label` column to fill in by hand
  <clip>_tracks_sheet.jpg  one tile per track (#id and number of frames), to label from
  <clip>_overview.jpg      the frame with the most faces, boxes marked with track IDs

The pictures contain faces, so they stay in data/, which git ignores. Only use it on clips we are allowed to use
(the Pexels test clips, or our own consented recordings).
It won't overwrite a labels file that already has labels in it.

Needs the YuNet model in models/ (git ignores it too):
  curl -L -o models/face_detection_yunet_2023mar.onnx \\
    https://huggingface.co/opencv/face_detection_yunet/resolve/main/face_detection_yunet_2023mar.onnx

Run from the repo root:  python -m eval.track_faces data/test_clips/raw/*.mp4

Owner: Data and evaluation lead.
"""

import argparse
import csv
from collections import Counter, defaultdict
from pathlib import Path

import cv2
import numpy as np

ROOT = Path(__file__).resolve().parent.parent
MODEL = ROOT / "models" / "face_detection_yunet_2023mar.onnx"
OUT = ROOT / "data" / "test_clips" / "tracks"

MAXW = 1280       # frames are shrunk so the longer side is at most this many pixels (faster, same boxes in 0-1)
SCORE = 0.7       # YuNet confidence needed to count as a face
IOU_MATCH = 0.3   # how much a box must overlap a track's last box to join that track
MAX_GAP = 5       # a track can miss this many frames (e.g. a turned head) and still be continued
MIN_LEN = 8       # tracks with fewer frames are dropped
TILE = 160        # size of one tile on the contact sheet, in pixels


def iou(a, b):
    """Overlap of two boxes (x1, y1, x2, y2): intersection area / union area, from 0 to 1."""
    ix = max(0, min(a[2], b[2]) - max(a[0], b[0]))
    iy = max(0, min(a[3], b[3]) - max(a[1], b[1]))
    inter = ix * iy
    union = (a[2] - a[0]) * (a[3] - a[1]) + (b[2] - b[0]) * (b[3] - b[1]) - inter
    return inter / union if union > 0 else 0.0


def track_faces(clip, model):
    """Detect and track the faces in one clip.
    Returns (rows, (w, h), n_frames). rows: (clip, frame, t, x1, y1, x2, y2, score, track_id)."""
    name = clip.stem
    cap = cv2.VideoCapture(str(clip))
    fps = cap.get(cv2.CAP_PROP_FPS)
    W, H = int(cap.get(cv2.CAP_PROP_FRAME_WIDTH)), int(cap.get(cv2.CAP_PROP_FRAME_HEIGHT))
    scale = min(1.0, MAXW / max(W, H))
    w, h = int(W * scale), int(H * scale)
    detector = cv2.FaceDetectorYN.create(str(model), "", (w, h), SCORE, 0.3, 5000)

    rows = []
    active = {}  # track_id -> (last frame it was seen, its last box)
    next_id = 1
    fi = 0
    while True:
        ok, frame = cap.read()
        if not ok:
            break
        _, faces = detector.detect(cv2.resize(frame, (w, h)))
        # YuNet gives x, y, width, height in pixels (+ landmarks); turn them into 0-1 corners and keep the score.
        boxes = [] if faces is None else [
            (f[0] / w, f[1] / h, (f[0] + f[2]) / w, (f[1] + f[3]) / h, float(f[14])) for f in faces]

        def add_row(box, track_id):
            rows.append((name, fi, round(fi / fps, 3), *[round(x, 5) for x in box[:4]], round(box[4], 3), track_id))

        # Greedy matching: take the best-overlapping (box, track) pair first, and use each box and track once.
        pairs = sorted(((iou(b, active[t][1]), i, t) for i, b in enumerate(boxes) for t in active), reverse=True)
        used_boxes, used_tracks = set(), set()
        for overlap, i, t in pairs:
            if overlap < IOU_MATCH:
                break
            if i in used_boxes or t in used_tracks:
                continue
            used_boxes.add(i)
            used_tracks.add(t)
            active[t] = (fi, boxes[i])
            add_row(boxes[i], t)
        # Every box that matched nothing starts a new track.
        for i, box in enumerate(boxes):
            if i not in used_boxes:
                active[next_id] = (fi, box)
                add_row(box, next_id)
                next_id += 1
        # Forget tracks that haven't been seen for more than MAX_GAP frames.
        active = {t: v for t, v in active.items() if fi - v[0] <= MAX_GAP}
        fi += 1
    return rows, (w, h), fi


def read_frames(clip, wanted, size):
    """Second pass over the clip: keep (shrunk) only the frames the pictures need, so memory stays small."""
    cap = cv2.VideoCapture(str(clip))
    frames, k = {}, 0
    while True:
        ok, frame = cap.read()
        if not ok:
            break
        if k in wanted:
            frames[k] = cv2.resize(frame, size)
        k += 1
    return frames


def contact_sheet(rows, kept, frames, size, cols=6):
    """One tile per track: the face (with a margin) from the track's middle frame, labeled '#id <frames>f'."""
    w, h = size
    tiles = []
    for t in sorted(kept):
        track = [r for r in rows if r[-1] == t]
        r = track[len(track) // 2]
        x1, y1, x2, y2 = r[3] * w, r[4] * h, r[5] * w, r[6] * h
        m = 0.6 * (x2 - x1)
        crop = frames[r[1]][max(0, int(y1 - m)):int(y2 + m), max(0, int(x1 - m)):int(x2 + m)]
        crop = cv2.resize(crop, (TILE, TILE)) if crop.size else np.zeros((TILE, TILE, 3), np.uint8)
        cv2.rectangle(crop, (0, 0), (TILE - 1, 26), (0, 0, 0), -1)
        cv2.putText(crop, f"#{t} {len(track)}f", (4, 19), cv2.FONT_HERSHEY_SIMPLEX, 0.6, (255, 255, 255), 2)
        tiles.append(crop)
    n_rows = (len(tiles) + cols - 1) // cols
    sheet = np.full((n_rows * TILE, cols * TILE, 3), 255, np.uint8)
    for k, tile in enumerate(tiles):
        row, col = divmod(k, cols)
        sheet[row * TILE:(row + 1) * TILE, col * TILE:(col + 1) * TILE] = tile
    return sheet


def overview(rows, frames, size):
    """The frame with the most tracked faces, every box drawn and labeled with its track ID.
    Returns (image, frame number, number of faces in it)."""
    w, h = size
    by_frame = defaultdict(list)
    for r in rows:
        by_frame[r[1]].append(r)
    best = max(by_frame, key=lambda f: len(by_frame[f]))
    image = frames[best].copy()
    for r in by_frame[best]:
        p1, p2 = (int(r[3] * w), int(r[4] * h)), (int(r[5] * w), int(r[6] * h))
        cv2.rectangle(image, p1, p2, (0, 255, 0), 2)
        cv2.putText(image, f"#{r[-1]}", (p1[0], p1[1] - 6), cv2.FONT_HERSHEY_SIMPLEX, 0.8, (0, 255, 0), 2)
    return image, best, len(by_frame[best])


def write_csv(path, header, rows):
    with open(path, "w", newline="") as f:
        writer = csv.writer(f)
        writer.writerow(header)
        writer.writerows(rows)


def has_labels(path):
    """True if this labels file exists and at least one track already has a label (hand work we must not lose)."""
    if not path.exists():
        return False
    with open(path, newline="") as f:
        return any(row.get("label", "").strip() for row in csv.DictReader(f))


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("clips", nargs="+", type=Path, help="video files, e.g. data/test_clips/raw/*.mp4")
    parser.add_argument("--model", type=Path, default=MODEL, help="YuNet .onnx file")
    parser.add_argument("--out", type=Path, default=OUT, help="folder for the CSVs and pictures")
    args = parser.parse_args()

    if not args.model.exists():
        raise SystemExit(f"{args.model} not found. The top of this file says how to download it.")
    labeled = [c.stem for c in args.clips if has_labels(args.out / f"{c.stem}_labels.csv")]
    if labeled:
        raise SystemExit(f"Already labeled in {args.out}: {', '.join(labeled)}. "
                         "Use --out to write somewhere else, so the hand labels aren't overwritten.")
    args.out.mkdir(parents=True, exist_ok=True)

    for clip in args.clips:
        name = clip.stem
        rows, size, n_frames = track_faces(clip, args.model)
        frames_per_track = Counter(r[-1] for r in rows)
        kept = {t for t, n in frames_per_track.items() if n >= MIN_LEN}
        rows = [r for r in rows if r[-1] in kept]
        if not rows:
            print(f"{name}: {n_frames} frames, no tracks of at least {MIN_LEN} frames; nothing written")
            continue

        write_csv(args.out / f"{name}_tracks.csv",
                  ["clip", "frame", "t", "x1", "y1", "x2", "y2", "score", "track_id"], rows)
        frames = read_frames(clip, {r[1] for r in rows}, size)
        cv2.imwrite(str(args.out / f"{name}_tracks_sheet.jpg"), contact_sheet(rows, kept, frames, size))
        image, best, n_faces = overview(rows, frames, size)
        cv2.imwrite(str(args.out / f"{name}_overview.jpg"), image)
        write_csv(args.out / f"{name}_labels.csv", ["clip", "track_id", "n_frames", "label"],
                  [[name, t, frames_per_track[t], ""] for t in sorted(kept)])
        print(f"{name}: {size[0]}x{size[1]}, {n_frames} frames, {len(rows)} face rows, "
              f"{len(kept)} tracks kept (of {len(frames_per_track)}), max faces/frame {n_faces} at frame {best}")


if __name__ == "__main__":
    main()
