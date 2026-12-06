"""Step 4 of training the sign model: train it, test it, and build the phone's files. Owner: Aryan.

In plain words: two small models are trained on this Mac (Apple GPU), each starting from a
pretrained YOLOv8 "nano" model (Ultralytics, AGPL-3.0) and fine-tuned on our sets from step 3:
  1. the DETECTOR (border detection): finds the box around every plate, street-name sign and
     building-name sign in a frame, and says which of the three it is;
  2. the CHECKER (image classification): looks at each box on its own, close up, and says plate,
     street sign, building sign or OTHER. The phone blurs a box only if the checker agrees it's
     one of the three, which weeds out look-alikes (stop signs, posters, shirts, screens).
Both are tested on the 15% of photos they never trained on, and then converted to Core ML:
phone_app/ios/GlassGuard/SignDetector.mlpackage and SignChecker.mlpackage (kept out of git).

    .venv-signs/bin/python phone_app/ios/tools/sign_model/train.py [--epochs 30]
    .venv-signs/bin/python phone_app/ios/tools/sign_model/train.py --resume   # after stopping it
    # round 2 (after make_street_signs.py): carry on from round 1's finder, keep both for comparing
    .venv-signs/bin/python phone_app/ios/tools/sign_model/train.py --tag=-v2 --epochs 20 \
        --start data/signs/runs/detector/weights/best.pt
    # round 4 (what's on the phone): a bigger finder ("small" instead of "nano"), real street and
    # building photos shown more often (--boost), and a sharper checker (bigger crops). 8 rounds
    # took about 3.5 hours on an M4 Pro.
    .venv-signs/bin/python phone_app/ios/tools/sign_model/train.py --tag=-v4 --epochs 8 \
        --start yolov8s.pt --boost --checker-start yolov8n-cls.pt --checker-imgsz 160 --checker-epochs 15
"""

import argparse
import pathlib
import shutil

from ultralytics import YOLO

ROOT = pathlib.Path(__file__).resolve().parents[4]
SIGNS = ROOT / "data" / "signs"
RUNS = SIGNS / "runs"
APP = ROOT / "phone_app" / "ios" / "GlassGuard"


