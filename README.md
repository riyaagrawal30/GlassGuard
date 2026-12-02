# GlassGuard

A privacy layer for IRL streamers. GlassGuard takes live first-person video from Ray-Ban Meta glasses, blurs what should not be broadcast (bystander faces, license plates, text, screens, and details that reveal the location), and publishes the cleaned stream to Twitch or Kick.

UMD App Dev Club ML Bootcamp final project, Fall 2026. Demo day: Dec 1, 7 pm, PHY 4221.

> Status: repository skeleton only. No models or results yet.

## How it fits together

```
glasses -> phone_app -> server (FastAPI) -> pipeline: detectors -> blur -> fail-closed gate -> publish (RTMP)
                                                  \-> dashboard (raw + blurred preview)
```

Every detector in `detectors/` exposes the same function, so `pipeline/pipeline.py` can call them all the same way:

```python
def detect(frame):
    """frame is an OpenCV image (height x width x 3).
    Return a list of boxes to blur: (x1, y1, x2, y2, label)."""
```

## Folders and owners

| Folder / file | What it holds | Owner |
|---|---|---|
| `pipeline/`, `server/`, `dashboard/`, `phone_app/`, `demo/` | Live pipeline, fail-closed gate, FastAPI backend, web dashboard, glasses relay app, backup demo | Streaming and glasses lead |
| `detectors/text_plates.py`, `detectors/red_team.py` | Text, license plate and screen detector; location red-team model | Text, plates and screens lead |
| `detectors/faces.py` | Face detection with track IDs and per-face features | Faces and tracking lead |
| `data/`, `eval/`, `detectors/participants.py` | Recording plan, labels, session-based splits, evaluation, guest vs. bystander classifier, charts | Data and evaluation lead |
| `training/` | Notebooks and scripts that train each model (one subfolder per owner) | Each model's owner |

## Setup

```bash
python3 -m venv .venv
source .venv/bin/activate
pip install -r requirements.txt
cp .env.example .env   # then fill in your own values; never commit .env
```

### Text detector weights

Download the [English PP-OCRv3 model](https://huggingface.co/opencv/opencv_zoo/blob/main/models/text_detection_ppocr/text_detection_en_ppocrv3_2023may.onnx) into the repository's `models/` folder. Keep the filename `text_detection_en_ppocrv3_2023may.onnx`. OpenCV loads the model on the first frame with text detection enabled. If the weights are unavailable, the pipeline applies its full-frame fallback.

To try the detector locally, run `python -m pipeline.preview --show-raw` and hold up a sign with staged text. Compare the raw and blurred preview windows.

### License plate detector weights

Download the pretrained YOLOv8 model from the repository root:

```bash
mkdir -p models
curl -fL 'https://huggingface.co/ml-debi/yolov8-license-plate-detection/resolve/main/best.onnx' \
  -o models/license_plate_yolov8.onnx
```

The Plates, text and screens toggle enables both text and plate detection. Without the plate model file, the text detector still runs. To test the dedicated plate detector locally, use `python -m pipeline.preview --show-raw --no-demo-box` and hold up a mock plate.

### Screen detector weights

Download the pretrained COCO YOLOv8n model from the repository root:

```bash
mkdir -p models
curl -fL 'https://huggingface.co/unity/inference-engine-yolo/resolve/c9f84792783578953ce2fb5db72cd520c390e610/yolov8n.onnx' \
  -o models/screen_yolov8n.onnx
```

The Plates, text and screens toggle also runs this detector when the weights are installed. It blurs the bounding box of a TV, laptop, or phone. This can cover parts of the device beyond the display. Test with `python -m pipeline.preview --show-raw --no-demo-box` and show a photo with no readable text on the device.

## Working agreements

- One branch per person. Only working code merges into `main`, and `main` must always run. Merge through pull requests.
- Secrets (stream keys) live only in `.env`, which is git-ignored. Never paste a key into a prompt, a commit, or a log.
- `data/`, `models/` and video files are not committed. Raw clips and labels are shared in the team's Drive folder.
- Evaluation first: `eval/` and the session-based splits exist before any model is trained.
- After each feature, its owner explains it to the team without the screen and writes it up in `NOTES.md`.
- Rules for Claude Code sessions are in `CLAUDE.md`.
