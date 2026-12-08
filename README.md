# GlassGuard

A privacy layer for IRL streamers. GlassGuard blurs what should not be broadcast (bystanders' faces, license plates, street signs and building names that give away the location) **before** the video reaches Twitch, so viewers never see the raw picture.

UMD App Dev Club ML Bootcamp final project, Fall 2026. Demo day: Tue Dec 8, 7 pm, PHY 4221.
Team: Riya Agrawal, Aryan Thind, Yuxuan (Louie) Xie, Vijnna Appasani.

## The problem and who it's for

IRL streamers walk around in public and broadcast live, often from a phone or smart glasses (Ray-Ban Meta).
- **Bystanders** end up on a live broadcast without agreeing to it.
- **Street signs, building names and landmarks** can give away where the streamer is right now.
- **License plates, addresses and screens** end up on camera.

It's live, so there's no editing step to catch any of it. **GlassGuard is for streamers who want to go live in public without exposing the people and places around them.** Its rule: blur everyone and every location clue by default, show only the guests who agreed, and if anything goes wrong, blur the whole frame.

## What it does

**iPhone app (the main demo, `phone_app/`):**
- **Go live:** the phone camera streams straight to Twitch. Faces, plates, street signs and building names are blurred **on the phone** before anything is sent.
- **Approved guests:** a guest who agrees is scanned (5 pictures, about 1.5 s) and stays unblurred; everyone else stays blurred.
- **Import video:** a clip from Photos, for example one recorded on Meta glasses, comes out as a blurred copy.
- **Record only:** with everyone's consent, records unblurred clips plus a session log, as training data.

**Laptop (`server/`, `pipeline/`, `dashboard/`):** an earlier route. A FastAPI server receives frames from a camera, runs the Python detectors, blurs them, and streams to Twitch or Kick. A web dashboard shows the raw and blurred views side by side.

## How it works

```
Phone camera / imported glasses clip
  -> on-phone detection (every frame)
       faces: Apple Vision, plus 6 zoomed-in pieces for far-away faces
       approved guests: SFace faceprints
       plates, street signs, building names: our fine-tuned YOLOv8 finder + checker,
                                             the pretrained plate YOLOv8, Apple's text reader
  -> blur + fail-closed gate (a frame slower than 150 ms, or any error -> the whole frame is blurred)
  -> H.264 video + AAC sound -> RTMPS -> Twitch
```

Three rules keep it safe:
- **Fail closed** (phone and laptop). A detector error or a frame over budget (150 ms on the phone, 500 ms on the laptop) means the whole frame is blurred.
- **Hold** (phone). Every box stays blurred for 0.5 s after it was last seen, so a missed frame (a head turn, motion blur) doesn't flash a face.
- **Margins** (phone). Face boxes grow by 30% (hair, ears, chin) and text boxes by 15%.

On the phone this adds about **16 ms** between camera and network. Twitch adds its own 2–3 s.

On the laptop, every detector is a plug-in with the same interface, so `pipeline/pipeline.py` calls them all the same way:

```python
def detect(frame):
    """frame is an OpenCV image (height x width x 3).
    Return a list of boxes to blur: (x1, y1, x2, y2, label)."""
```

## Models

| Model | Job | How we built it | Data | Runs on |
|---|---|---|---|---|
| **Participant classifier** (XGBoost) | Guest or bystander, from a face track's boxes | **Trained from scratch** on 16 track features; threshold tuned for the lowest leak rate | AVA-ActiveSpeaker | Offline (not live yet) |
| **SignDetector** (YOLOv8s) | Find plates, street-name signs and building-name signs | **Fine-tuned**, 4 rounds | Open Images V7, auto-labelled by OWLv2, plus synthetic signs | iPhone |
| **SignChecker** (YOLOv8n-cls) | Close-up second look at each box; vetoes look-alikes (stop signs, posters, shirts) | **Fine-tuned** | Crops from the same photos | iPhone |
| SFace (OpenCV model zoo) | Recognize scanned guests (128-number faceprint) | Pretrained; converted to Core ML, face alignment written for the app, threshold tuned on LFW | LFW (testing only) | iPhone |
| Apple Vision face detector | Find faces | Pretrained; 6 zoomed-in tiles for far-away faces, 0.5 s hold, 30% margins | – | iPhone |
| License plate YOLOv8 | Find plates | Pretrained (Hugging Face `ml-debi`); converted to Core ML for the phone | – | iPhone + laptop |
| Apple Vision text reader | Read building names the sign model misses (every 0.6 s) | Pretrained; also sorted the sign model's training labels | – | iPhone |
| YOLOv8n (COCO) | Find phones, laptops and TVs | Pretrained; limited to COCO classes 62, 63 and 67 | – | Laptop |
| PP-OCRv3 | Find text regions | Pretrained; run through OpenCV's text detector | – | Laptop |
| OWLv2 | Auto-label sign training photos (too slow for the phone) | Pretrained teacher that labelled our sign model's training data | – | Mac, training only |
| YuNet | Find faces in the real-world test clips, for hand labelling | Pretrained; paired with our tracker to build `real_test` | – | Mac, evaluation only |

## Data and splits

All data stays out of git (`data/` and `models/` are ignored). Nothing private or unconsented is in this repository.

**Participant classifier (guest vs. bystander).**
- **Data:** AVA-ActiveSpeaker (Google, CC BY 4.0), annotation files only, no video: face boxes with track IDs and per-frame speaking labels from 153 movie clips, about 38,000 face tracks.
- **Label:** a track that speaks at least once counts as a guest. AVA has no "guest", so this is a stand-in.
- **Split by whole video, never by frame:** neighbouring frames look almost the same, so a frame split would leak the answers. `eval/make_splits.py` stops if a video ever lands in two splits.

| Split | Source | Videos | Face tracks | Guests |
|---|---|---|---|---|
| train | AVA train folder | 100 | 24,502 | 11,644 |
| val | AVA train folder, 20 videos picked with seed 42 | 20 | 5,221 | 2,484 |
| test | AVA val folder | 33 | 8,015 | 3,848 |
| real_test | 4 Pexels street clips, faces found by YuNet + a simple tracker (`eval/track_faces.py`), every track labelled by hand | 4 | 53 | 9 |

**Sign model.**
- **Photos:** 19,519 street photos from Open Images V7 (CC BY), 8,144 of them with plates.
- **Labels:** OWLv2 (Apache-2.0) boxed sign-like things, and Apple's text reader sorted each box into plate, street sign, building name or other.
- **Split:** 85% train / 15% test, by photo.
- **Synthetic data, training only:** about 3,300 street-name signs and 3,100 building names drawn into training photos, plus look-alikes that must stay clear (ONE WAY, STOP, opening hours, EXIT…). The test photos stay 100% real.
- **Home test:** the team's 12 slide photos are never trained on.

**Guest recognition.**
- **Data:** LFW (13,233 public face photos of 5,749 people), run through the app's own face code.
- **Setup:** 311 people play the guest (5 photos as the scan, the rest as the guest coming back), and 124,241 photos of other people play strangers.

## Evaluation metrics and results

### Participant classifier vs. baseline (val)

- **Baseline:** the largest face in the frame is the guest. A track counts as a guest if it is the largest face in at least half of its frames.
- **Metrics:** guests are the positive class. Besides F1 we track two privacy metrics:
  - **leak rate:** bystanders left unblurred ÷ all bystanders. This is the failure that matters most.
  - **over-blur rate:** guests blurred ÷ all guests. Annoying, but safe.
- **Model:** XGBoost on 16 numbers per track: size, position, movement, duration, and comparison with the other faces in the same frame. No identity, pixels or speaking.
  - Settings were picked by val AUC (0.785).
  - The threshold is the one with the lowest leak rate whose F1 is still at least the baseline's.

| Val (5,221 tracks) | F1 | Leak rate | Over-blur rate |
|---|---|---|---|
| Baseline: largest face | 0.653 | 59.0% | 19.9% |
| **XGBoost, threshold 0.55** | **0.665** | **20.2%** | 39.1% |
| XGBoost, threshold 0.35 | 0.719 | 48.9% | 13.6% |

At 0.55, about a third as many bystanders leak as with the baseline, and more guests get blurred in exchange. At 0.35 the model beats the baseline on all three numbers. The most useful features were a face's size rank in its frame, how long the track lasts, and its size compared with the largest face.

`test` and `real_test` are held back on purpose: they get scored once, after the model is frozen.

### Sign model (round 4, real test photos, counted the way the phone blurs)

| Blurred | Round 2 | Round 3 | **Round 4 (on the phone)** |
|---|---|---|---|
| Plates (of 1,789) | 71% | 84.0% | **86.6%** |
| Street signs (of 61) | 48% | 52.5% | **63.9%** |
| Building names (of 263) | 18% | 30.8% | **51.7%** (53.2% with the text reader) |

Bars for street and building boxes: 0.25 in round 2, 0.20 in round 3 and 0.15 in round 4. Plates stay at 0.25.

Round 4 is a bigger finder (YOLOv8 small) with real street and building photos shown 3–4× per epoch, plus a sharper checker. The costs:
- more stray blurs (829 instead of 413);
- 7–8 ms per frame on an iPhone 18 Pro.

### Guest recognition (LFW, 5-picture scan)

| Threshold | Guest's other photos left clear | Strangers left clear |
|---|---|---|
| **0.50 (used)** | **99.6%** | **2 of 124,241** |
| 0.55 | 99.0% | 0 of 124,241 |

At 0.55, guests flickered on the phone: their own weaker frames score about 0.58. So the app uses 0.50, and a live face must also match in **two frames in a row**.

On the phone:
- the scanned guest scored 0.92–0.99;
- a different person scored 0.03–0.38 and was blurred in all ~960 frames.

### Speed and safety (iPhone 18 Pro, private Twitch tests)

- The phone adds about **16 ms** from camera to network.
- With the round-4 text filter on: about 36–37 ms per frame, 23 fps, **0 fully-blurred (fail-closed) frames**.
- Guest recognition adds about 18 ms per frame.
- On the laptop, `python -m pipeline.test_pipeline` runs 10 gate tests:
  - a crashing detector, garbage boxes and a slow detector;
  - broken and missing frames;
  - a detector that edits the frame;
  - the stream key never appearing in output.

## Limitations

- **Guest vs. bystander:**
  - The label is a stand-in ("ever speaks") on movie scenes, not first-person street video.
  - Test and real-world scores are still to come.
  - It is not in the live pipeline yet: it needs face track IDs from a live face tracker. On the phone, unscanned people are always blurred.
- **Building names** are the weakest sign class (51.7%). Far-away building lettering in glasses-shaped clips is still missed. Only 61 real street signs are in the test set, so that number moves a lot.
- **Guest recognition** was tested on LFW still photos and on the phone with one guest and one stranger. More people, lighting and angles are still to be tested.
- **Meta glasses:** live streaming from the glasses isn't built (it needs Meta's Wearables toolkit). Clips recorded on the glasses can be imported and blurred.
- **Not covered on the phone:**
  - sound (names or addresses said out loud are heard);
  - screens;
  - location clues other than signs and plates.
