"""Step 1 of training the sign model: pick and download the photos. Owner: Aryan.

In plain words: Open Images is Google's free photo dataset (CC BY licence) with hand-drawn boxes
around objects. This script picks about 6,000 of its photos and downloads them, shrunk to at most
1024 pixels, into data/signs/images/ (git-ignored, like all data):
  - photos with license plates: Open Images already has a box around each plate, which we keep;
  - street scenes (buildings, street lights, traffic signs), where step 2 (auto_label.py) finds the
    street-name signs and building-name signs, which Open Images doesn't label separately;
  - "negatives": posters, billboards, shirts, monitors and TVs, text the model must learn NOT to blur.
Rotated photos are skipped (their boxes would need turning too). Nothing here is a stream frame.

    .venv-signs/bin/python phone_app/ios/tools/sign_model/build_dataset.py
    .venv-signs/bin/python phone_app/ios/tools/sign_model/build_dataset.py --more   # round 3

--more keeps every photo already in manifest.json (same order, so steps 2-3 only do the new ones)
and adds all the other usable photos in the validation and test lists, plus, if they're there, the
plate photos of Open Images' big training list (openimages/train-plate-*.csv, cut from the 2.3 GB
label file while it downloads, so only the plate rows are kept on disk; see the README).
"""

import concurrent.futures as cf
import csv
import io
import json
import pathlib
import random
import sys

import requests
from PIL import Image

ROOT = pathlib.Path(__file__).resolve().parents[4]
OI = ROOT / "data" / "signs" / "openimages"      # the label files (downloaded beforehand, see README)
OUT = ROOT / "data" / "signs"
MAX_SIDE = 1024
random.seed(7)

PLATE = "/m/01jfm_"
STREET = {"/m/01mqdt": "Traffic sign", "/m/033rq4": "Street light", "/m/0cgh4": "Building",
          "/m/021sj1": "Office building", "/m/079cl": "Skyscraper", "/m/03jm5": "House"}
NEGATIVE = {"/m/01n5jq": "Poster", "/m/01knjb": "Billboard", "/m/01n4qj": "Shirt",
            "/m/02522": "Computer monitor", "/m/07c52": "Television", "/m/02pv19": "Stop sign"}
HOW_MANY = {"plate": 1200, "street": 4300, "negative": 500}


def main():
    more = "--more" in sys.argv
    subsets = ["validation", "test"]
    if more and (OI / "train-plate-bbox.csv").exists():
        subsets.append("train-plate")   # the big list's plate photos only
    images = {}   # id -> (subset, rotation, licence, author)
    for subset in subsets:
        with open(OI / f"{subset}-images.csv", newline="") as f:
            for row in csv.DictReader(f):
                images[row["ImageID"]] = (subset.replace("-plate", ""), row["Rotation"], row["License"], row["Author"])

    labels, plates = {}, {}   # id -> set of classes, id -> plate boxes (x1, y1, x2, y2 in 0-1)
    for subset in subsets:
        with open(OI / f"{subset}-bbox.csv", newline="") as f:
            for row in csv.DictReader(f):
                i, c = row["ImageID"], row["LabelName"]
                labels.setdefault(i, set()).add(c)
                if c == PLATE:
                    plates.setdefault(i, []).append([float(row["XMin"]), float(row["YMin"]),
                                                     float(row["XMax"]), float(row["YMax"])])

    def usable(i):
        return i in images and images[i][1] in ("", "0", "0.0")

    with_plates = [i for i in labels if PLATE in labels[i] and usable(i)]
    streets = [i for i in labels if labels[i] & STREET.keys() and PLATE not in labels[i] and usable(i)]
    # Traffic signs and street lights are rarer and the likeliest street scenes: take all of them first.
    streets.sort(key=lambda i: (not labels[i] & {"/m/01mqdt", "/m/033rq4"}, random.random()))
    negatives = [i for i in labels if labels[i] & NEGATIVE.keys() and PLATE not in labels[i]
                 and not labels[i] & STREET.keys() and usable(i)]
    random.shuffle(with_plates); random.shuffle(negatives)
    if more:   # everything usable, the first round's photos first (they're already downloaded)
        HOW_MANY.update(plate=len(with_plates), street=len(streets), negative=len(negatives))
    chosen = ([(i, "plate") for i in with_plates[:HOW_MANY["plate"]]]
              + [(i, "street") for i in streets[:HOW_MANY["street"]]]
              + [(i, "negative") for i in negatives[:HOW_MANY["negative"]]])
    print(f"available: {len(with_plates)} plate photos, {len(streets)} street scenes, {len(negatives)} negatives;"
          f" taking {len(chosen)}")

    (OUT / "images").mkdir(parents=True, exist_ok=True)

    def fetch(item):
        i, group = item
        path = OUT / "images" / f"{i}.jpg"
        if path.exists():
            return item, True
        subset = images[i][0]
        try:
            r = requests.get(f"https://s3.amazonaws.com/open-images-dataset/{subset}/{i}.jpg", timeout=30)
            r.raise_for_status()
            im = Image.open(io.BytesIO(r.content)).convert("RGB")
            im.thumbnail((MAX_SIDE, MAX_SIDE))
            im.save(path, quality=90)
            return item, True
        except Exception as e:   # a missing photo is skipped, not fatal
            print(f"  skipped {i}: {e}")
            return item, False

    done = []
    with cf.ThreadPoolExecutor(16) as pool:
        for n, (item, ok) in enumerate(pool.map(fetch, chosen), 1):
            if ok:
                done.append(item)
            if n % 250 == 0:
                print(f"  {n}/{len(chosen)} downloaded")

    manifest = [{"id": i, "group": g, "plates": plates.get(i, []), "subset": images[i][0],
                 "licence": images[i][2], "author": images[i][3]} for i, g in done]
    if more:   # the first round's photos keep their place at the front; new ones go after
        old = json.loads((OUT / "manifest.json").read_text())
        have = {m["id"] for m in old}
        manifest = old + [m for m in manifest if m["id"] not in have]
    (OUT / "manifest.json").write_text(json.dumps(manifest))
    print(f"saved {len(done)} photos to {OUT / 'images'}, list in manifest.json")


if __name__ == "__main__":
    main()
