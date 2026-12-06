"""Step 5: the home test, our own scene photos the model never trained on. Owner: Aryan.

In plain words: the team's "GlassGuard camera test scenes" slides (12 photos: McKeldin Library,
street signs, Maryland and California plates, library names, a storefront) each come with a note
saying what should be blurred and what should stay clear. They're NOT used for training, so they
show how the model does on scenes like ours. This script runs the trained detector and checker
on each photo the same way the phone does, and draws the result:
    green box = blurred (detector found it, checker agreed or wasn't sure)
    red box   = found, but the checker is sure it's something else, so left clear
into data/signs/home_test/results/, with one overview sheet, to compare with expected.json.

    .venv-signs/bin/python phone_app/ios/tools/sign_model/home_test.py [-v2]   # which round's models
"""

import json
import pathlib
import sys

from PIL import Image, ImageDraw, ImageFont
from ultralytics import YOLO

ROOT = pathlib.Path(__file__).resolve().parents[4]
SIGNS = ROOT / "data" / "signs"
HOME = SIGNS / "home_test"
# The same cut-offs as the phone (SignFinder.swift): a bar per kind, and the checker's veto.
MIN_SCORE = {"plate": 0.25, "street_sign": 0.15, "building_sign": 0.15}
OTHER_VETO = 0.60


def main():
    tag = sys.argv[1] if len(sys.argv) > 1 else ""
    detector = YOLO(str(SIGNS / "runs" / f"detector{tag}" / "weights" / "best.pt"))
    checker = YOLO(str(SIGNS / "runs" / f"checker{tag}" / "weights" / "best.pt"))
    expected = json.loads((HOME / "expected.json").read_text())
    checker_size = int(checker.ckpt.get("train_args", {}).get("imgsz", 128))   # 128 up to round 3, 160 from round 4
    out = HOME / f"results{tag}"
    out.mkdir(exist_ok=True)
    font = ImageFont.load_default(size=18)
    tiles = []
    for path in sorted(HOME.glob("slide_*.jpg")):
        n = path.stem.split("_")[1]
        image = Image.open(path).convert("RGB")
        w, h = image.size
        result = detector.predict(image, imgsz=640, conf=min(MIN_SCORE.values()), device="mps", verbose=False)[0]
        draw = ImageDraw.Draw(image)
        lines = []
        for box, cls, score in zip(result.boxes.xyxy.tolist(), result.boxes.cls.tolist(), result.boxes.conf.tolist()):
            x1, y1, x2, y2 = box
            kind = detector.names[int(cls)]
            if score < MIN_SCORE.get(kind, 0.25):
                continue
            pw, ph = (x2 - x1) * 0.15, (y2 - y1) * 0.15
            crop = image.crop((max(0, x1 - pw), max(0, y1 - ph), min(w, x2 + pw), min(h, y2 + ph)))
            said = checker.predict(crop, imgsz=checker_size, device="mps", verbose=False)[0]
            label, sure = checker.names[said.probs.top1], float(said.probs.top1conf)
            blur = not (label == "other" and sure >= OTHER_VETO)
            colour = (0, 220, 0) if blur else (230, 0, 0)
            draw.rectangle(box, outline=colour, width=max(3, w // 300))
            draw.text((x1, max(0, y1 - 20)), f"{kind} {score:.2f} / {label} {sure:.2f}", fill=colour, font=font)
            lines.append(f"{'BLUR ' if blur else 'clear'} {kind} {score:.2f}, checker {label} {sure:.2f}")
        image.save(out / f"slide_{n}.jpg", quality=88)
        print(f"slide {n}: expected: {expected[n]}")
        for line in lines or ["nothing found"]:
            print(f"    {line}")
        thumb = image.copy(); thumb.thumbnail((480, 360)); tiles.append(thumb)
    sheet = Image.new("RGB", (4 * 484, 3 * 364), "white")
    for i, t in enumerate(tiles):
        sheet.paste(t, ((i % 4) * 484 + 2, (i // 4) * 364 + 2))
    sheet.save(out / "overview.jpg", quality=85)
    print(f"pictures in {out}")


if __name__ == "__main__":
    main()
