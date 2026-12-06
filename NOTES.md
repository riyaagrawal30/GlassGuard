# NOTES

Each person explains their own part here, in their own words, after presenting it to the team without the screen. Judges will ask each of us about our own code.

## Streaming and glasses lead (Aryan)

I own the path a frame takes from the camera to the viewers: `pipeline/`, `server/`, `dashboard/` and `phone_app/`.

**The big picture.** A camera (phone, laptop, or later the glasses) sends JPEG frames to the server. The server runs each frame through the pipeline. Only the pipeline's output, a frame that is safe to show, goes to the stream. The raw frame only goes to the streamer's own dashboard, so viewers never see it.

**The pipeline (`pipeline/pipeline.py`).** For each frame it asks every detector in `DETECTORS` "what should be hidden?". Each one is a teammate's `detect(frame)` that returns `(x1, y1, x2, y2, label)` boxes. The pipeline blurs all those boxes. Teammates plug in by filling in their own `detect`; my code does not change. Each detector gets a copy of the frame, so a buggy one cannot change the picture. The dashboard toggles switch whole categories on and off: faces, plates/text/screens, location, and a fixed demo box.

**The fail-closed gate.** This is the most important part. `Pipeline.process()` promises that whatever it returns is safe to broadcast. If a detector crashes, returns something that is not a list of boxes, or the frame takes longer than the 500 ms budget (so the boxes might be in the wrong place), the whole frame is blurred instead. The same happens when a frame is broken, or when no frame arrives at all. Each case is counted (`error`, `late`, `invalid`, `missing`), and the dashboard shows those counts. If in doubt, blur everything.

**Blurring (`pipeline/blur.py`).** A box is shrunk down to a few big tiles, blown back up (a mosaic), then softened. The mosaic throws the detail away, which a plain blur does not always do. Strength 1–10 sets how big the tiles are. The fail-closed "privacy hold" frame always uses the heaviest blur.

**Streaming (`pipeline/publish.py`, `pipeline/preview.py`).** There are two ways to go live:
1. `python -m pipeline.preview` opens a window with only the blurred output. OBS captures that window and streams it to Twitch or Kick. This was my first task (webcam plus a fixed blurred rectangle).
2. `publish.py` starts ffmpeg and pipes blurred frames into it. ffmpeg encodes H.264 at a constant bitrate with a keyframe every 2 seconds, which is what Twitch and Kick want.

The publisher writes frames at a steady rate. If no new safe frame arrives in time, it sends a blurred hold frame instead of freezing. Twitch "test mode" adds `?bandwidthtest=true` to the key, so the video reaches Twitch but nobody can watch it.

**The stream key.** It lives only in `.env`. The code never prints it, scrubs it out of ffmpeg's messages, and the dashboard only learns whether a key is set. The product doc says to type the key into the dashboard; I kept it in `.env` instead because CLAUDE.md says the key lives in `.env` only.

**The server (`server/app.py`).** A FastAPI backend.
- Frames come in on a WebSocket (`/ws/ingest`, one JPEG per message, and the server answers "ok" so the phone never floods it), or by plain HTTP POST as a fallback.
- A background thread always processes the newest frame and drops older ones, so the delay never builds up.
- Previews go out on `/ws/preview`: the viewer asks for "next" and gets the newest blurred frame (and the raw one for the dashboard), then asks again. Only one frame is ever on its way.
- `/api/status` and the settings and stream controls drive the rest of the dashboard.
- Frames stay in memory only, and each one is replaced by the next; nothing is saved to disk.
- `--lan` makes a self-signed HTTPS certificate, because phones only allow camera access on HTTPS pages. It also announces the server on the Wi-Fi with Bonjour (IP, port and the certificate's fingerprint), so the iPhone app finds it by itself.

**Why it was laggy, and the fix.** I measured it instead of guessing. The server itself only took about 6 ms per frame. There were two real causes:
1. The previews used to be an endless MJPEG stream. On a slow link the server kept pushing frames faster than they could travel, so they queued up: in a test at 2 MB/s, the picture fell 1–2 seconds behind and kept falling. Now the viewer pulls one frame at a time (and previews are sent at a smaller size), so a slow link just shows fewer frames per second: about 200 ms behind on the same slow link, and about 40 ms on the same computer.
2. The camera page was in a background tab while I watched the dashboard. Browsers slow background tabs down to about one tick per second, so it only sent about 1 frame per second. Now the dashboard has its own camera button, and on a phone the native app sends the frames.

I also found the browser was showing old copies of the dashboard files after updates, so the server now tells browsers to always check for newer files.

**Dashboard (`dashboard/`).** Plain HTML, CSS and JavaScript served by the backend, with no build step.
- `/` is the streamer dashboard: raw and blurred side by side, toggles, blur strength, fps, p50/p95 latency, preview delay, the fail-closed counter and stream health. It can also send this computer's own camera.
- `/relay` is a browser camera page for phones without the app.

**The iPhone app (`phone_app/ios/`).** A native Swift app with two tabs.
- **Stream** has a "Stream from" picker:
  - **Phone**: the camera streams straight to Twitch, with no laptop. The iPhone's hardware encoder makes H.264, and a small RTMPS client I wrote sends it. A flip button on the preview switches back and front camera mid-stream. Faces and text are blurred on the phone (below).
  - **Meta glasses**: a placeholder until we have the toolkit and the glasses.
  - **Laptop webcam**: the phone finds my laptop with Bonjour and remote-controls it. The laptop turns on its webcam, blurs it, and streams to Twitch with the key in its `.env`.
- The Twitch key for Phone streams lives in the iPhone's Keychain. The stream goes to `rtmps://…:443` (encrypted, and gets through campus Wi-Fi).
- **Recordings**: with "Save a copy" on (off by default), phone streams are saved on the phone, and laptop streams are saved on the laptop as blurred + original. Both are deleted after 14 days. Laptop recordings can only be downloaded on the laptop itself, because the original is unblurred.
- **Before going live:**
  - **Hide** buttons: just two, **People** and **Text**. In Laptop webcam mode, People switches the laptop's face detector and Text switches its plates/text/screens detectors (Riya's, which still blur all text and screens).
  - **Guest face scan**: a quick burst of 5 pictures (about 1.5 s) while the guest turns their head a little, each with exactly one face. The guest must agree. Faces are numbered, never named, kept in memory only, and deleted when the live stream ends.
  - **Live on Twitch** (the default, with a confirmation) or **Private test**.