- **Licences:** Ultralytics YOLOv8 is AGPL-3.0, which is fine for a class project, but maybe not for larger projects.

## Team contributions

| Who | Role | Built |
|---|---|---|
| **Riya Agrawal** | ML model developer: facial recognition of bystanders vs. guests | Guest recognition in the iPhone app: SFace faceprints matched against the approved guests' scans, the guided guest scan, far-away face blurring alongside guests, guest recognition in imported videos, softer face-blur edges, sharing blurred videos. Also the pretrained text (PP-OCRv3), plate (YOLOv8) and screen (YOLOv8n) detectors on the laptop. |
| **Aryan Thind** | ML model developer: text detection and blurring | The text filter: our fine-tuned YOLOv8 sign finder and checker (rounds 1–4, Open Images auto-labelled by OWLv2 plus synthetic signs), the pretrained plate model on the phone, Apple's text reader for building names, steady text boxes from frame to frame, and blurring them on the phone. |
| **Yuxuan (Louie) Xie** | ML model developer: facial blurring and evaluation | Face blurring with Apple Vision (six zoomed-in pieces for far-away faces, 0.5 s hold, 30% margins). Evaluation: repository skeleton and the `detect(frame)` interface, video-level splits, track loader, largest-face baseline, XGBoost participant classifier, leak / over-blur metrics, result charts, YuNet tracking tool and the hand-labelled real-world test set. |
| **Vijnna Appasani** | Full-stack engineer | The iPhone app end to end: product and interface design (logo, colour palette, tab bar, the Privacy filters and Approved guests panels, the camera-source picker, the Recordings tab), how the stream gets from the phone to Twitch, and the laptop server and dashboard. Presents the full stack on demo day. |

