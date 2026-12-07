"""Train a small model that knows the three signs in our demo video. Owner: Aryan.

In plain words: the general sign model (train.py) learned from thousands of strangers' photos, so it
sometimes misses a particular sign. For the demo we know exactly which signs are on the street we
film: the Denny's logo, the Taco Bell signs (building and pole) and the Metrobus / Shuttle-UM bus
stop sign. This script teaches a separate small model just those three, from our own photos of
them (data/signs/demo/photos/, boxes drawn by hand in data/signs/demo/boxes.json):
  1. it makes many training pictures out of each photo: cut out at different sizes and places
     (near and far signs, signs half off the edge), lighter and darker, blurrier, more compressed,
     like frames from the glasses;
  2. it fine-tunes our existing sign detector (detector-v4) on them, so it starts from a model that
     already knows what signs look like;
  3. it saves phone_app/ios/GlassGuard/DemoSigns.mlpackage (kept out of git, like the others).
With --holdout it first trains WITHOUT three of the photos (one per sign, the hardest: far away or
at an angle) and tests on them, to show whether it finds these signs from views it never saw.
The video's own frames are never used. The model only knows these three signs: it's for the
demo street, not a general sign finder.

    .venv-signs/bin/python phone_app/ios/tools/sign_model/demo_signs.py [--holdout] [--epochs 40]
"""

import argparse
import json
import pathlib
import random
import shutil

from PIL import Image, ImageEnhance, ImageFilter

ROOT = pathlib.Path(__file__).resolve().parents[4]
DEMO = ROOT / "data" / "signs" / "demo"
APP = ROOT / "phone_app" / "ios" / "GlassGuard"
CLASSES = ["dennys", "taco_bell", "bus_stop"]
HELD_OUT = {"p5.jpg", "p6.jpg", "p9.jpg"}     # Denny's far, Taco Bell far, bus stop far
START = ROOT / "data" / "signs" / "runs" / "detector-v4" / "weights" / "best.pt"


def variants(image, boxes, count, rng):
    """`count` training pictures cut from one photo, each with its visible boxes (pixels)."""
    w, h = image.size
    out = []
    for n in range(count):
        if n == 0:
            crop = (0, 0, w, h)                            # the whole photo once
        else:
            # A window from 30% to 100% of the photo: small windows make signs look near, big ones far.
            side = rng.uniform(0.3, 1.0)
            cw = w * side
            ch = min(h, cw * rng.choice([4 / 3, 3 / 4, 1.0, 16 / 9, 9 / 16]))
            if rng.random() < 0.85:                        # most windows hold a sign, some are just street
                x1, y1, x2, y2 = rng.choice(boxes)[1]
                cx = rng.uniform(x1, x2)
                cy = rng.uniform(y1, y2)
                left, top = cx - rng.uniform(0.1, 0.9) * cw, cy - rng.uniform(0.1, 0.9) * ch
            else:
                left, top = rng.uniform(0, w - cw), rng.uniform(0, h - ch)
            left, top = min(max(0, left), w - cw), min(max(0, top), h - ch)
            crop = (left, top, left + cw, top + ch)
        piece = image.crop(tuple(round(v) for v in crop))
        kept = []
        for kind, (x1, y1, x2, y2) in boxes:
            ix1, iy1 = max(x1, crop[0]), max(y1, crop[1])
            ix2, iy2 = min(x2, crop[2]), min(y2, crop[3])
            if ix2 <= ix1 or iy2 <= iy1:
                continue
            seen = (ix2 - ix1) * (iy2 - iy1) / ((x2 - x1) * (y2 - y1))
            if seen < 0.3:          # a sliver at the edge: too little to learn from, skip the picture
                kept = None
                break
            kept.append((kind, (ix1 - crop[0], iy1 - crop[1], ix2 - crop[0], iy2 - crop[1])))
        if kept is None:
            continue
        # Look like a glasses frame: sometimes smaller (detail lost), blurrier, other light, JPEG.
        scale = rng.uniform(0.35, 1.0) if n else 1.0
        long_side = max(piece.size)
        target = min(1280, long_side) * scale
        factor = target / long_side
        piece = piece.resize((max(32, round(piece.width * factor)), max(32, round(piece.height * factor))))
        kept = [(k, tuple(v * factor for v in b)) for k, b in kept]
        if n:
            piece = ImageEnhance.Brightness(piece).enhance(rng.uniform(0.6, 1.35))
            piece = ImageEnhance.Contrast(piece).enhance(rng.uniform(0.7, 1.3))
            piece = ImageEnhance.Color(piece).enhance(rng.uniform(0.7, 1.3))
            if rng.random() < 0.5:
                piece = piece.filter(ImageFilter.GaussianBlur(rng.uniform(0.3, 2.2)))
        out.append((piece, kept))
    return out


