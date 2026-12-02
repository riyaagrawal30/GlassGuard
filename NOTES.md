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
  - **Phone**: the camera streams straight to Twitch, with no laptop. The iPhone's hardware encoder makes H.264, and a small RTMPS client I wrote sends it. A flip button on the preview switches back and front camera mid-stream. Nothing is blurred in this mode yet.
  - **Meta glasses**: a placeholder until we have the toolkit and the glasses.
  - **Laptop webcam**: the phone finds my laptop with Bonjour and remote-controls it. The laptop turns on its webcam, blurs it, and streams to Twitch with the key in its `.env`.
- The Twitch key for Phone streams lives in the iPhone's Keychain. The stream goes to `rtmps://…:443` (encrypted, and gets through campus Wi-Fi).
- **Recordings**: with "Save a copy" on (off by default), phone streams are saved on the phone, and laptop streams are saved on the laptop as blurred + original. Both are deleted after 14 days. Laptop recordings can only be downloaded on the laptop itself, because the original is unblurred.
- **Before going live:**
  - **Hide** buttons (People, Plates, Text, Location). In Laptop webcam mode they switch the laptop pipeline's categories.
  - **Guest face scan**: Apple's face finder checks there's one face. The guest must agree. Faces are numbered, never named, kept in memory only, and deleted when the live stream ends. Not used for blurring until the faces model is in.
  - **Live on Twitch** (the default, with a confirmation) or **Private test**.
- **Blurring on the phone:** Phone mode now blurs faces and text with Apple's built-in detectors (Vision), with the same fail-closed rule as the laptop: a frame slower than 150 ms is fully blurred. On my iPhone it took 7–11 ms per frame at 30 fps. It's a stand-in until our own models are converted to Core ML. Screens and location are laptop only.
- **Record only (data collection):** saves the original video plus `session.json` (date, place, wearer, who appears, consent, device) in the `data/raw/<session>/` layout. It exports as a .zip. Recording can't start without confirming everyone in the shot agreed.
- I first tried a streaming library (HaishinKit), but it pulled in about 400 MB of packages, so I wrote only the part we need.

**How I tested it.** `python -m pipeline.test_pipeline` runs 10 tests. They check the gate with a crashing detector, garbage boxes, a slow detector, broken and missing frames, and a detector that tries to change the frame. They also check that the key never shows up. I also ran the server with the fake phone: about 15 fps, around 5 ms per frame, no fail-closed frames while sending, and a hold frame once it stopped.

**Not done yet.**
- Tap-to-unblur needs track IDs from the faces detector.
- The glasses source in the iPhone app (Meta Wearables Device Access Toolkit).
- The team agreeing to update CLAUDE.md's "never store raw frames" for the opt-in recordings.
- A pairing code so only my phone can connect when using `--lan`.
- A real Twitch/Kick test stream. Direct publishing also needs `brew install ffmpeg`.

## Text, plates and screens lead (Riya)

_Not written yet._

## Faces and tracking lead (Vijnna)

_Not written yet._

## Data and evaluation lead (Louie)

_Not written yet._
