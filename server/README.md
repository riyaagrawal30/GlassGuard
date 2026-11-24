# server/

Owner: Streaming and glasses lead (Aryan).

| File | What it does |
|---|---|
| `app.py` | FastAPI backend. Receives JPEG frames from the phone, runs the pipeline in a background thread, serves the dashboard and phone pages, and starts and stops the stream. |
| `fake_phone.py` | Pretends to be the phone: sends a moving test image or a recorded clip. Use it when no phone or glasses are around. |

## Run it

```bash
python -m server.app          # this computer only  ->  http://localhost:8000
python -m server.app --lan    # phones on the same Wi-Fi  ->  https://<your-ip>:8000
python -m server.fake_phone   # in a second terminal, to feed it test frames
```

`--lan` makes a self-signed HTTPS certificate once and stores it in `~/.glassguard/certs/` (outside the repo, so its private key can never be committed). Phones only let a web page use the camera over HTTPS, which is why `--lan` needs it. The first time, the phone warns about the certificate; choose "Show details → visit this website" (iPhone) or "Advanced → Proceed" (Android).

## Addresses

| Address | Purpose |
|---|---|
| `GET /` | streamer dashboard |
| `GET /relay` | camera relay page (the phone app, for now) |
| `WS /ws/ingest` | **frames in**: one binary JPEG per message; the server answers `ok` to each one |
| `POST /api/ingest` | frames in, fallback: JPEG as the request body |
| `GET /video/raw.mjpg`, `/video/blurred.mjpg` | live previews for the dashboard |
| `GET /api/status` | fps, latency p50/p95, fail-closed counts, stream health |
| `POST /api/settings` | `{"enabled": {"faces": true, ...}, "blur_strength": 1-10}` |
| `POST /api/stream/start`, `/api/stream/stop` | `{"test_mode": true}` = Twitch bandwidth test |

## Privacy notes

- Frames are kept in memory only, and each one is replaced by the next. Nothing is written to disk.
- Only frames from the pipeline's gate reach the publisher. Raw frames go only to the dashboard's raw panel.
- The stream key stays in `.env` on this computer. The browser only ever learns whether a key is set.
- Without `--lan`, the server only listens on this computer. With `--lan`, anyone on the same Wi-Fi who knows the address can open the dashboard, so use a trusted network or a phone hotspot. A pairing code is a planned next step.
