# dashboard/

Web frontend served by the backend: side-by-side raw and blurred preview, category toggles, blur strength, live status, tap-to-unblur.

Owner: Streaming and glasses lead.

Plain HTML, CSS and JavaScript, with no build step. The server in `server/app.py` serves these files, so there is nothing to install.

| File | What it does |
|---|---|
| `index.html` + `dashboard.js` | Streamer dashboard at `/`. Shows raw and blurred video side by side, the category toggles, the blur-strength slider, live status (camera connected, fps, p50/p95 latency, fail-closed count) and stream start/stop with a health readout. |
| `relay.html` + `relay.js` | Camera relay at `/relay`. Open it on a phone, or on this laptop, to send the camera to the server. This is the phone-camera fallback and the first version of the phone app (see `phone_app/README.md`). |
| `app.css` | Shared dark styling. One column on phones, side by side on wider screens. |
| `manifest.webmanifest`, `sw.js`, `register-sw.js`, `icons/` | Let the pages be **installed as an app** (Add to Home Screen on a phone, Install in desktop Chrome or Edge). The service worker only caches the page files, never video or status. |

Not built yet: **tap-to-unblur.** It needs track IDs from `detectors/faces.py` (the faces and tracking lead's work). Once those exist, a tap on the blurred preview will send the tap position to the server, which will toggle that track ID.
