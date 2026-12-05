"""Step 2 of training the sign model: find the signs in the photos. Owner: Aryan.

In plain words: Open Images has no "street-name sign" or "building-name sign" label, so a big
pretrained model does the first pass. OWLv2 (Google, Apache-2.0) finds objects from a written
description. Every photo from step 1 is checked against descriptions of what to blur ("a street
name sign", "a sign with the name of a building", "a license plate") AND of look-alikes that
must stay clear ("a stop sign", "an advertisement billboard", "text on a t-shirt", ...). Each box
goes to the description it fits best, so a stop sign isn't counted as a street-name sign.

It's too slow for the phone (about a second a photo on the Mac), which is why step 3 trains a
small, fast model on its answers. Raw answers (every box scoring >= 0.10) are saved per photo in
data/signs/owl/, so the cut-offs can be changed in step 3 without running this again.

    .venv-signs/bin/python phone_app/ios/tools/sign_model/auto_label.py [N = first N photos only | from=K = photos K on]
"""

import json
import pathlib
import sys
import time

import torch
from PIL import Image
from transformers import Owlv2ForObjectDetection, Owlv2Processor

ROOT = pathlib.Path(__file__).resolve().parents[4]
SIGNS = ROOT / "data" / "signs"
OUT = SIGNS / "owl"
MODEL = "google/owlv2-base-patch16-ensemble"

# (description, what it counts as). "other" boxes are never blurred: they teach the models what NOT to blur.
QUERIES = [
    ("a street name sign", "street_sign"),
    ("a green street sign with a street name", "street_sign"),
    ("a highway direction sign with place names", "street_sign"),
    ("a sign with the name of a building", "building_sign"),
    ("a store name sign on the front of a building", "building_sign"),
    ("large letters spelling a name on a building wall", "building_sign"),
    ("a car license plate", "plate"),
    ("a stop sign", "other"),
    ("a speed limit sign", "other"),
    ("a traffic light", "other"),
    ("an advertisement billboard", "other"),
    ("a poster", "other"),
    ("text printed on a t-shirt", "other"),
    ("a computer or phone screen", "other"),
    ("a restaurant menu", "other"),
]
KEEP_FROM = 0.10


def main():
    device = "mps" if torch.backends.mps.is_available() else "cpu"
    processor = Owlv2Processor.from_pretrained(MODEL)
    model = Owlv2ForObjectDetection.from_pretrained(MODEL).to(device).eval()
    texts = [[q for q, _ in QUERIES]]
    manifest = json.loads((SIGNS / "manifest.json").read_text())
    if len(sys.argv) > 1 and sys.argv[1].startswith("from="):   # a second worker: photos from this one on
        manifest = manifest[int(sys.argv[1][5:]):]
    elif len(sys.argv) > 1:   # a quick try on the first N photos
        manifest = manifest[:int(sys.argv[1])]
    OUT.mkdir(parents=True, exist_ok=True)
    start, done = time.time(), 0
    for n, item in enumerate(manifest, 1):
        out = OUT / f"{item['id']}.json"
        if out.exists():
            continue
        image = Image.open(SIGNS / "images" / f"{item['id']}.jpg").convert("RGB")
        w, h = image.size
        inputs = processor(text=texts, images=image, return_tensors="pt").to(device)
        with torch.no_grad():
            outputs = model(**inputs)
        # OWLv2 pads the photo to a square, so boxes come back in square coordinates of the long side.
        side = max(w, h)
        result = processor.post_process_grounded_object_detection(
            outputs, threshold=KEEP_FROM, target_sizes=torch.tensor([[side, side]]), text_labels=texts)[0]
        boxes = []
        for box, score, label in zip(result["boxes"].tolist(), result["scores"].tolist(), result["labels"].tolist()):
            x1, y1, x2, y2 = box
            x1, x2 = max(0, x1) / w, min(w, x2) / w
            y1, y2 = max(0, y1) / h, min(h, y2) / h
            if x2 - x1 > 0.002 and y2 - y1 > 0.002:
                boxes.append({"box": [x1, y1, x2, y2], "score": round(score, 4),
                              "query": QUERIES[label][0], "kind": QUERIES[label][1]})
        out.write_text(json.dumps({"size": [w, h], "boxes": boxes}))
        done += 1
        if done % 100 == 0:
            rate = (time.time() - start) / done
            print(f"  {n}/{len(manifest)} photos, {rate:.2f} s each, ~{rate * (len(manifest) - n) / 60:.0f} min left",
                  flush=True)
    print(f"done: {len(list(OUT.glob('*.json')))} photos labeled in {OUT}")


if __name__ == "__main__":
    main()
