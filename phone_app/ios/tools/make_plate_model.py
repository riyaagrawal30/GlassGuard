"""Builds the iPhone app's license-plate detector (PlatesYOLO.mlpackage). Owner: Aryan.

In plain words: the laptop already finds license plates with a pretrained YOLOv8 model
(detectors/plates.py, models/license_plate_yolov8.onnx). This script converts the same model to
Apple's format (Core ML) so the phone can run it too, and checks that the converted model gives
the same answer as OpenCV running the original file. Unlike reading text, the detector finds a
plate by how it looks, so it also catches plates the text reader misreads or can't read.

The model comes from huggingface.co/ml-debi/yolov8-license-plate-detection (12 MB). Its page
says MIT; the file's own metadata says Ultralytics AGPL-3.0 (usual for YOLOv8 models), fine for
a class project, worth checking before any commercial use. Like all models it stays out of git.

    /tmp/face-tools/bin/pip install torch onnx onnx2torch coremltools "numpy<2.4" opencv-python-headless
    curl -fL -o models/license_plate_yolov8.onnx \
      https://huggingface.co/ml-debi/yolov8-license-plate-detection/resolve/main/best.onnx
    /tmp/face-tools/bin/python phone_app/ios/tools/make_plate_model.py models/license_plate_yolov8.onnx

Without the model the app still builds and runs; plates are then only caught by reading their text.
"""

import pathlib
import sys

import coremltools as ct
import cv2
import numpy as np
import onnx
import torch
from onnx2torch import convert

OUT = pathlib.Path(__file__).resolve().parents[1] / "GlassGuard" / "PlatesYOLO.mlpackage"


# The traced model contains "resolve_conj" / "resolve_neg" steps (no-ops for real numbers) that
# coremltools doesn't know: tell it to pass the input straight through.
from coremltools.converters.mil.frontend.torch.ops import _get_inputs  # noqa: E402
from coremltools.converters.mil.frontend.torch.torch_op_registry import register_torch_op  # noqa: E402


@register_torch_op(torch_alias=["resolve_neg"])
def resolve_conj(context, node):
    context.add(_get_inputs(context, node, expected=1)[0], node.name)


def main(onnx_path: str) -> None:
    net = convert(onnx.load(onnx_path)).eval()
    traced = torch.jit.trace(net, torch.rand(1, 3, 640, 640))
    # The app hands the model a 640x640 colour picture; Core ML turns it into RGB numbers 0-1,
    # which is what YOLOv8 expects. Output: 8400 candidate boxes (centre x, centre y, width,
    # height in 640-pixel units, then the plate score 0-1).
    mlmodel = ct.convert(
        traced,
        inputs=[ct.ImageType(name="image", shape=(1, 3, 640, 640), color_layout=ct.colorlayout.RGB, scale=1 / 255.0)],
        outputs=[ct.TensorType(name="boxes")],
        minimum_deployment_target=ct.target.iOS17,
        compute_precision=ct.precision.FLOAT16,
    )
    mlmodel.short_description = "YOLOv8n license-plate detector: 640x640 picture -> 8400 boxes (cx, cy, w, h, score)."
    mlmodel.author = "ml-debi/yolov8-license-plate-detection (Ultralytics YOLOv8n); converted for GlassGuard"
    mlmodel.save(str(OUT))
    print(f"saved {OUT}")
    check(onnx_path, mlmodel)


def check(onnx_path: str, mlmodel) -> None:
    """Draw plate-like pictures and compare the best boxes from OpenCV (original) and Core ML."""
    from PIL import Image

    reference = cv2.dnn.readNetFromONNX(onnx_path)
    rng = np.random.default_rng(0)
    worst = 0.0
    for n in range(4):
        img = np.full((640, 640, 3), rng.integers(60, 200), np.uint8)
        x, y = int(rng.integers(80, 360)), int(rng.integers(120, 460))
        cv2.rectangle(img, (x, y), (x + 220, y + 110), (245, 245, 245), -1)
        cv2.rectangle(img, (x, y), (x + 220, y + 110), (30, 30, 30), 4)
        cv2.putText(img, ["ABC 1234", "7XYZ123", "2DF 447", "MD 4CX9"][n], (x + 12, y + 72),
                    cv2.FONT_HERSHEY_SIMPLEX, 1.25, (20, 20, 20), 3)
        rgb = cv2.cvtColor(img, cv2.COLOR_BGR2RGB)
        reference.setInput(cv2.dnn.blobFromImage(rgb, 1 / 255.0, (640, 640), swapRB=False))
        ref = reference.forward()[0]                       # (5, 8400)
        ours = np.array(mlmodel.predict({"image": Image.fromarray(rgb)})["boxes"])[0]
        i, j = int(ref[4].argmax()), int(ours[4].argmax())
        print(f"picture {n}: OpenCV best score {ref[4, i]:.3f} box {np.round(ref[:4, i]).tolist()} | "
              f"Core ML best score {ours[4, j]:.3f} box {np.round(ours[:4, j]).tolist()}")
        worst = max(worst, float(np.abs(ref[4] - ours[4]).max()))
    print(f"largest score difference over all 8400 boxes: {worst:.4f}")
    if worst > 0.05:
        sys.exit("conversion check FAILED: the Core ML model doesn't match the original")
    print("conversion check passed")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    main(sys.argv[1])