- **Guest recognition (Phone mode):** scanned guests stay clear and everyone else is blurred.
  - **How:** each face is lined up on its eyes, nose and mouth, then turned into 128 numbers by **SFace**, a pretrained face-recognition model from OpenCV's model zoo (Apache-2.0). I converted it to Core ML with `phone_app/ios/tools/make_face_model.py`, which also checks the result matches OpenCV's own SFace. The model stays out of git, like our other models.
  - **When a face is shown:** only if it matches a guest with similarity of at least 0.50 in two frames in a row. Anything in doubt is blurred.
  - **Tested on my iPhone:** I scored 0.92–0.99 and stayed clear. A photo of someone else scored 0.03–0.38 and was blurred in all ~960 frames. It added about 18 ms per frame.
  - **Mid-stream:** guests can also be scanned while streaming from the Phone. The stream keeps going, and the new guest stays blurred until they're added. On my phone the stream stayed at 29 fps with nothing skipped during the scan, and I was unblurred right after.
  - **Tested on LFW** (13,233 public face photos of 5,749 people; `phone_app/ios/tools/face_check/`): a Mac tool runs every photo through the app's own face code, then plays guest scan with 311 people. With 5 scan pictures at 0.55, 0 of 124,241 strangers were left clear and 99.0% of the guest's other photos were. The old setup (3 pictures at 0.50) let 1 stranger through, and 5 pictures at 0.50 let 2 through. I moved to 0.55 for a day, but on the phone that made guests flicker (their weaker frames score around 0.58), so it's back to 0.50 with 5 pictures. A Dec 4 change also made the scan a slow guided one (2 s per pose) and blurred part of a guest's face when a close-up crop found only their nose and mouth; both are fixed. I also tried "learning" the guest during the stream (adding confident matches): guests did a little better, but it let a stranger through, so I left it out.
  - **Limits:** this is the phone's own recognizer, separate from the faces lead's tracker on the laptop. LFW is still photos of famous people; on the phone I've tested one guest and one stranger so far.
