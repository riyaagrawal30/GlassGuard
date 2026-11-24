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
- The dashboard gets its two video panels as Motion-JPEG (a never-ending stream of JPEGs an `<img>` can show), plus `/api/status` and the settings and stream controls.
- Frames stay in memory only, and each one is replaced by the next; nothing is saved to disk.
- `--lan` makes a self-signed HTTPS certificate, because phones only allow camera access on HTTPS pages.

**Dashboard and phone app (`dashboard/`).** Plain HTML, CSS and JavaScript served by the backend, with no build step.
- `/` is the streamer dashboard: raw and blurred side by side, toggles, blur strength, fps, p50/p95 latency, the fail-closed counter and stream health.
- `/relay` is the phone app for now. It opens the phone's camera, takes JPEG snapshots and sends them to the server.
- A web app manifest and a small service worker let both pages be installed to the home screen like an app. The service worker never stores video.
- The native glasses app (Meta Wearables toolkit, Swift or Kotlin still undecided) will send frames to the same `/ws/ingest`, so the server will not need to change. `server/fake_phone.py` sends test frames when no phone or glasses are around.

**How I tested it.** `python -m pipeline.test_pipeline` runs 10 tests. They check the gate with a crashing detector, garbage boxes, a slow detector, broken and missing frames, and a detector that tries to change the frame. They also check that the key never shows up. I also ran the server with the fake phone: about 15 fps, around 5 ms per frame, no fail-closed frames while sending, and a hold frame once it stopped.

**Not done yet.**
- Tap-to-unblur needs track IDs from the faces detector.
- The native glasses app.
- A pairing code so only my phone can connect when using `--lan`.
- Testing on a real phone and a real Twitch/Kick test stream. Direct publishing also needs `brew install ffmpeg`.

## Text, plates and screens lead (Riya)

_Not written yet._

## Faces and tracking lead (Vijnna)

_Not written yet._

## Data and evaluation lead (Louie)

_Not written yet._
