"""Step 3 of training the sign model: turn the boxes into two training sets. Owner: Aryan.

In plain words: steps 1 and 2 gave each photo some boxes: plates drawn by people (Open Images),
and street-name signs, building-name signs and look-alikes found by OWLv2. This script keeps the
boxes OWLv2 was sure enough about (the cut-offs below), has every street-sign and building-sign
box READ by Apple's text reader (read_signs.swift) to check it, and writes:
  1. data/signs/yolo/       the DETECTOR's set: each photo with its plate / street-sign /
                            building-sign boxes (YOLO text format). Look-alikes get no box, so
                            the detector learns to ignore them.
  2. data/signs/crops/      the CHECKER's set: a small picture of every box, in a folder per kind:
                            plate, street_sign, building_sign, other. "other" holds the look-alikes
                            (stop signs, posters, billboards, shirts, screens, menus) and random
                            pieces of background, so the checker learns what NOT to blur.
  3. data/signs/review/     contact sheets of random boxes per kind, to check OWLv2 by eye.
Photos are split 85% training / 15% testing by photo, so the test photos are never trained on.

    .venv-signs/bin/python phone_app/ios/tools/sign_model/make_training_sets.py
"""

import csv
import hashlib
import json
import pathlib
import random
import shutil
import subprocess

from PIL import Image, ImageDraw

ROOT = pathlib.Path(__file__).resolve().parents[4]
SIGNS = ROOT / "data" / "signs"
CLASSES = ["plate", "street_sign", "building_sign"]          # what the detector finds (and the phone blurs)
CHECK_CLASSES = CLASSES + ["other"]                            # what the checker tells apart
# How sure OWLv2 must be to keep a box (its scores are low by nature; checked on the review sheets).
# Street and building candidates can be loose: reading them (read_signs.swift) weeds out the wrong ones.
CUTOFF = {"street_sign": 0.20, "building_sign": 0.20, "plate": 0.40, "other": 0.25}
# Open Images' own boxes of look-alikes in the negative photos, also used as "other".
LOOKALIKES = {"/m/01n5jq", "/m/01knjb", "/m/01n4qj", "/m/02522", "/m/07c52", "/m/02pv19"}
OTHER_CAP = 1500     # most "other" pictures the checker trains on
MAX_SIGN_AREA = 0.35   # a "sign" covering more than a third of the photo is OWLv2 boxing a whole building
random.seed(11)


def iou(a, b):
    ix = max(0, min(a[2], b[2]) - max(a[0], b[0]))
    iy = max(0, min(a[3], b[3]) - max(a[1], b[1]))
    inter = ix * iy
    union = (a[2] - a[0]) * (a[3] - a[1]) + (b[2] - b[0]) * (b[3] - b[1]) - inter
    return inter / union if union > 0 else 0


def split_of(image_id):
    return "val" if int(hashlib.md5(image_id.encode()).hexdigest(), 16) % 100 < 15 else "train"


def candidates(item, owl):
    """OWLv2's sure-enough boxes in one photo; where boxes overlap, the surest one wins."""
    found = sorted((b for b in owl["boxes"] if b["score"] >= CUTOFF[b["kind"]]), key=lambda b: -b["score"])
    kept = []
    for b in found:
        x1, y1, x2, y2 = b["box"]
        if b["kind"] != "other" and (x2 - x1) * (y2 - y1) > MAX_SIGN_AREA:
            continue
        if b["kind"] == "plate" and item["group"] == "plate":
            continue   # in plate photos, people's plate boxes are better
        if any(iou(b["box"], k["box"]) > 0.5 for k in kept):
            continue
        kept.append(b)
    return kept


def sign_colour(image, box):
    """How much of a box is street-sign green or blue (0-1): those are the colours of US and most
    European street-name signs, and rarely of a shop sign."""
    w, h = image.size
    x1, y1, x2, y2 = box
    crop = image.crop((x1 * w, y1 * h, max(x1 * w + 1, x2 * w), max(y1 * h + 1, y2 * h))).convert("HSV")
    crop.thumbnail((48, 48))
    pixels = list(crop.getdata())
    # Pillow's hue runs 0-255: green-to-teal is about 70-130, road-sign blue about 140-170.
    hits = sum(1 for hue, sat, val in pixels if (70 <= hue <= 130 or 140 <= hue <= 170) and sat > 90 and val > 40)
    return hits / max(1, len(pixels))


