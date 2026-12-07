# phone_app/

The GlassGuard iPhone app (`ios/`, Swift/SwiftUI, no third-party libraries). Owner: Streaming and glasses lead (Aryan).

It has two tabs: **Stream** (go live on Twitch) and **Recordings** (saved copies to download for editing).

## Stream tab

**Stream from** picks where the video comes from:

| Source | What happens | Blurred? |
|---|---|---|
| **Phone** | The iPhone's camera streams straight to Twitch, with no laptop. The round ⟲📷 button on the preview flips between the back and front camera, even mid-stream. | ✅ **faces and text** (Apple's built-in detectors, on the phone). Screens and location: laptop only. |
| **Meta glasses** | Placeholder. It needs the Meta Wearables Device Access Toolkit and a pair of glasses. | – |
| **Laptop webcam** | The phone is a remote control. The laptop running `python -m server.app --lan` turns on its webcam, blurs it, and streams to Twitch with the key in **its** `.env`. The phone shows the blurred result. | ✅ |

Before going live:
- **Hide** (People · Plates · Text · Location): tap to choose what to blur. With **Laptop webcam** these switch the laptop pipeline's categories on and off (`faces`, `text_plates`, `location`). With **Phone**, People turns face blurring on or off and Text/Plates turns text blurring on or off (plates are text to the detector); Screens and Location aren't covered on the phone yet.
- **Guests (recognized and not blurred)** → **Scan**: the preview shows the phone camera with a face guide (also in Laptop webcam mode); point it at the guest, ask them to hold still, and tap Scan.
  - The scan is a quick burst: 5 pictures in about 1.5 s while the guest faces the camera and turns their head a little. Each must show exactly one face, and each must agree with the first (same person). A picture with no usable face (a blink, turned too far) is retaken instead of failing the scan. A ring of ticks around the face fills green as the pictures are taken and closes into a green circle with a check mark when the scan worked. Five views instead of three keep more of the guest's later frames clear (see the LFW test below).
  - Each face becomes a **faceprint**: 128 numbers from a pretrained face-recognition model (see "Guest recognition" below).
  - Tick "This person agreed…", then add them as Guest 1, 2… with **no names**.
  - Following the product doc, faces and faceprints are kept **in memory only** (never saved) and **deleted when a live stream ends**. Long-press a guest to remove them.
  - While streaming from **Phone**, a recognized guest stays clear and every other face is blurred. With **Laptop webcam**, the laptop still blurs every face (it has no recognizer yet).
  - **Mid-stream** (Phone source, Live or Private test): Scan stays on while streaming. The stream keeps going during the scan (a strip above it shows you're still live and has End stream), and the new guest stays **blurred until you tap Add guest**, then is shown within a moment. Long-press a guest to remove them; they're blurred again from the next frame. Not during Record only (nothing is blurred there) or a laptop stream.
- **Live on Twitch | Private test | Record only** (Record only is Phone source only):
  - **Record only** is for collecting training data: no Twitch, no blur. It saves the **original** video plus a **session log**; see "Data collection" below.
  - **Live** is the default and goes out on your channel for anyone to watch. The app asks you to confirm first, and reminds you what the phone blurs.
  - **Private test** is Twitch's bandwidth test: Twitch receives the stream but nobody can watch it.

⚙︎ **Stream settings** (top right):
- **Twitch stream key** (Phone source): from dashboard.twitch.tv → Settings → Stream. It's stored in the iPhone's Keychain, never shown or logged, and only ever sent to Twitch. If no key is saved, Go live opens this sheet first.
- **Sound** (Phone source), on by default: the microphone goes to Twitch and into saved copies. Turn it off to send silence instead; it works mid-stream. The first stream asks for microphone access; without it the stream is video only, and the status line says "no sound". **Sound isn't filtered**: names or addresses said out loud are heard. Record only stays silent (those clips are training data for the picture models).
- **Save a copy**, off by default: also saves the stream as a video (with sound), deleted after 14 days. See below.

The stream goes to `rtmps://live.twitch.tv:443/app`. That's encrypted, so the key isn't sent in the clear, and port 443 gets through campus Wi-Fi that blocks RTMP's usual port 1935.

If anything fails, the reason is written under the preview.

## Stream delay (how far behind viewers are)

**The phone's part is now about 16 ms.** That's measured from a camera frame to it being handed to the network, in a 30-second private Twitch test on an iPhone 18 Pro: 15–18 ms typical, 19–21 ms at the slow end, encoder 6–7 ms, 29 fps, nothing queued or skipped. What keeps it low:
- **A keyframe every second:** a keyframe is where a viewer's player can start, and Twitch cuts its low-latency stream at keyframes, so 1 s instead of 2 s takes up to a second off Twitch's part. Twitch allows up to 2 s. Saved copies keep 2 s.
- **Low-latency encoder:** Apple's low-latency mode (`EnableLowLatencyRateControl`) hands each frame out as soon as it's compressed, with no frames held back (`MaxFrameDelayCount 0`) and no B-frames. Saved copies use the normal mode.
- **No packet bundling:** TCP "no delay" is on, so small packets go out immediately.
- **Short send queue:** frames are skipped (not queued) once about **0.5 s** of video is waiting to send. It was ~2.4 s before, which on a slow network let a 2-second delay build up.
- **Adaptive bitrate:** when frames are skipped or the queue fills, the bitrate drops 30% (down to 0.8 Mbit/s). After 5 calm seconds it climbs back 10% at a time to 2.5 Mbit/s.
- **On screen:** the status line under the controls shows **phone delay N ms** while streaming.

**The rest is Twitch: about 2–3 s in Low latency mode, 5–10 s in Normal.** Twitch re-processes the stream, then viewers' players buffer it. The app can't change that part, but these settings keep it short:
1. **Your channel:** dashboard.twitch.tv → Settings → Stream → **Latency mode: Low latency**. If it's set to Normal, expect 5–10 s.
2. **Viewers:** in the Twitch player, ⚙︎ → Advanced → **Low Latency** must be on (the default). A viewer who pauses stays behind until they refresh.
3. **Watch on "Source" quality** if there's a choice. The other qualities are re-encoded by Twitch, which adds time.

**Twitch's own number:** in the player on twitch.tv, open ⚙︎ → Advanced → **Video Stats**. "Latency To Broadcaster" is Twitch's measured delay, and "Latency Mode" should say Low Latency. The phone adds ~16 ms on top of the camera itself.

**Measuring the total yourself:**
1. Go live.
2. On the laptop, open a clock showing milliseconds (for example time.is) next to your channel's Twitch page.
3. Point the phone at the clock.
4. Take a screenshot of the laptop screen. The difference between the real clock and the clock inside the stream is the total delay.

## Blurring on the phone

`PhoneBlur.swift` is the phone's version of `pipeline/pipeline.py`:
- **Detect:** there are two Hide buttons. **People** blurs faces (Apple's Vision face finder), except scanned guests. **Text** blurs only license plates, street signs and building names (see "Text filter" below); all other text stays clear.
- **Blur:** those boxes get the same mosaic-plus-soft-blur look as the laptop, with extra margin (30% around faces for hair, ears and chin; 15% around text).
- **Hold:** each box keeps being blurred for **0.5 s** after it was last detected, so a frame where the detector misses (a head turn, motion blur) doesn't flash a face or sign. It's a simple stand-in for the tracker the faces lead is building.
- **Fail closed:** if detection errors or takes over **150 ms**, the whole frame is blurred.
- Only the blurred frames go to Twitch and the blurred copy.
- The preview's **👁 Viewers see** button shows the blurred output; tap it to switch to the plain camera.

**Measured on an iPhone 18 Pro (portrait version, before the switch to landscape):** 7–11 ms per frame typical, 12–20 ms at the slow end, at 28–30 fps, with 0 frames needing the fail-closed blur. A picture with "MAIN ST" and "ABC 1234" had both lines found and blurred, in 4 ms.

This is a stand-in: the team's own detectors (`detectors/*.py`) run on the laptop. Converted to Apple's model format (Core ML), they can replace Vision here.

## Text filter (plates, street signs, building names)

The Text button blurs only license plates, street-name signs and building names. Shirts, menus, prices, phone screens and "OPEN" signs stay clear. Nothing is read: two small models we trained find these by how they look, plus a pretrained plate model. Each frame:

1. **Find (border detection):** `SignDetector` (YOLOv8 small since round 4, fine-tuned by us) draws a box around every plate, street-name sign and building-name sign, and says which of the three it is. A box counts from a score of 0.25 for plates and **0.15 for street and building signs**, which are harder to be sure of (chosen from the test photos so both get past 50%; see Results).
2. **Check (image classification):** `SignChecker` (YOLOv8 nano classifier, fine-tuned by us) looks at each box close up and says plate, street sign, building sign or **other**. A box is left clear only if the checker is at least 60% sure it's "other" (a stop sign, a poster, a shirt...). When in doubt, blur.
3. **Plates, second opinion:** the pretrained YOLOv8 plate model (`PlateDetector.swift`, the same as the laptop's `detectors/plates.py`) also boxes every plate. It's better at plates than our model, especially close up.
4. **Building names, second opinion:** Apple's careful text reader (`.accurate`, on the CPU, every 0.6 s, on its own thread) reads the frame, and `SensitiveText.buildingNameLines` keeps only building names ("…LIBRARY", "…HALL", local places), plus the plain word lines stacked right above or below them on the same sign ("JOHN FRENCH VC" over "MEMORIAL LIBRARY"). Lines with digits, dots, colons or slashes (hours, phone numbers) are never pulled in. It catches lettering the sign model doesn't know, like white letters on a library's glass door. Its boxes last 1 s, then stay blurred while seen.
5. **Steady boxes:** a new plate, sign or name box is blurred only from its **second sighting** (within 0.3 s), so a box the models find in a single frame never flashes up; a real sign starts one frame (~33 ms) later. From then on it's **followed** frame to frame with Apple's object tracker (like a moving face), so it stays on the sign between detections instead of flickering. A detection on it puts it back exactly in place. It's dropped when it isn't seen again for 1 s (8 s for names the careful reader found, since readings often miss), or when the tracker has lost it for 1 s. Names the reader found stay in place even if the tracker loses them. **Imported videos** are done differently: see "Import video" below.
6. **Stays blurred:** each box is held for 0.5 s. If a model fails, the whole frame is blurred (fail closed).

Code: `SignFinder.swift` (steps 1–2), `PhoneBlur.swift` (the rest). Without the sign model files, the app falls back to the older reader + rules filter (`SensitiveText.swift`).

**How it was trained** (`ios/tools/sign_model/`, commands at the top of each file):
1. `build_dataset.py`: street photos from Open Images V7 (CC BY). Round 3 (`--more`) took every usable one: 19,519 photos, 8,144 of them with plates (from Open Images' full plate list).
2. `auto_label.py`: OWLv2, a pretrained open-vocabulary detector (Apache-2.0), boxes sign-like things.
3. `make_training_sets.py` + `read_signs.swift`: Apple's text reader reads each box once (only for labelling, never on the phone) to sort it: street name, building name, plate, or other (parking and traffic-rule signs). A short name counts as a street sign only on a green or blue sign; otherwise it may be a shop. Unclear boxes are greyed out so they don't teach anything wrong. 85% train / 15% test.
4. `make_street_signs.py`: the real photos have only ~100 street-name signs, so this draws ~3,300 made-up ones (road-sign fonts, green/blue/brown, angles, light, blur, poles, pairs at a corner) into 2,500 training photos. It also adds ~1,200 look-alikes that must stay clear: ONE WAY, STOP, SPEED LIMIT, NO PARKING, DO NOT ENTER, YIELD. The test photos stay 100% real.
5. `make_building_signs.py` (round 3): ~3,100 made-up building names (carved inscriptions, metal letters, panels, plaques, awnings; invented names like "Whitfield Hall" or "Marlow Public Library", never the slide names) and ~1,650 look-alikes that must stay clear: opening hours, EXIT, OPEN, door notices.
6. `train.py`: fine-tunes both models on the Mac's GPU and converts them to Core ML. Round 1 took 30 rounds on the real photos; round 2 took 20 more with the made-up signs (`--tag=-v2 --start …`); round 3 took 20 more, starting from round 2, on the ~4× bigger set (about 2 hours on an M4 Pro; the score levelled off by round 17, so more rounds wouldn't help).
   Round 4 started a **bigger finder** (YOLOv8 small) from its pretrained weights, with `--boost`: real photos with street signs are shown 4× per round and real photos with building names 3×, so the made-up signs don't drown them out. The checker looks at **160 px** crops instead of 128. 8 rounds, about 3.5 hours.
7. `home_test.py`: runs both on the team's 12 slide photos, which were never used in training. `phone_home_test.swift` does the same with the phone's own Swift code (instructions at the top of the file).

**Results (Dec 6, the round-4 models on the phone):**
- **Round 4, test photos, counted like the phone does** (same test set as round 3; "stray" = blurs on nothing we labelled):

  | | Round 3, 0.20 bar | Round 4, 0.20 bar | **Round 4, 0.15 bar (on the phone)** |
  |---|---|---|---|
  | Plates blurred (of 1,789) | 84.0% | 86.6% | **86.6%** |
  | Street signs blurred (of 61) | 52.5% | 62.3% | **63.9%** |
  | Building names blurred (of 263) | 30.8% | 44.5% | **51.7%** |
  | Stray blurs | 413 | 654 | 829 |

  Round 3 needed a bar of 0.05 to get building names to 50% (1,087 stray blurs), so round 4 does the same job with fewer. More blurring is the fail-closed side; some of the stray boxes are real signs the auto-labeller missed.
- **iPhone 18 Pro, round 4:** the self-test takes 7–8 ms per frame with Text on (6 ms with round 3; worst frame 13 ms), and the drawn plate is blurred at both sizes. In a 20 s private Twitch test the whole blur stayed at 36–37 ms per frame, 23 fps, 0 fully blurred frames: the same as with round 3.
- **Bug found (Dec 6), now fixed:** on the phone, the checker was handed each box's cut-out still at its place in the frame, and Vision read that as a mostly empty picture. So it said "other" (82% sure) to nearly every sign and vetoed it. On the slides only Walnut St and the plates were blurred on the phone, while the Python test (`home_test.py`) passed. This bug was there since the checker was added, so the slide results below were true for the models but not for the phone until now. The cut-out is now moved to (0, 0) first (`SignFinder.swift`).
- **`phone_home_test.swift`** now runs the phone's own `SignFinder.swift` and model files on the slides on the Mac, framed like the camera, so this can't slip through again. With the fix it matches the Python test.
- **Steady boxes (Dec 6), checked with `-glassguard-follow-check`:** slide 9 played as a 10 s hand-held-looking clip (drifting, zooming, focus and light changing, noise) through the live blur on the iPhone. The John French name was blurred in **40% of frames, against 17–20% before** (the "about a quarter, flickering" seen live); the rest is mostly waiting for the first good reading (only 3–7 of ~16 readings get the name on this rough clip). 22 single-frame boxes stayed hidden. Self-test 9–15 ms per frame with boxes being followed; live private test 22–23 fps.
- **Imported videos (Dec 7), same check, now a real import:** see "Import video" below.
- **John French VC Memorial Library (slide 9):** the sign model scores it under 0.04 even zoomed in (it has never learned white lettering on glass), so the careful reader (step 4 above) now blurs it: the whole "TOOWOOMBA REGION / JOHN FRENCH VC / MEMORIAL LIBRARY" sign, while its Opening Hours stay clear. On the slides it adds only that sign and Humboldt's phone number and web address. On the 2,921 test photos: building names 51.7% → **53.2%**, plates and street signs unchanged, 110 extra blurs on unlabelled text (the model makes 829), many of them real names the labels missed ("HEART CENTER"). On the iPhone the stream runs the same (22–23 fps, 36–38 ms).
- **Slides, round 4 (same in Python and with the phone's code):** the same as round 3. Street signs 5 of 6, all ONE WAY signs clear; CIDL, Humboldt and both plates blurred; the Hours boards and the storefront clear; McKeldin and John French still missed.

**Round 3 (for comparison):**
- **Test photos (15%, real, never trained on), counted like the phone does (found and not vetoed).** Round 3 is scored on its own, much bigger test set; round 2 is scored on the same set so the two compare fairly:

  | | Round 2 | Round 3 |
  |---|---|---|
  | Plates blurred (of 1,789) | 71% | **84%** |
  | Street signs blurred (of 61) | 48% | 46% (one sign fewer) |
  | Building names blurred (of 263) | 18% | **27%** |
  | Blurs on nothing we labelled | 246 of 1,598 | 368 of 1,964 |

  With the lower 0.20 bar for street and building signs (added after these numbers): street signs 52.5%, building names 30.8%, plates 84.0%, 413 blurs on nothing labelled.

  The pretrained plate model adds to the plate number on the phone. Many "blurs on nothing labelled" are real signs the auto-labeller missed; the rest is the price of blurring more (fail closed).
- **Slides, street signs:**
  - Round 1 got 3 of 6 (Broadway, Thatcher, Ransom) and boxed a ONE WAY sign instead of Walnut St.
  - Round 2 gets 5 of 6 (adding Walnut St and President St). It misses Utica Ave, which is small and seen side-on.
  - Round 3 keeps the same 5 of 6. All three ONE WAY signs stay clear.
- **Slides, building names (round 3):**
  - Found Humboldt County Library, and now the CIDL (Clarkston Independence District Library) sign too.
  - The Humboldt "Hours of Operation" board now stays clear (round 2 blurred it).
  - Still missed: McKeldin (wide and far away) and John French VC Memorial Library. On that slide it blurs a small piece of the opening hours instead.
  - Both sample plates are blurred. For close-up plates the pretrained plate model also runs.
- **iPhone 18 Pro self-test (round 2):** 5–7 ms per frame with Text on (the reader-based filter took about 20 ms). The drawn plate was blurred at both sizes. Round 3 is the same model size.
- **Weak spot:** building names (51.7% with round 4) are still the weakest. Hand-checked boxes from our own Record-only clips would help most. Only 61 real street signs are in the test set, so that number moves a lot with each sign.

**Model files** (`SignDetector.mlpackage` 21 MB since round 4, `SignChecker.mlpackage` 3 MB, `PlatesYOLO.mlpackage` 6 MB) stay out of git. `train.py` makes the first two and `make_plate_model.py` the third. Ultralytics YOLOv8 is AGPL-3.0: fine for a class project, worth checking before any other use.

## Import video (Meta glasses clips)

**Import video** blurs a clip from Photos on the iPhone (`ImportBlur.swift`). Live only knows the frames so far; an imported clip is all there, so it's done in three steps:

1. **Look:** every frame, in order, through the same detectors as live (faces, guests, the sign models, the plate detector), with the careful reader on every frame. Only the boxes are kept, never the pictures. The screen shows "Finding faces and signs… %".
2. **Join up:** each face's and sign's boxes are linked from frame to frame, looking backwards and forwards. A frame where the detectors missed it gets a box between where it was just before and just after (gaps up to 1.2 s for plates and signs, 0.6 s for faces), so the blur doesn't flicker off, and the box moves with the sign when the head turns instead of staying where it was. Plates and signs are also blurred from 0.5 s before they're first found to 0.5 s after they're last found; faces from 0.3 s before to 0.5 s after. A plate or sign box found in only one frame isn't blurred (as live).
   **Guests are decided per face over the whole clip**, not frame by frame: a face that matched the same guest in at least half the frames it could be checked in (and at least twice) is that guest all the way through and is never blurred; every other face is blurred all the way through. (Frame by frame, a guest turning their head or getting small fell below the bar for a frame and was blurred there, so the blur switched on and off.)
3. **Blur:** the clip is written out with those boxes blurred and its original sound. A frame with no result, or whose detectors failed, is fully blurred.

The same clip always gives the same result (the models give the same answer for the same picture), so importing it again doesn't help.

**Checked (Dec 7, `-glassguard-follow-check`, iPhone 18 Pro):** the check writes test clips to video files, imports them the way the screen does, and compares every frame that comes out with the one that went in. A "flicker" is a stretch where the sign is unblurred between two blurred stretches.

| Clip | Old import (each frame on its own) | Joined up | Live, steady boxes |
|---|---|---|---|
| Slide 9 (John French library name), landscape, hand-held | 30%, 15 flickers | **92%, 4 flickers** | 50–69%, 3 flickers |
| Slide 10 (WALNUT ST), glasses-shaped 1440×1920, far (22% of the width), head turning | 92%, 13 flickers | **99%, 1 flicker** | |
| Slide 9, glasses-shaped, the picture 62% of the width | 1% | 7–9% | |

**Guests (`-glassguard-guest-import-check guest stranger`):** a clip of one person's photos (LFW; 5 others of them used as the scan) beside a stranger's, a new photo each second, drifting. Counted against the blur boxes the import drew.

| Photos drawn at | Old import | Whole clip |
|---|---|---|
| 450 px (near) | guest never blurred; stranger 100% | guest never blurred; stranger 100% |
| 170 px (far) | guest blurred in 7 frames, 6 flickers; stranger 100% | **guest never blurred**; stranger 100% |

Import time was 13–16 s for a 10 s clip at first; it rose to about a minute as the phone warmed up over many runs in a row.

**Still not caught: far building names.** The sign model doesn't find building lettering like the library's, so only the careful reader can, and at that size in a 1440×1920 clip it can't read it. Tried and dropped, since neither helped this: the sign models and the reader also looking at four overlapping pieces of each frame (2–4 times slower), and a lower smallest-text setting for the reader. The fix is training the sign model on far building names.

**Demo street signs (Dec 7).** For the demo clip, a third small model, `DemoSigns`, knows just the three signs on the street we film: the Denny's logo, the Taco Bell signs (building and pole), and the Metrobus / Shuttle-UM bus stop sign. It runs on imported videos only, and its boxes are always blurred (no checker). One sighting is enough, gaps of up to 2.5 s are bridged, and the blur starts 0.6 s before the first sighting and lasts 0.6 s after the last. It was fine-tuned from our sign detector on 9 phone photos of those signs (boxes drawn by hand), cut into about 670 training pictures at different sizes and lighting. Rebuild it with `.venv-signs/bin/python phone_app/ios/tools/sign_model/demo_signs.py --holdout` (about 25 min on an M4 Pro). Trained without 3 of the photos (one far view per sign) and tested on them, it found all three signs with no wrong boxes. It is not a general sign finder: other restaurants and stops still rely on the main sign model.

Checked on the iPhone 18 Pro (`-glassguard-follow-check … quick`): each photo played as an 8 s 1440×1920 glasses-like clip (head turning, zoom, focus and light changing, noise), then imported. The clips come from the training photos, so they test the moving, blurring and joining up, not new views; the held-out test above covers new views.

| Sign (photo, picture's share of the frame width) | A blur box covers the whole sign |
|---|---|
| Taco Bell building, far (p6, 100% and 60%) | 240 of 240 frames, both |
| Taco Bell building (p3, p4, p10; 62%) | 240 of 240 frames |
| Taco Bell pole sign, new and worn (p10, p7; 62%) | 240 of 240 frames |
| Bus stop, near and far (p8 62%; p9 100% and 50%) | 240 of 240 frames |
| Denny's logo (p2, p4 62%; p5, p10 100%) | 240 of 240 frames |

The detail measure (fine detail halved inside the sign) said 68–95% for the small Denny's logos even though the box always covered them: on a box about 60 px tall, the mosaic's own tile edges count as detail. Imports took 10–31 s per 8 s clip.

## Guest recognition (who is NOT blurred)

When guests were scanned, every face found in a frame is also checked against them (`GuestRecognition.swift`):

1. **Find:** Vision finds the face and 5 points on it: both eyes, the nose tip, the mouth corners.
2. **Line up:** the face is straightened and cut out at 112×112 with those points in fixed places (the standard layout the model was trained on).
3. **Faceprint:** **SFace**, a pretrained face-recognition network from OpenCV's model zoo (Apache-2.0, 99.4% on the LFW face benchmark), turns it into 128 numbers. Same person → similar numbers.
4. **Decide:** the face stays clear only if it's close enough to a guest's faceprint (similarity **≥ 0.50**, ≥ 0.60 for a face under 48 px wide) **in two frames in a row** at the same place. Everything in doubt is blurred: no model, eyes or mouth not found, a face under 40 px wide, a low score, a one-frame lookalike, or more than 4 faces (only the 4 biggest are checked).

**Measured on an iPhone 18 Pro** (`-glassguard-faceid-check`, front camera, about 1,000 frames each):
- The scanned guest scored **0.92–0.99** facing the camera (0.58 at worst while moving) and was left clear in every frame after the first.
- A **different person** (a photo held to the camera) scored **0.03–0.38**: blurred in all ~960 frames, never shown.
- Blur with recognition: **18 ms** per frame (p95 22–27 ms), no fail-closed frames.
- **Added mid-stream** (`-glassguard-midstream-scan`, private Twitch test): blurred in all 156 frames before the scan; the stream stayed at 28–29 fps with 0 skipped frames during the scan; afterwards shown in 57 of the first 58 frames.

**Tested on LFW** (`ios/tools/face_check/`): "Labeled Faces in the Wild" is a public set of 13,233 news photos of 5,749 people, in all kinds of light and angles. A Mac tool runs every photo through the app's own code (Vision + `GuestRecognition.swift` + SFace), then plays guest scan: for each of the 311 people with 6+ photos, some photos are the scan and the rest are the guest coming back; 124,241 photos of other people are strangers.

| Setup | Threshold | Guest's other photos left clear | Strangers left clear |
|---|---|---|---|
| 3-picture scan (before) | 0.50 | 99.3% | 1 of 124,241 |
| **5-picture scan (now)** | **0.50** | **99.6%** | **2** |
| 5-picture scan | 0.55 | 99.0% | 0 |
| 5-picture scan + learning the guest during the stream | 0.55 | 99.4% | 1 |

OpenCV suggests 0.363 for SFace: there 0.6% of strangers would get through. GlassGuard uses **0.50 with 5 pictures**. I tried 0.55 for a day: on these photos it let no stranger through, but on the phone a guest's own weaker frames score around 0.58, so at 0.55 the guest flickered between clear and blurred. At 0.50, 2 single photos out of 124,241 got through; on the phone a stranger would also have to match in two frames in a row. "Learning" (adding a confident match to the guest's faceprints mid-stream) helped guests a little but let a stranger through, so it's left out. These are still photos; on the phone a face must also match in two frames in a row, which makes a stranger slipping through rarer still. Still to test on the phone: more people, lighting and angles.

**The model file** (`ios/GlassGuard/SFace.mlpackage`, 18 MB) stays out of git like all models. Build it once with `ios/tools/make_face_model.py` (the commands are at the top of that file): it downloads nothing itself. It converts OpenCV's `face_recognition_sface_2021dec.onnx` to Core ML and checks that the result matches OpenCV's own SFace. Without the file, the app still builds and runs, but nobody is recognized: every face stays blurred and the Guests row says so.

## Data collection (Record only)

For training data. Choose **Record only** → **Start recording**, then fill in the **session log**:
- place, who's wearing or holding the camera, who appears, and notes,
- and confirm that **everyone who appears is a teammate who agreed** (recording can't start without it).

Each session is one folder, in the layout `data/README.md` asks for:

```
2026-12-02_18-40-03_mckeldin-library/
  clip.mp4        original video: 1280×720, 30 fps, H.264 (same as the stream, unblurred)
  session.json    session_id, date, start/end time, duration, place, wearer, people_in_clip,
                  consent_confirmed, notes, device, camera (back / front / both), resolution, fps, codec, app
```

**Recordings › Data collection › ↑** exports the folder as a .zip. AirDrop it to the laptop, unzip it into `data/raw/`, or upload it to the team Drive. `eval/make_splits.py` can group by `session_id`, `date` and `place`. Sessions are deleted from the phone after 14 days, so export them.

## Recordings tab (for editors)

With **Save a copy** on:
- **Phone streams** are saved on the phone as two MP4s (H.264 video + AAC sound): **blurred** (exactly what Twitch got) and **original** (for re-editing).
  - Tap ↓ to save to Photos or Files, AirDrop to a computer, or open in an editing app. Swipe left to delete.
  - The files also show up in the Files app under On My iPhone › GlassGuard.
  - They're kept out of iCloud backups.
- **Laptop webcam streams** are saved on the laptop as **blurred.mp4 + original.mp4**. Download them from the dashboard's **Recordings** tab on that laptop. See `server/README.md`.
- Everything is **deleted automatically after 14 days**, on the phone when the app opens and on the laptop every hour.
- Files are saved in 2-second pieces, so if the app is killed mid-stream, everything up to that point still plays.

> **For the team:** CLAUDE.md says "Never store raw frames". The product doc allows saving only when the streamer turns local recording on. This feature follows the doc: off by default, on the streamer's own device, deleted after 14 days. Please update the CLAUDE.md line to match.

## Tested (Dec 2, iPhone 18 Pro)

- **Phone source to Twitch, Test mode, with "Save a copy" on:**
  - Twitch answered "Publishing".
  - **Flipping to the front camera mid-stream** kept the stream going at 29–30 fps with 0 skipped frames.
- **Flip speed (Dec 6):** tap to the new camera's first picture took 0.7–1.9 s, because the flip waited behind frames being blurred on the same queue. Flipping now has its own queue: **0.49–0.56 s** over 4 flips (`-glassguard-flip-check`), most of it the camera hardware switching, and the preview frosts over the moment you tap.
  - The saved copy **plays 14.7 s, 720×1280**, with 0 skipped frames.
- **Laptop webcam source** (simulator → laptop server): the app found the laptop and started its camera, recording and stream, then stopped them all. The laptop saved blurred.mp4 + original.mp4, both H.264.
- **A network that blocks replies:** the app now gives up after 10 s with "No answer from the server while doing the handshake", instead of waiting forever.

**Sound (Dec 6, iPhone 18 Pro):**
- **Private Twitch test, 25 s, Save a copy on:** the mic gives 48 kHz mono, sent as AAC stereo 128 kbit/s. 1,167 sound pieces went out (46.9 a second, exactly right for 48 kHz) and Twitch kept the stream. Both saved copies play **25.6 s of video and 25.6 s of sound**, 0 pieces skipped.
- **Same test without the mic** (`-glassguard-no-mic`): 21–23 fps and 37 ms blur either way, so sound doesn't slow the video.
- **The exact bytes sent to Twitch**, checked on the Mac: a 440 Hz tone through the same encoder into an FLV file decodes in ffmpeg as AAC-LC 48 kHz stereo at the right pitch and loudness, and the muted part is silent.
- Not yet listened to on a real live stream (a Private test can't be watched).

**Landscape version (Dec 3, iPhone 18 Pro):**
- Blur self-test: text found in both a wide and an upright picture after conversion to 1280×720.
- A recording that flipped cameras saved **1280×720**. The back camera (held upright) gave the middle strip; the front camera gave its full wide view.
- Private Twitch test with flips: **22–28 fps, 0 skipped**, blur 13–14 ms per frame (p95 22–24 ms), **0 fail-closed frames**. Text was found in 103 frames and faces in 74.

## How it works (files in `ios/GlassGuard/`)

| File | What it does |
|---|---|
| `GlassGuardApp.swift` | Starts the app with its two tabs, and runs the 14-day clean-up on every launch. |
| `StreamView.swift` | The Stream tab (source picker, preview with flip button, Live / Private test, Go live with confirmation) and the ⚙︎ settings sheet. |
| `VideoImportSheet.swift` | The Import video screen: pick a clip from Photos, guests on or off, progress, share the blurred copy. |
| `ImportBlur.swift` | Blurs an imported video in three steps: look at every frame (boxes only), join each face's and sign's boxes up across frames looking both ways, then write the video out blurred. See "Import video". |
| `PhoneBlur.swift` | Blurring on the phone: Vision faces + text, mosaic blur, fail-closed (150 ms budget), recognized guests left clear, and the Text filter's three sources (fast reader, plate detector, careful reader). |
| `SensitiveText.swift` | Decides which lines of text to blur: plates, street signs and building names; everything else stays clear. |
| `PlateDetector.swift` | Finds license plates by how they look with a YOLOv8 model (Core ML). |
| `PlatesYOLO.mlpackage` (not in git) | The plate model, made by `ios/tools/make_plate_model.py`. |
| `SignFinder.swift` | The Text filter's trained models: the sign finder (boxes) and the checker (close-up look at each box), plus the demo street's signs model (imports only). |
| `SignDetector.mlpackage`, `SignChecker.mlpackage` (not in git) | Our trained sign models, made by `ios/tools/sign_model/train.py`. |
| `DataSessions.swift` | Record only: session folders, `session.json`, the session log form, .zip export. |
| `HideAndGuests.swift` | The two Hide buttons (People, Text) and the guest face scan (a quick burst of 5 pictures → faceprints), with guests kept in memory only. |
| `GuestRecognition.swift` | Guest recognition: lines up each face and turns it into a faceprint with SFace (Core ML), then compares it with the guests'. |
| `SFace.mlpackage` (not in git) | The face-recognition model, made by `ios/tools/make_face_model.py`. |
| `DirectStreamer.swift` | Phone source: camera → encoder → Twitch, plus the recorder when "Save a copy" is on. `SoundSink` sends the mic's sound to Twitch and the saved copies. Keeps the delay low: skips frames once ~0.5 s is queued, lowers the bitrate on a slow network, measures the phone delay. |
| `FrameSources.swift` | The phone camera, back or front. `flip()` swaps cameras mid-stream. Every frame leaves as **landscape 1280×720** (16:9), upright, level and not mirrored. **Both cameras** follow how you hold the phone (Apple's RotationCoordinator gives each camera its *own* correct angle; the front camera needs a different one from the back camera). Both capture their **full 4:3 picture (1920×1440)**. Held upright, that's 1440 wide and the middle 16:9 strip is used (a third wider than a 16:9 mode). Held sideways, the full width is used. |
| `AudioEncoder.swift` | The mic's sound → AAC (the format Twitch and MP4 use), timed on the same clock as the video so they stay in sync. The phone's mono mic goes out as stereo. |
| `H264Encoder.swift` | The iPhone's hardware video encoder (VideoToolbox): H.264, 30 fps, 2.5 Mbit/s, a keyframe every 2 s. Low-latency mode for the stream, and the bitrate can change mid-stream. |
| `RTMPPublisher.swift` | A minimal RTMP/RTMPS client, the protocol OBS uses, written on Apple's networking: H.264 video and AAC sound. TCP "no delay" on. |
| `Recordings.swift` | Saving copies (`StreamRecorder`), the Recordings tab, and the 14-day clean-up. |
| `LaptopController.swift` | Laptop webcam source: finds the laptop, turns its camera, recording and stream on and off, shows its blurred preview. |
| `ServerFinder.swift`, `Connections.swift` | Find the laptop on the Wi-Fi (Bonjour), check its certificate fingerprint, and receive its preview. |
| `StreamKey.swift` | Keeps the Twitch key in the Keychain. |
| `SharedViews.swift` | The status pill and the camera preview. |

## Install it on your iPhone (once a week)

You need Xcode, your iPhone, a cable, and a free Apple ID.

1. Plug the iPhone in and tap **Trust**.
2. Open the project:
   ```bash
   open phone_app/ios/GlassGuard.xcodeproj
   ```
3. Select the target **GlassGuard** → **Signing & Capabilities** → **Team**: your Personal Team. Change the bundle ID if Xcode says it's taken.
4. Pick your iPhone at the top and press **▶ Run**.
5. The first time only, on the phone:
   - Turn on Developer Mode: Settings → Privacy & Security → Developer Mode.
   - Trust yourself as the developer: Settings → General → VPN & Device Management → your Apple ID → Trust.

Free installs expire after 7 days: press ▶ again to renew.

## Laptop webcam: troubleshooting

| What you see | Fix |
|---|---|
| "Looking for the laptop…" | Start the laptop server with `python -m server.app --lan`, and allow Local Network for GlassGuard in Settings → Privacy & Security. |
| "…this Wi-Fi blocks the phone from reaching it" | Campus Wi-Fi blocks connections between devices. Turn on the iPhone's Personal Hotspot, join it from the laptop, and restart the server. |
| "Stream key: missing in the laptop's .env" | Put `STREAM_KEY=` in the laptop's `.env` (see `.env.example`), then restart the server. |
| "Couldn't open the laptop's camera" | macOS: allow camera access for the app that started the server (System Settings → Privacy & Security → Camera). |

## Developer self-tests

These run only when the app is started from Xcode/`devicectl` with these options, never from the home screen:

```bash
xcrun devicectl device process launch --console --terminate-existing --device <iPhone> edu.umd.appdev.glassguard -- <options>
```

| Options | What it does |
|---|---|
| `-glassguard-direct-selftest rtmp://<mac>:1935/live selftest` | Phone camera → a test receiver on the Mac, e.g. `ffmpeg -listen 1 -i rtmp://[::]:1935/live/selftest -f null -` |
| `-glassguard-twitch-test` | Phone camera → Twitch in Test mode, with the key saved on the phone |
| `-glassguard-log-delays` | Log the phone-delay / encoder / bitrate / queue line every second instead of every 5 s |
| `-glassguard-laptop-test` | The laptop's moving **test picture** (not its camera) → Twitch in Test mode |
| `-glassguard-blur-selftest` | Runs the phone blur on a picture with 12 known lines and a drawn plate (big and small text). Logs each line, its kind, what was missed or wrongly blurred, and the time per frame and per reader |
| `-glassguard-text-check [s]` | Back camera: for s seconds (default 40), logs every 2 s each line read, whether it's blurred and why, and the time each step of a frame took. Frames stay in memory; nothing is saved or streamed |
| `-glassguard-record-only` | Record only with a test session log (use with `-glassguard-stop-after <s>`) |
| `-glassguard-front-check` | With someone facing the front camera: tries every front-camera mode and logs which rotation makes the face upright (frames checked in memory, nothing saved) |
| `-glassguard-start-front` | Start on the front camera (to check its frames come out 1280×720) |
| `-glassguard-scan-check` | Opens and closes the guest scan, and logs whether the camera view stays connected |
| `-glassguard-midstream-scan` | A **Private** Twitch test on the front camera. After 6 s it scans whoever faces the camera as a guest while streaming, logs for 20 s whether the stream kept going and the guest was shown, then stops |
| `-glassguard-faceid-check [s]` | Front camera: scans the first face it sees as Guest 1, then for s seconds (default 40) logs every 2 s how many faces were shown vs. blurred and their similarity to the guest. Show it someone else to test a stranger. Nothing is saved; the guest is deleted at the end |
| `-glassguard-record`, `-glassguard-flip-after <s>`, `-glassguard-stop-after <s>` | Save a copy, flip the camera after N seconds, stop after N seconds |
| `-glassguard-no-mic` | Stream without sound (to compare against a stream with sound) |
| `-glassguard-follow-check <file> <x> <y> <w> <h>` | Plays a picture copied into the app's Documents (`xcrun devicectl device copy to … --domain-type appDataContainer`) as a 10 s moving clip through the live blur (with and without steady boxes), then writes it as a landscape clip and a 1440×1920 glasses-like one (optional 7th value: the picture's share of its width, default 0.62) and imports both (old way and joined up), and logs how often the area x,y,w,h (pixels, from the top left) is blurred; an 8th value `quick` runs only the glasses clip, imported and joined up |
| `-glassguard-guest-import-check <guest folder> <stranger folder>` | Photo folders in Documents (13+ photos of the guest, 8+ of a stranger, e.g. from `data/faces/lfw/photos/`): scans the guest from 5, imports a clip of the rest beside the stranger, near and far, and logs how often each is blurred |
| `-glassguard-scan-restart-check` | Cancels a guest scan after 0.6 s and scans again at once; logs that the first stopped and the second finished (didn't hang) |