- **Blurring on the phone:** Phone mode blurs faces with Apple's built-in face finder (Vision), with the same fail-closed rule as the laptop: a frame slower than 150 ms is fully blurred. Screens and location are laptop only.
- **Text filter (Phone mode):** only license plates, street signs and building names are blurred; nothing is read, so other text stays clear.
  - **How:** two small models I trained (YOLOv8 nano, fine-tuned): a **finder** (border detection) boxes plates, street-name signs and building-name signs, and a **checker** (image classification) looks at each box and can veto it as "other". The pretrained plate model runs alongside. Code: `SignFinder.swift`; training: `phone_app/ios/tools/sign_model/`.
  - **Training data (round 3, Dec 6):** 19,519 Open Images street photos (CC BY), 8,144 with plates, boxed automatically by OWLv2 (Apache-2.0) and sorted by reading each box once on the Mac. Added to that: ~3,200 made-up street-name signs and ~1,200 look-alikes (ONE WAY, STOP…) (`make_street_signs.py`), and ~3,100 made-up building names and ~1,650 look-alikes (opening hours, EXIT, OPEN…) (`make_building_signs.py`). The team's 12 slide photos are kept out as a home test.
  - **Tested** on the 15% real test photos (never trained on), round 2 → round 3:
    - Plates: 71% → 84% blurred (of 1,789), plus the pretrained plate model.
    - Street signs: 48% → 46% (of 61; one sign), and still 5 of 6 on the slides. The ONE WAY signs stay clear. With a lower bar for street and building boxes (0.20 instead of 0.25), street signs reach 52.5% and building names 30.8%, with plates unchanged.
    - Building names: 18% → 27% (of 263). On the slides it now gets the CIDL sign as well as Humboldt, and leaves the Hours board clear.
    - On the iPhone it takes 5–7 ms per frame (about 20 ms for the old reader).
  - **Round 4 (Dec 6):** a bigger finder (YOLOv8 small), real street and building photos shown 3–4× per round, and a sharper checker. With a 0.15 bar for street and building boxes: **plates 86.6%, street signs 63.9%, building names 51.7%** (round 3: 84%, 52.5%, 30.8%), with 829 stray blurs instead of 413. The slides come out the same as round 3. **A phone-only bug** hid all this until Dec 6: the checker got each box's cut-out at its place in the frame, which Vision read as mostly empty, so on the phone it vetoed nearly every street and building sign (only Walnut St and plates were blurred on the slides). Fixed in `SignFinder.swift`, and `phone_home_test.swift` now checks the slides with the phone's own code. For lettering the model doesn't know (John French's white letters on a glass door), Apple's careful text reader runs every 0.6 s as a second opinion for building names only, and also blurs the name lines stacked on the same sign; building names on the test photos go to 53.2%. **Steady text boxes:** a new text box needs a second sighting (one-frame strays never show), then it's followed with Vision's object tracker until it isn't seen for 1 s (8 s for read names). On a moving test clip of slide 9 the name is blurred twice as often as before (40% vs ~20%). I also tried blurring only where Vision sees lettering, but it cut street signs to 41% and building names to 31%, so it's not used. On the iPhone it takes 7–8 ms per frame (6 ms before), and a live private test ran the same as before.
  - **Limits:** building names are still the weakest (McKeldin and John French missed), and the real street-sign test set is small (61). The old reader + rules filter (`SensitiveText.swift`) is still the fallback when the model files are missing.
- **Sound (Phone mode):** streams and saved copies now carry the microphone too. The mic joins the camera session only while streaming, its sound is turned into AAC on the phone, and it goes to Twitch on its own RTMP channel and into the MP4s, on the same clock as the video. A **Sound** switch in ⚙︎ mutes it (sends silence). Tested in a private Twitch test: 25.6 s of sound in 25.6 s saved copies, and the frame rate is the same with and without it. Sound isn't filtered, and Record only stays silent.
- **Record only (data collection):** saves the original video plus `session.json` (date, place, wearer, who appears, consent, device) in the `data/raw/<session>/` layout. It exports as a .zip. Recording can't start without confirming everyone in the shot agreed.
- **Stream delay:** the phone now adds about 16 ms from camera to network (measured in a private Twitch test).
  - **How:** a keyframe every second (Twitch cuts its low-latency stream at keyframes), Apple's low-latency encoder mode, TCP "no delay", a send queue capped at ~0.5 s (it was ~2.4 s), and a bitrate that drops on a slow network instead of letting a delay build.
  - **The rest is Twitch:** about 2–3 s with the channel's Latency mode set to "Low latency" (5–10 s on Normal). The app can't change that part.
- I first tried a streaming library (HaishinKit), but it pulled in about 400 MB of packages, so I wrote only the part we need.

**How I tested it.** `python -m pipeline.test_pipeline` runs 10 tests. They check the gate with a crashing detector, garbage boxes, a slow detector, broken and missing frames, and a detector that tries to change the frame. They also check that the key never shows up. I also ran the server with the fake phone: about 15 fps, around 5 ms per frame, no fail-closed frames while sending, and a hold frame once it stopped.

**Not done yet.**
- Text filter: building names are still the weakest (51.7% after round 4), and McKeldin and John French are still missed on the slides; hand-checked boxes from our Record-only clips would help most, then retrain. Fewer stray blurs would also come from those hand-checked boxes. Test street signs outdoors with the real camera.
- Tap-to-unblur needs track IDs from the faces detector.
- Guest recognition on the laptop source (the laptop still blurs every face), and testing the phone's recognizer with more people, lighting and angles.
- The glasses source in the iPhone app (Meta Wearables Device Access Toolkit).
- The team agreeing to update CLAUDE.md's "never store raw frames" for the opt-in recordings.
- A pairing code so only my phone can connect when using `--lan`.
- Sound on laptop webcam streams (only Phone mode has it), and listening to the sound on a real live stream.
- A real Twitch/Kick test stream. Direct publishing also needs `brew install ffmpeg`.