def boosted_data():
    """The real photos have few street signs (~330) and building names (~1,150) next to ~7,200 with
    plates. List those photos several times so each round sees them as often as the rest; the
    test photos are unchanged. Writes yolo/train-boost.txt and yolo/data-boost.yaml."""
    yolo = SIGNS / "yolo"
    lines = []
    for image in sorted((yolo / "images" / "train").glob("*.jpg")):
        label = yolo / "labels" / "train" / (image.stem + ".txt")
        kinds = {line.split()[0] for line in label.read_text().splitlines() if line.strip()} if label.exists() else set()
        made_up = image.stem.startswith(("syn", "bsyn"))
        times = 1 if made_up else 4 if "1" in kinds else 3 if "2" in kinds else 1
        lines += [str(image)] * times
    (yolo / "train-boost.txt").write_text("\n".join(lines) + "\n")
    names = (yolo / "data.yaml").read_text().split("names:")[1]
    (yolo / "data-boost.yaml").write_text(f"path: {yolo}\ntrain: train-boost.txt\nval: images/val\nnames:{names}")
    print(f"boosted training list: {len(lines)} entries for {len(set(lines))} photos")
    return yolo / "data-boost.yaml"


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--epochs", type=int, default=30)
    parser.add_argument("--checker-epochs", type=int, default=25)
    parser.add_argument("--skip-detector", action="store_true")
    parser.add_argument("--resume", action="store_true", help="carry on a stopped detector run")
    parser.add_argument("--start", default="yolov8n.pt", help="the finder to start from (default: pretrained)")
    parser.add_argument("--tag", default="", help="added to the run folders, e.g. -v2 -> runs/detector-v2")
    parser.add_argument("--boost", action="store_true",
                        help="show real photos with street signs 4x and with building names 3x per round")
    parser.add_argument("--checker-start", default="yolov8n-cls.pt")
    parser.add_argument("--checker-imgsz", type=int, default=128)
    args = parser.parse_args()
    det, chk = f"detector{args.tag}", f"checker{args.tag}"

    if args.resume:
        # Carry on a stopped run from its last saved round (Ultralytics saves one every round).
        YOLO(str(RUNS / det / "weights" / "last.pt")).train(resume=True)
    elif not args.skip_detector:
        detector = YOLO(args.start)
        data = boosted_data() if args.boost else SIGNS / "yolo" / "data.yaml"
        detector.train(data=str(data), imgsz=640, epochs=args.epochs, batch=16,
                       device="mps", patience=15, project=str(RUNS), name=det, exist_ok=True,
                       plots=True, verbose=False)
    best_detector = YOLO(str(RUNS / det / "weights" / "best.pt"))
    metrics = best_detector.val(data=str(SIGNS / "yolo" / "data.yaml"), imgsz=640, device="mps",
                                project=str(RUNS), name=f"{det}-test", exist_ok=True)
    print("\nDETECTOR on the test photos (P = of the boxes it drew, how many were right;"
          " R = of the real signs, how many it found):")
    for i, name in best_detector.names.items():
        p, r, ap50, ap = metrics.box.class_result(i)
        print(f"  {name:14s} P {p:.2f}  R {r:.2f}  mAP50 {ap50:.2f}")

    checker = YOLO(args.checker_start)
    checker.train(data=str(SIGNS / "crops"), imgsz=args.checker_imgsz, epochs=args.checker_epochs, batch=64, device="mps",
                  patience=8, project=str(RUNS), name=chk, exist_ok=True, verbose=False)
    best_checker = YOLO(str(RUNS / chk / "weights" / "best.pt"))
    result = best_checker.val(data=str(SIGNS / "crops"), imgsz=args.checker_imgsz, device="mps",
                              project=str(RUNS), name=f"{chk}-test", exist_ok=True)
    print(f"\nCHECKER on the test boxes: {result.top1:.1%} right")
    matrix = result.confusion_matrix.matrix   # rows = what it said, columns = the truth
    names = best_checker.names
    print("  truth ->      " + " ".join(f"{names[j][:8]:>9s}" for j in range(len(names))))
    for i in range(len(names)):
        print(f"  said {names[i][:8]:9s}" + " ".join(f"{int(matrix[i][j]):9d}" for j in range(len(names))))

    # Core ML for the phone. The detector includes its own overlap removal (NMS), so the phone's
    # Vision framework hands back finished boxes with a label and a score.
    for model, size, name, extra in ((best_detector, 640, "SignDetector", {"nms": True}),
                                     (best_checker, args.checker_imgsz, "SignChecker", {})):
        path = pathlib.Path(model.export(format="coreml", imgsz=size, half=True, **extra))
        # Conversion check: the phone's version must score the same on the test photos.
        try:
            if name == "SignDetector":
                converted = YOLO(str(path), task="detect").val(data=str(SIGNS / "yolo" / "data.yaml"), imgsz=640,
                                                               batch=1, project=str(RUNS), name="coreml-test",
                                                               exist_ok=True, verbose=False)
                print(f"  {name} (Core ML) mAP50 {converted.box.map50:.3f}  vs  PyTorch {metrics.box.map50:.3f}")
            else:
                converted = YOLO(str(path), task="classify").val(data=str(SIGNS / "crops"), imgsz=args.checker_imgsz, batch=1,
                                                                 project=str(RUNS), name="coreml-test-cls", exist_ok=True)
                print(f"  {name} (Core ML) {converted.top1:.1%} right  vs  PyTorch {result.top1:.1%}")
        except Exception as e:   # the check is a bonus; the files are still usable
            print(f"  {name}: Core ML check didn't run ({e})")
        target = APP / f"{name}.mlpackage"
        shutil.rmtree(target, ignore_errors=True)
        shutil.copytree(path, target)
        print(f"saved {target}")


if __name__ == "__main__":
    main()
