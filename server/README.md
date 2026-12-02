# server/

Owner: Streaming and glasses lead (Aryan).

| File | What it does |
|---|---|
| `recorder.py` | Saves the stream as **blurred.mp4 + original.mp4** (H.264) when recording is on, and deletes recordings after 14 days. |
| `test_recorder.py` | Tests: 14-day clean-up, safe download paths, real playable files (`python -m server.test_recorder`). |
| `app.py` | FastAPI backend. Receives JPEG frames from the phone, runs the pipeline in a background thread, serves the dashboard and phone pages, and starts and stops the stream. |
| `fake_phone.py` | Pretends to be the phone: sends a moving test image or a recorded clip. Use it when no phone or glasses are around. |

## Run it

```bash
python -m server.app          # this computer only  ->  http://localhost:8000
python -m server.app --lan    # phones on the same Wi-Fi  ->  https://<your-ip>:8000
python -m server.fake_phone   # in a second terminal, to feed it test frames
```

`--lan` also announces the server on the Wi-Fi with Bonjour (macOS's built-in `dns-sd`), including every address (IPv4 and IPv6), the port and the certificate's SHA-256 fingerprint. That is how the iPhone app finds it without typing, and how it knows the certificate is yours.
- The server listens on IPv4 **and** IPv6, because some phone hotspots (T-Mobile, for example) only hand out IPv6.
- The announcement stops within a second of the server stopping, even if the server is killed, and the server clears out leftover GlassGuard announcements when it starts. A stale announcement would point phones at an old address.
- The terminal prints `Camera connected from …` whenever a phone gets through.

`--lan` makes a self-signed HTTPS certificate once and stores it in `~/.glassguard/certs/` (outside the repo, so its private key can never be committed). Phones only let a web page use the camera over HTTPS, which is why `--lan` needs it. The first time, the phone warns about the certificate; choose "Show details → visit this website" (iPhone) or "Advanced → Proceed" (Android).

## Addresses

| Address | Purpose |
|---|---|
| `GET /` | streamer dashboard |
| `GET /relay` | camera relay page (the phone app, for now) |
| `WS /ws/ingest` | **frames in**: one binary JPEG per message; the server answers `ok` to each one |
| `POST /api/ingest` | frames in, fallback: JPEG as the request body |
| `WS /ws/preview` | **previews out**: the viewer sends `next` (or `next raw`), and gets a JSON header (`age_ms`, `status`) followed by the newest blurred JPEG (then the raw one). Only one frame is on its way at a time, so no delay builds up. Used by the dashboard and the iPhone app. |
| `GET /video/raw.mjpg`, `/video/blurred.mjpg` | old-style endless previews, kept for things like an OBS Media Source on this computer. Not used by the dashboard: on a slow link they fall seconds behind. |
| `GET /api/status` | fps, latency p50/p95, fail-closed counts, stream health |
| `POST /api/source` | `{"camera": "webcam"}` / `"test"` / `"off"`: the laptop's own camera (or a moving test picture) feeds the pipeline. The iPhone app's **Laptop webcam** choice uses this. |
| `POST /api/recording` | `{"enabled": true}`: save the stream (blurred + original). Off by default. |
| `GET /api/recordings` | saved recordings, with sizes and days left. **Only from this computer.** |
| `GET /recordings/<id>/blurred.mp4`, `/original.mp4` | download. **Only from this computer.** |
| `DELETE /api/recordings/<id>` | delete one recording. **Only from this computer.** |
| `POST /api/settings` | `{"enabled": {"faces": true, ...}, "blur_strength": 1-10}` |
| `POST /api/stream/start`, `/api/stream/stop` | `{"test_mode": true}` = Twitch bandwidth test |

## Why it is fast

- The worker always processes the **newest** frame and drops older ones, so delay can't build up on the way in.
- Previews are pulled one frame at a time (`/ws/preview`) and sent at 960 px max, so delay can't build up on the way out.
- Every response says `Cache-Control: no-cache`, so a browser never keeps running an old version of the dashboard after an update.

Measured on one laptop with test frames: about 40 ms from a frame arriving to the dashboard showing it. On a simulated slow Wi-Fi link (2 MB/s), about 200 ms and steady; the old MJPEG previews fell 1–2 seconds behind on the same link. To measure it yourself, watch "Preview delay" on the dashboard, or "ms behind" in the iPhone app.

## Recordings (for editors)

Off by default. When it's turned on (dashboard → Recordings, or the iPhone app's "Save a copy" with Laptop webcam):
- **What's saved:** every frame that goes through the pipeline is saved twice, as `blurred.mp4` (what viewers saw) and `original.mp4` (for re-editing). Both are H.264 at a steady 30 fps, so they play at real speed. YouTube and editors accept them.
- **Where:** `~/.glassguard/recordings/<date_time>/`, outside the repo so a video can never be committed. Change it with `GLASSGUARD_RECORDINGS`.
- **Deleted after 14 days:** checked when the server starts and every hour.
- **Downloads only work on the laptop itself.** Other devices on the Wi-Fi get "403", because the original is unblurred video.
- Needs ffmpeg (`brew install ffmpeg`).

## Privacy notes

- Frames are kept in memory only, and each one is replaced by the next. Nothing is written to disk.
- Only frames from the pipeline's gate reach the publisher. Raw frames go only to the dashboard's raw panel.
- The stream key stays in `.env` on this computer. The browser only ever learns whether a key is set.
- Without `--lan`, the server only listens on this computer. With `--lan`, anyone on the same Wi-Fi who knows the address can open the dashboard, so use a trusted network or a phone hotspot. A pairing code is a planned next step.