Each person explains their own part in `NOTES.md`.

## Setup and run

**What you need**
- **iPhone app (the main demo):** a Mac with a recent Xcode, an iPhone on iOS 17 or newer with its cable, and a free Apple ID.
- **Laptop route:** Python 3.12 or newer (we used 3.12 and 3.14). To stream from the laptop you also need ffmpeg (`brew install ffmpeg`).
- **To go live:** a Twitch account and its **stream key**. Neither route needs one to try the blur: the app's preview and imports, the laptop's `preview` and dashboard all work without a key.

### Your Twitch stream key

Get it at **dashboard.twitch.tv → Settings → Stream → Primary Stream key → Copy**. Treat it like a password: anyone with it can stream to your channel. It never goes in git, a screenshot or a chat.
- **iPhone app:** paste it in the app, under **⚙︎ Stream settings** (top right of the Stream tab) → **Twitch stream key**. It's kept in the iPhone's Keychain, never shown or logged, and only ever sent to Twitch. If none is saved, **Go live** opens that sheet first.
- **Laptop:** put it in `.env` as `STREAM_KEY=` (steps below).
- **Try it privately first:** pick **Private test** before **Go live** in the app (on the laptop, leave the dashboard's **Test mode** box ticked, which it is by default). The video reaches Twitch, but nobody can watch it, so you can check that it works without broadcasting.
- **Lower delay (optional):** dashboard.twitch.tv → Settings → Stream → **Latency mode: Low latency** (about 2–3 s instead of 5–10 s).

### Laptop (Python 3.12+)

```bash
python3 -m venv .venv
source .venv/bin/activate
pip install -r requirements.txt
cp .env.example .env   # then fill in your own values; never commit .env
```

What goes in `.env`:
- `STREAM_PLATFORM=twitch` (or `kick`)
- `STREAM_KEY=` your stream key (see above)
- `RTMP_URL=` leave empty for Twitch (the default `rtmp://live.twitch.tv/app` is used); for Kick, paste the full Stream URL from Kick's dashboard.

Streaming from the laptop also needs ffmpeg: `brew install ffmpeg`. Everything else on this page runs without it.

Model weights (git-ignored) go in `models/`:

```bash
mkdir -p models
# license plates (pretrained YOLOv8)
curl -fL 'https://huggingface.co/ml-debi/yolov8-license-plate-detection/resolve/main/best.onnx' \
  -o models/license_plate_yolov8.onnx
# screens (COCO YOLOv8n)
curl -fL 'https://huggingface.co/unity/inference-engine-yolo/resolve/c9f84792783578953ce2fb5db72cd520c390e610/yolov8n.onnx' \
  -o models/screen_yolov8n.onnx
# text regions (PP-OCRv3)
curl -fL 'https://huggingface.co/opencv/opencv_zoo/resolve/main/models/text_detection_ppocr/text_detection_en_ppocrv3_2023may.onnx' \
  -o models/text_detection_en_ppocrv3_2023may.onnx
```

Run it:

```bash
python -m pipeline.test_pipeline        # the 10 fail-closed gate tests
python -m pipeline.preview --show-raw   # webcam -> raw and blurred windows
python -m server.app                    # server + dashboard at http://localhost:8000
python -m server.fake_phone             # (second terminal) feed it test frames
```

`python -m server.app --lan` lets a phone on the same Wi-Fi connect. See `server/README.md`. Without the plate or screen weights, those detectors are skipped. Without the text weights, every frame is fully blurred (fail closed).

### iPhone app

Needs a Mac with Xcode, an iPhone on iOS 17 or newer and a free Apple ID.

**1. Get the model files.** They're too big for git, so they're attached to a GitHub Release instead (about 45 MB): `SFace`, `PlatesYOLO`, `SignDetector` and `SignChecker`. From the repository folder:

```bash
curl -fL -o /tmp/GlassGuard-models.zip \
  https://github.com/riyaagrawal30/GlassGuard/releases/download/models-v1/GlassGuard-models.zip
unzip -o /tmp/GlassGuard-models.zip -d phone_app/ios/GlassGuard/
```

Or download `GlassGuard-models.zip` by hand from the repository's **Releases** page and unzip it into `phone_app/ios/GlassGuard/`. That folder should then hold the `.mlpackage` folders next to the `.swift` files. Xcode picks them up by itself.

Without the models the app still builds and runs, but it isn't the app we demo. It falls back safely:
- guests can't be recognized, so every face is blurred;
- the text filter falls back to reading text.

(Rebuilding the models yourself is possible but slow: see the commands at the top of each script in `phone_app/ios/tools/`. The sign models need the Open Images photos and about 3.5 hours of training on an M-series Mac.)

**2. Open the project and sign it with your own Apple ID.**

```bash
open phone_app/ios/GlassGuard.xcodeproj
```

1. Xcode → Settings → Accounts: add your Apple ID if it isn't there.
2. Select the **GlassGuard** target → **Signing & Capabilities** → **Team**: your Personal Team.
3. Change **Bundle Identifier** to something of your own, e.g. `com.yourname.glassguard`. The one in the project belongs to our team, so Xcode refuses it for anyone else.

**3. Run it on your iPhone.**
1. Plug the iPhone in and tap **Trust**.
2. On the iPhone, turn on **Settings → Privacy & Security → Developer Mode** (it restarts).
3. In Xcode, pick your iPhone at the top and press **Run** (⌘R).
4. The first time, iOS blocks the app: on the iPhone go to **Settings → General → VPN & Device Management → your Apple ID → Trust**, then press Run again.
5. Allow the camera (and the microphone, for sound on streams).

**4. Use it.**
- **Without a stream key:** the Stream tab's preview shows the blur live, and **Import video** (also on the Stream tab) makes a blurred copy of any clip in Photos.
- **Going live:** add your stream key (see "Your Twitch stream key" above), choose **Private test** or **Live on Twitch**, and press **Go live**.

Full instructions, developer self-tests and troubleshooting are in `phone_app/README.md`.

### Reproduce the participant classifier results

AVA-ActiveSpeaker annotations go in `data/ava_activespeaker/` (download commands in the description of [PR #10](https://github.com/riyaagrawal30/GlassGuard/pull/10)). Then:

```bash
python -m eval.make_splits              # video-level train / val / test / real_test
python -m training.participants.train   # XGBoost: settings by val AUC, threshold by leak rate
python -m eval.run_eval --split val     # baseline vs. XGBoost
python -m eval.charts --split val       # figures into eval/figures/ (add --dark for slides)
```

## Repository layout

Grouped by task, matching the team roles above. Files in `phone_app/ios/GlassGuard/` are named on their own.

| Task | Where in the repository | Who |
|---|---|---|
| **Guest vs. bystander recognition** | `GuestRecognition.swift` (SFace faceprints, matching approved guests), `HideAndGuests.swift` (the guest scan); `phone_app/ios/tools/make_face_model.py` (SFace to Core ML); `phone_app/ios/tools/face_check/` (LFW test) | Riya |
| **Text detection and blurring** | `SignFinder.swift` (our sign finder and checker), `PlateDetector.swift`, `SensitiveText.swift` (text reader rules); `phone_app/ios/tools/sign_model/` (sign model training), `phone_app/ios/tools/make_plate_model.py`; on the laptop, `detectors/text_plates.py`, `plates.py`, `screens.py`, `yolo.py`, `red_team.py` | Aryan |
| **Facial blurring** | `PhoneBlur.swift` (Apple Vision faces, zoomed-in pieces, 0.5 s hold, mosaic blur, fail-closed gate); on the laptop, `detectors/faces.py` | Louie |
| **Evaluation** | `data/` (the data itself stays out of git), `eval/` (splits, baseline, metrics, charts, face tracking tool), `training/participants/` and `detectors/participants.py` (XGBoost guest-vs-bystander classifier) | Louie |
| **Full stack: app, streaming, server** | The rest of `phone_app/ios/GlassGuard/`: screens (`StreamView.swift`, `Recordings.swift`, `VideoImportSheet.swift`, `SharedViews.swift`), streaming to Twitch (`DirectStreamer.swift`, `H264Encoder.swift`, `AudioEncoder.swift`, `RTMPPublisher.swift`, `StreamKey.swift`), video import (`ImportBlur.swift`), laptop link and data collection; `pipeline/`, `server/`, `dashboard/`, `demo/` (laptop pipeline, FastAPI backend, web dashboard) | Vijnna |

## Working agreements

- One branch per person. Only working code merges into `main`, and `main` must always run. Merge through pull requests.
- Secrets (stream keys) live only in `.env` (laptop) or the iPhone Keychain, never in git, prompts or logs.
- `data/`, `models/` and video files are not committed.
- Evaluation first: splits and baselines exist before a model is trained, and test sets are scored once.
- Rules for Claude Code sessions are in `CLAUDE.md`.
