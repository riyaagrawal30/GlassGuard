"""Builds the iPhone app's guest-recognition model (SFace.mlpackage). Owner: Aryan.

In plain words: the app recognizes scanned guests with SFace, a pretrained face-recognition
network from OpenCV's model zoo (Apache-2.0). SFace turns a face into 128 numbers (an
"embedding"); two pictures of the same person give similar numbers, two different people
give different ones. SFace comes as an ONNX file, which iPhones can't run directly, so this
script converts it to Apple's format (Core ML) and checks that the result matches OpenCV's
own SFace.

The model is ~19 MB, so like all models it stays out of git (see .gitignore). Rebuild it with:

    python3.12 -m venv /tmp/face-tools
    /tmp/face-tools/bin/pip install torch onnx onnx2torch coremltools "numpy<2.4" opencv-python-headless
    curl -L -o /tmp/sface.onnx \
      https://huggingface.co/opencv/face_recognition_sface/resolve/main/face_recognition_sface_2021dec.onnx
    /tmp/face-tools/bin/python phone_app/ios/tools/make_face_model.py /tmp/sface.onnx

Without the model the app still builds and runs; it just can't recognize guests, so every
face stays blurred (fail closed).
"""

import pathlib
import sys

import coremltools as ct
import cv2
import numpy as np
import onnx
import torch
from onnx2torch import convert

APP = pathlib.Path(__file__).resolve().parents[1] / "GlassGuard"
OUT = APP / "SFace.mlpackage"


def main(onnx_path: str) -> None:
    model = onnx.load(onnx_path)
    # Older ONNX files list fixed numbers (here the input scaling) as inputs too: keep only the image.
    fixed = {init.name for init in model.graph.initializer}
    image_inputs = [i for i in model.graph.input if i.name not in fixed]
    del model.graph.input[:]
    model.graph.input.extend(image_inputs)

    net = convert(model).eval()
    example = torch.rand(1, 3, 112, 112) * 255
    traced = torch.jit.trace(net, example)

    # The app hands the model a 112x112 colour picture; Core ML turns it into RGB numbers 0-255,
    # which is what SFace expects (it does its own (x - 127.5) / 128 inside).
    mlmodel = ct.convert(
        traced,
        inputs=[ct.ImageType(name="face", shape=(1, 3, 112, 112), color_layout=ct.colorlayout.RGB, scale=1.0)],
        outputs=[ct.TensorType(name="embedding")],
        minimum_deployment_target=ct.target.iOS17,
        compute_precision=ct.precision.FLOAT16,
    )
    mlmodel.short_description = ("SFace (OpenCV model zoo, Apache-2.0): an aligned 112x112 face -> 128 numbers. "
                                 "Same person = high cosine similarity.")
    mlmodel.author = "OpenCV model zoo (SFace, 2021dec); converted for GlassGuard"
    mlmodel.license = "Apache-2.0"
    mlmodel.save(str(OUT))
    print(f"saved {OUT}")
    check(onnx_path, mlmodel)


def check(onnx_path: str, mlmodel) -> None:
    """Compare against OpenCV's own SFace on a few pictures: the embeddings should point the same way."""
    from PIL import Image

    recognizer = cv2.FaceRecognizerSF.create(onnx_path, "")
    rng = np.random.default_rng(0)
    sims = []
    for _ in range(5):
        # Smooth random pictures (not pure noise, which is an unfair test for a 16-bit model).
        small = rng.integers(0, 256, (14, 14, 3), dtype=np.uint8)
        bgr = cv2.resize(small, (112, 112), interpolation=cv2.INTER_CUBIC)
        reference = recognizer.feature(bgr).flatten()   # OpenCV swaps BGR -> RGB itself
        rgb = Image.fromarray(cv2.cvtColor(bgr, cv2.COLOR_BGR2RGB))
        ours = np.array(mlmodel.predict({"face": rgb})["embedding"]).flatten()
        sims.append(float(np.dot(reference, ours) / (np.linalg.norm(reference) * np.linalg.norm(ours))))
    print("match with OpenCV's SFace (cosine, 1.0 = identical):", " ".join(f"{s:.4f}" for s in sims))
    if min(sims) < 0.99:
        sys.exit("conversion check FAILED: the Core ML model doesn't match OpenCV's SFace")
    print("conversion check passed")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    main(sys.argv[1])
