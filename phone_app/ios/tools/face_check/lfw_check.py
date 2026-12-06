"""Face test: how often does the phone's guest recognizer let the right person through, and how
often a stranger? Owner: Aryan.

In plain words: LFW ("Labeled Faces in the Wild", UMass Amherst) is a public test set of 13,233
news photos of 5,749 people, with all kinds of light, angles and cameras. We use the copy on
Hugging Face (datasets/logasja/lfw), kept in data/faces/ (git-ignored). Step 2 (lfw_prints.swift)
turns every photo into a faceprint with the app's own code. This script plays "guest scan":
  - for each person with enough photos, K photos are the "scan" (the faceprints the app keeps);
  - every other photo of that person is the guest coming back later: should be LEFT CLEAR;
  - photos of other people are strangers walking past: must be BLURRED.
It counts both for a range of thresholds and for scans of 1, 3 and 5 pictures, and tries
"learning during the stream" (adding a confident match to the guest's faceprints).
Stills only: the phone also needs two frames in a row to agree, which makes strangers rarer still.

    .venv-signs/bin/python phone_app/ios/tools/face_check/lfw_check.py
"""

import json
import pathlib
import subprocess

import numpy as np

ROOT = pathlib.Path(__file__).resolve().parents[4]
FACES = ROOT / "data" / "faces"
THRESHOLDS = [0.36, 0.40, 0.45, 0.50, 0.55, 0.60]
STRANGERS_PER_GUEST = 400
MIN_PHOTOS = 6   # the same guests for every setup: people with at least 6 photos (5 to scan, 1+ to come back)
rng = np.random.default_rng(5)


def load_prints():
    out = FACES / "lfw" / "prints.json"
    if not out.exists():
        here = pathlib.Path(__file__).resolve().parent
        app = ROOT / "phone_app" / "ios" / "GlassGuard"
        subprocess.run(["xcrun", "coremlcompiler", "compile", str(app / "SFace.mlpackage"), str(FACES)], check=True)
        subprocess.run(["swiftc", "-O", "-parse-as-library", str(here / "lfw_prints.swift"),
                        str(app / "GuestRecognition.swift"), "-o", str(FACES / "lfw_prints")], check=True)
        subprocess.run([str(FACES / "lfw_prints"), str(FACES / "lfw" / "photos.json"), str(out)], check=True)
    prints = json.loads(out.read_text())
    people = {}
    for key in sorted(prints):
        people.setdefault(key.split("/")[0], []).append(np.array(prints[key], dtype=np.float32))
    return people


def scores(people, scan, learn=None, cap=12):
    """Best similarity of every returning-guest photo and every stranger photo to the guest's prints.
    learn: add a returning photo to the guest's prints when it scores at least this (and isn't a
    near-copy of one it has), like the app does during a stream."""
    guests = [p for p, v in people.items() if len(v) >= MIN_PHOTOS]
    everyone = [(p, f) for p, v in people.items() for f in v]
    guest_scores, stranger_scores = [], []
    for name in guests:
        photos = people[name]
        order = rng.permutation(len(photos))
        kept = [photos[i] for i in order[:scan]]
        added = 0
        for i in order[scan:]:
            s = float(max(kept_print @ photos[i] for kept_print in kept))
            guest_scores.append(s)
            if learn is not None and s >= learn and added < cap and max(k @ photos[i] for k in kept) < 0.9:
                kept.append(photos[i]); added += 1
        others = rng.choice(len(everyone), STRANGERS_PER_GUEST, replace=False)
        gallery = np.stack(kept)
        for j in others:
            who, f = everyone[j]
            if who != name:
                stranger_scores.append(float((gallery @ f).max()))
    return np.array(guest_scores), np.array(stranger_scores), len(guests)


def main():
    people = load_prints()
    print(f"{sum(len(v) for v in people.values())} faceprints of {len(people)} people\n")
    rows = []
    for scan, learn in ((1, None), (3, None), (5, None), (3, 0.65), (5, 0.65)):
        rng.bit_generator.state = np.random.default_rng(5).bit_generator.state   # same draws for each setup
        g, s, n = scores(people, scan, learn)
        name = f"scan of {scan}" + (f" + learning (>= {learn})" if learn else "")
        print(f"{name}: {n} guests, {len(g)} returning photos, {len(s)} stranger photos")
        print("  threshold   guest left clear   stranger left clear (leak)")
        for t in THRESHOLDS:
            print(f"    {t:.2f}        {np.mean(g >= t):6.1%}             {np.mean(s >= t):7.3%}  ({int(np.sum(s >= t))})")
        rows.append({"setup": name, "guests": n, "returning": len(g), "strangers": len(s),
                     "by_threshold": {f"{t:.2f}": {"guest_clear": float(np.mean(g >= t)),
                                                   "stranger_clear": float(np.mean(s >= t))} for t in THRESHOLDS},
                     "stranger_highest": float(s.max()), "stranger_99_9": float(np.quantile(s, 0.999))})
        print(f"  strangers: highest {s.max():.2f}, 99.9% below {np.quantile(s, 0.999):.2f}\n")
    (FACES / "lfw_result.json").write_text(json.dumps(rows, indent=1))


if __name__ == "__main__":
    main()