def build(photos, folder, count, rng):
    (folder / "images").mkdir(parents=True)
    (folder / "labels").mkdir(parents=True)
    boxes = json.loads((DEMO / "boxes.json").read_text())
    made = 0
    for name in photos:
        image = Image.open(DEMO / "photos" / name).convert("RGB")
        for i, (piece, kept) in enumerate(variants(image, boxes[name], count, rng)):
            stem = f"{pathlib.Path(name).stem}_{i:03d}"
            piece.save(folder / "images" / f"{stem}.jpg", quality=rng.randint(45, 92))
            lines = []
            for kind, (x1, y1, x2, y2) in kept:
                lines.append(f"{CLASSES.index(kind)} {(x1 + x2) / 2 / piece.width:.6f} {(y1 + y2) / 2 / piece.height:.6f} "
                             f"{(x2 - x1) / piece.width:.6f} {(y2 - y1) / piece.height:.6f}")
            (folder / "labels" / f"{stem}.txt").write_text("\n".join(lines) + ("\n" if lines else ""))
            made += 1
    return made


def train(name, train_photos, test_photos, epochs, count):
    from ultralytics import YOLO
    rng = random.Random(5)
    root = DEMO / "sets" / name
    shutil.rmtree(root, ignore_errors=True)
    made = build(train_photos, root / "train", count, rng)
    # Testing: the whole test photos once each, no changes.
    build(test_photos, root / "val", 1, random.Random(1))
    (root / "data.yaml").write_text(f"path: {root}\ntrain: train/images\nval: val/images\nnames:\n"
                                    + "".join(f"  {i}: {c}\n" for i, c in enumerate(CLASSES)))
    print(f"{name}: {made} training pictures from {len(train_photos)} photos; testing on {sorted(test_photos)}")
    model = YOLO(str(START))
    # No left-right flips (writing would be backwards); small tilts like a turning head; mosaic and
    # zoom-out make far, small signs.
    model.train(data=str(root / "data.yaml"), imgsz=640, epochs=epochs, batch=16, device="mps",
                project=str(DEMO / "runs"), name=name, exist_ok=True, fliplr=0.0, degrees=6, scale=0.7,
                hsv_h=0.01, mosaic=1.0, close_mosaic=5, patience=0, plots=False, verbose=False)
    best = YOLO(str(DEMO / "runs" / name / "weights" / "best.pt"))
    metrics = best.val(data=str(root / "data.yaml"), imgsz=640, device="mps", conf=0.15,
                       project=str(DEMO / "runs"), name=f"{name}-test", exist_ok=True, verbose=False)
    print(f"\n{name} on {sorted(test_photos)}:")
    for i, c in best.names.items():
        if i in metrics.box.ap_class_index:
            p, r, ap50, _ = metrics.box.class_result(list(metrics.box.ap_class_index).index(i))
            print(f"  {c:10s} P {p:.2f}  R {r:.2f}  mAP50 {ap50:.2f}")
    return best


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--holdout", action="store_true", help="first train without 3 photos and test on them")
    parser.add_argument("--epochs", type=int, default=40)
    parser.add_argument("--per-photo", type=int, default=80, help="training pictures cut from each photo")
    parser.add_argument("--skip-final", action="store_true")
    args = parser.parse_args()
    photos = sorted(json.loads((DEMO / "boxes.json").read_text()))
    if args.holdout:
        train("holdout", [p for p in photos if p not in HELD_OUT], sorted(HELD_OUT), args.epochs, args.per_photo)
    if args.skip_final:
        return
    best = train("final", photos, photos, args.epochs, args.per_photo)
    path = pathlib.Path(best.export(format="coreml", imgsz=640, half=True, nms=True))
    target = APP / "DemoSigns.mlpackage"
    shutil.rmtree(target, ignore_errors=True)
    shutil.copytree(path, target)
    print(f"saved {target}")


if __name__ == "__main__":
    main()