## Text, plates and screens lead (Riya)

_Not written yet._

## Faces and tracking lead (Vijnna)

_Not written yet._

## Data and evaluation lead (Louie)

My part answers one question: **when the streamer is talking to someone, which faces should stay clear?** Every face gets blurred by default. The participant classifier picks out the people who are actually part of the conversation (guests) from the ones who just happen to walk past (bystanders). My code is in `eval/`, `training/participants/` and `detectors/participants.py`.

**Where the data came from.** Filming and hand-labeling enough of our own footage before the deadline wasn't realistic, so I used a public dataset: AVA-ActiveSpeaker (Google, CC BY 4.0). I only downloaded the annotation files, no video. They already have every face box, a track ID that follows each person across frames, and whether that person is speaking. That's about 38,000 face tracks from 153 movie clips. AVA has no idea what a "guest" is, so I used the closest thing it has: **a track that speaks at least once counts as a guest.** It's a stand-in, and these are movie scenes, not IRL streams. I'd rather say that up front than have a judge find it.

To see whether it holds up on real street footage, I also collected 4 short Pexels clips: a couple in a market, a man talking to the camera on a busy street, four friends outside a museum, and two people talking on a street. I found the faces offline with OpenCV's YuNet detector and a simple tracker (`eval/track_faces.py`), then labeled every track by hand from the contact sheets it draws. Faces printed on billboards got their own `not_person` label and don't count. All data lives in `data/`, outside git; the description of PR #10 has the download commands.

**Splitting (`eval/make_splits.py`).** AVA has about 25 rows per second for every face, and frame 100 looks almost exactly like frame 101. If you split by frame, the model has basically seen the test during training: great scores that mean nothing. So I split by **whole video**:
- 100 videos to train on;
- 20 for validation, picked with a fixed seed so everyone gets the same split;
- 33 as the test set;
- the Pexels clips as a separate real-world test.

The script refuses to finish if a video ever lands in two splits.

**The baseline.** "The biggest face in the frame is the guest." On validation it gets F1 0.653, which sounds fine until you look at the leak rate: **59% of bystanders stay unblurred.** A lot of faces are alone in the frame, especially in close-ups, and the baseline calls every one of them a guest.

**The model.** For each track I turn the boxes into 16 numbers:
- how big the face is;
- where it sits in the frame;
- how much it moves;
- how long it lasts;
- how it compares with the other faces in the same frame, like its size rank and its size next to the biggest face.

Nothing about speaking, identity or pixels. The live pipeline will only have boxes and track IDs, so training can't lean on anything else. Then XGBoost: I tried a few settings and kept the best one on validation (AUC 0.785).

**Picking the threshold.** The model gives each track a probability of being a guest, and where you draw the line is really a product call. A guest who gets blurred is annoying. A stranger who doesn't get blurred is the exact thing this app exists to prevent. So my rule was: take the lowest leak rate whose F1 is still at least the baseline's. That came out at **0.55**.

| Validation (5,221 tracks) | F1 | Leak rate (bystander unblurred) | Over-blur rate (guest blurred) |
|---|---|---|---|
| Baseline: biggest face | 0.653 | 59.0% | 19.9% |
| XGBoost at 0.55 | 0.665 | 20.2% | 39.1% |
| XGBoost at 0.35 | 0.719 | 48.9% | 13.6% |

At 0.55 we leak about a third as many bystanders as the baseline, and we pay for it by blurring more guests. At 0.35 the model beats the baseline on all three numbers. The features it leaned on most were the size rank, how long the track lasts, and the size compared with the biggest face. The duration one makes me a bit suspicious, because AVA cuts its tracks at about 10 seconds. Checking things like that is exactly what the real-world test is for.

**Running it.**
```bash
python -m eval.track_faces data/test_clips/raw/*.mp4   # only for new clips; it won't overwrite labeled ones
python -m eval.make_splits
python -m training.participants.train
python -m eval.run_eval --split val
python -m eval.charts --split val   # figures go to eval/figures/
```

**Not done yet.**
- Final scores on test and real_test. I'm keeping them untouched on purpose and will score them once, after the model is frozen.
- Plugging it into the live pipeline. It needs track IDs from `faces.detect`; then `participants` hands back the guest track IDs, and the pipeline skips blurring those. `detect()` stays a placeholder until we agree on that.
- Live, the features would come from a track's history so far, not the whole track.
- Some consented test clips of our own, using Aryan's Record only mode.