def verdict(kind, score, answer, colour=0.0):
    """What a street/building candidate really is, from what the text reader read in it.
    Returns street_sign, building_sign, other, or None: unclear, so it's greyed out of the
    training photo (neither taught as a sign nor as background)."""
    if answer is None:
        return None
    if answer["kind"] == "street sign":
        return "street_sign"                       # a street name or route: "Ellis Rd", "I-95"
    if answer["kind"] == "building name":
        return "building_sign"                     # "McKeldin Library", "Iribe Center"
    words, rules = answer["words"], answer["rules"]
    if words and rules / words >= 0.3:
        return "other"                             # parking / turn / speed rules: generic, leave clear
    if kind == "street_sign":
        # A short name with no rule words ("WOODWARD", "GREENWICH") on a green or blue sign. Without
        # the colour it's as likely a shop sign ("BODY SHOP"), so it's unclear; so is anything else
        # (pictograms like a crossing or no-U-turn sign have no words).
        return "street_sign" if rules == 0 and 1 <= words <= 4 and colour >= 0.3 else None
    # Building candidates: no letters means OWLv2 boxed the building itself, a tree, a window.
    if words == 0:
        return "other"
    return "building_sign" if words <= 8 else None   # a name on a building: "Stringtown Supplies"


def read_all(manifest):
    """Reads every street/building candidate once (read_signs.swift), cached in data/signs/read.json."""
    jobs = []
    for item in manifest:
        owl_file = SIGNS / "owl" / f"{item['id']}.json"
        if not owl_file.exists():
            continue
        for n, b in enumerate(candidates(item, json.loads(owl_file.read_text()))):
            if b["kind"] in ("street_sign", "building_sign"):
                jobs.append({"key": f"{item['id']}:{n}", "image": str(SIGNS / "images" / f"{item['id']}.jpg"),
                             "box": b["box"]})
    cache = SIGNS / "read.json"
    answers = json.loads(cache.read_text()) if cache.exists() else {}
    todo = [j for j in jobs if j["key"] not in answers]
    if todo:
        tool = SIGNS / "read_signs"
        here = pathlib.Path(__file__).resolve().parent
        subprocess.run(["swiftc", "-O", str(here / "read_signs.swift"),
                        str(ROOT / "phone_app" / "ios" / "GlassGuard" / "SensitiveText.swift"), "-o", str(tool)],
                       check=True)
        (SIGNS / "to_read.json").write_text(json.dumps(todo))
        print(f"reading {len(todo)} candidate signs...")
        subprocess.run([str(tool), str(SIGNS / "to_read.json"), str(SIGNS / "new_read.json")], check=True)
        answers.update(json.loads((SIGNS / "new_read.json").read_text()))
        cache.write_text(json.dumps(answers))
    return answers


