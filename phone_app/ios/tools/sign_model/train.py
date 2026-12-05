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
"""

import argparse
import pathlib
import shutil

from ultralytics import YOLO

ROOT = pathlib.Path(__file__).resolve().parents[4]
SIGNS = ROOT / "data" / "signs"
RUNS = SIGNS / "runs"
APP = ROOT / "phone_app" / "ios" / "GlassGuard"


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--epochs", type=int, default=30)
    parser.add_argument("--checker-epochs", type=int, default=25)
    parser.add_argument("--skip-detector", action="store_true")
    parser.add_argument("--resume", action="store_true", help="carry on a stopped detector run")
    parser.add_argument("--start", default="yolov8n.pt", help="the finder to start from (default: pretrained)")
    parser.add_argument("--tag", default="", help="added to the run folders, e.g. -v2 -> runs/detector-v2")
    args = parser.parse_args()
    det, chk = f"detector{args.tag}", f"checker{args.tag}"

    if args.resume:
        # Carry on a stopped run from its last saved round (Ultralytics saves one every round).
        YOLO(str(RUNS / det / "weights" / "last.pt")).train(resume=True)
    elif not args.skip_detector:
        detector = YOLO(args.start)
        detector.train(data=str(SIGNS / "yolo" / "data.yaml"), imgsz=640, epochs=args.epochs, batch=16,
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

    checker = YOLO("yolov8n-cls.pt")
    checker.train(data=str(SIGNS / "crops"), imgsz=128, epochs=args.checker_epochs, batch=64, device="mps",
                  patience=8, project=str(RUNS), name=chk, exist_ok=True, verbose=False)
    best_checker = YOLO(str(RUNS / chk / "weights" / "best.pt"))
    result = best_checker.val(data=str(SIGNS / "crops"), imgsz=128, device="mps",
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
                                     (best_checker, 128, "SignChecker", {})):
        path = pathlib.Path(model.export(format="coreml", imgsz=size, half=True, **extra))
        # Conversion check: the phone's version must score the same on the test photos.
        try:
            if name == "SignDetector":
                converted = YOLO(str(path), task="detect").val(data=str(SIGNS / "yolo" / "data.yaml"), imgsz=640,
                                                               batch=1, project=str(RUNS), name="coreml-test",
                                                               exist_ok=True, verbose=False)
                print(f"  {name} (Core ML) mAP50 {converted.box.map50:.3f}  vs  PyTorch {metrics.box.map50:.3f}")
            else:
                converted = YOLO(str(path), task="classify").val(data=str(SIGNS / "crops"), imgsz=128, batch=1,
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