def main():
    manifest = json.loads((SIGNS / "manifest.json").read_text())
    wanted = {m["id"] for m in manifest}
    lookalikes = {}
    for subset in ("validation", "test"):
        with open(SIGNS / "openimages" / f"{subset}-bbox.csv", newline="") as f:
            for row in csv.DictReader(f):
                if row["ImageID"] in wanted and row["LabelName"] in LOOKALIKES:
                    lookalikes.setdefault(row["ImageID"], []).append(
                        [float(row["XMin"]), float(row["YMin"]), float(row["XMax"]), float(row["YMax"])])

    for d in ("yolo", "crops", "review"):
        shutil.rmtree(SIGNS / d, ignore_errors=True)
    for split in ("train", "val"):
        (SIGNS / "yolo" / "images" / split).mkdir(parents=True)
        (SIGNS / "yolo" / "labels" / split).mkdir(parents=True)
        for c in CHECK_CLASSES:
            (SIGNS / "crops" / split / c).mkdir(parents=True)
    (SIGNS / "review").mkdir()

    answers = read_all(manifest)
    moved = {}
    counts = {s: {c: 0 for c in CHECK_CLASSES} for s in ("train", "val")}
    review = {c: [] for c in CHECK_CLASSES}
    for item in manifest:
        owl_file = SIGNS / "owl" / f"{item['id']}.json"
        if not owl_file.exists():
            continue
        boxes, unclear = [], []
        src = SIGNS / "images" / f"{item['id']}.jpg"
        photo = Image.open(src).convert("RGB")
        for n, k in enumerate(candidates(item, json.loads(owl_file.read_text()))):
            kind = k["kind"]
            if kind in ("street_sign", "building_sign"):
                colour = sign_colour(photo, k["box"]) if kind == "street_sign" else 0.0
                kind = verdict(kind, k["score"], answers.get(f"{item['id']}:{n}"), colour)
                moved[(k["kind"], kind)] = moved.get((k["kind"], kind), 0) + 1
            if kind:
                boxes.append((kind, k["box"]))
            elif k["kind"] in ("street_sign", "building_sign"):
                unclear.append(k["box"])
        boxes += [("plate", p) for p in item["plates"]]
        boxes += [("other", p) for p in lookalikes.get(item["id"], [])
                  if not any(iou(p, b) > 0.3 for _, b in boxes)]

        split = split_of(item["id"])
        if unclear:   # grey out unclear signs so the detector isn't taught they're background
            masked = Image.open(src).convert("RGB")
            mw, mh = masked.size
            draw = ImageDraw.Draw(masked)
            for x1, y1, x2, y2 in unclear:
                if not any(iou([x1, y1, x2, y2], b) > 0.3 for _, b in boxes):
                    draw.rectangle([x1 * mw, y1 * mh, x2 * mw, y2 * mh], fill=(114, 114, 114))
            masked.save(SIGNS / "yolo" / "images" / split / src.name, quality=90)
        else:
            (SIGNS / "yolo" / "images" / split / src.name).symlink_to(src)
        with open(SIGNS / "yolo" / "labels" / split / f"{item['id']}.txt", "w") as f:
            for kind, (x1, y1, x2, y2) in boxes:
                if kind in CLASSES:
                    f.write(f"{CLASSES.index(kind)} {(x1 + x2) / 2:.6f} {(y1 + y2) / 2:.6f} {x2 - x1:.6f} {y2 - y1:.6f}\n")

        image = Image.open(src).convert("RGB")
        w, h = image.size
        # Two random pieces of background per photo (away from every box) as more "other".
        for _ in range(2):
            bw, bh = random.uniform(0.05, 0.25), random.uniform(0.03, 0.15)
            bx, by = random.uniform(0, 1 - bw), random.uniform(0, 1 - bh)
            piece = [bx, by, bx + bw, by + bh]
            if not any(iou(piece, b) > 0.05 for _, b in boxes):
                boxes.append(("other", piece))
        for n, (kind, (x1, y1, x2, y2)) in enumerate(boxes):
            if (x2 - x1) * w < 8 or (y2 - y1) * h < 6:
                continue   # too small to see anything
            pw, ph = (x2 - x1) * 0.15, (y2 - y1) * 0.15   # a little margin, like the phone's blur
            crop = image.crop((max(0, (x1 - pw) * w), max(0, (y1 - ph) * h),
                               min(w, (x2 + pw) * w), min(h, (y2 + ph) * h)))
            crop.thumbnail((160, 160))
            path = SIGNS / "crops" / split / kind / f"{item['id']}_{n}.jpg"
            crop.save(path, quality=90)
            counts[split][kind] += 1
            review[kind].append(path)

    # Balance the checker's training set: with ~50 "other" boxes per building sign it would learn to
    # answer "other" every time. Keep a random 1,500 (the test boxes stay as they are).
    others = sorted((SIGNS / "crops" / "train" / "other").glob("*.jpg"))
    for path in random.sample(others, max(0, len(others) - OTHER_CAP)):
        path.unlink()
        counts["train"]["other"] -= 1
    review["other"] = [p for p in review["other"] if p.exists()]

    for kind, paths in review.items():   # contact sheets: 8 x 8 random boxes per kind
        sheet = Image.new("RGB", (8 * 164, 8 * 164), "white")
        for n, p in enumerate(random.sample(paths, min(64, len(paths)))):
            im = Image.open(p)
            sheet.paste(im, ((n % 8) * 164 + 2, (n // 8) * 164 + 2))
        ImageDraw.Draw(sheet).text((4, 4), kind, fill="red")
        sheet.save(SIGNS / "review" / f"{kind}.jpg", quality=85)

    (SIGNS / "yolo" / "data.yaml").write_text(
        f"path: {SIGNS / 'yolo'}\ntrain: images/train\nval: images/val\nnames:\n"
        + "".join(f"  {i}: {c}\n" for i, c in enumerate(CLASSES)))
    for (was, now), count in sorted(moved.items(), key=lambda m: (m[0][0], str(m[0][1]))):
        print(f"  OWLv2 {was} -> after reading: {now or 'left out (unclear)'}: {count}")
    for split, c in counts.items():
        print(f"{split}: " + ", ".join(f"{k} {v}" for k, v in c.items()))
    print(f"detector set: {SIGNS / 'yolo'}, checker set: {SIGNS / 'crops'}, review sheets: {SIGNS / 'review'}")


if __name__ == "__main__":
    main()
