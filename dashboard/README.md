# dashboard/

Web frontend served by the backend: side-by-side raw and blurred preview, category toggles, blur strength, live status, tap-to-unblur.

Owner: Streaming and glasses lead.

Plain HTML, CSS and JavaScript, with no build step. The server in `server/app.py` serves these files, so there is nothing to install.

| File | What it does |
|---|---|
| `index.html` + `dashboard.js` | Streamer dashboard at `/`. Shows raw and blurred video side by side, the category toggles, the blur-strength slider, live status (camera connected, fps, p50/p95 latency, **preview delay**, fail-closed count) and stream start/stop. Also has a **"Start this computer's camera"** button, so a laptop only needs this one tab. |
| `preview.js` | Shows the two previews. It asks the server for the newest frame, shows it, then asks again, so a slow connection lowers the frame rate instead of adding delay. |
| `camera.js` | Shared camera sender, used by the dashboard and the relay page: camera → JPEG → WebSocket (or HTTP if the WebSocket is refused). At most 2 frames are ever unanswered. |
| `relay.html` + `relay.js` | Browser camera page at `/relay`, for phones without the iPhone app. |
| `app.css` | Shared dark styling. One column on phones, side by side on wider screens. |
| `manifest.webmanifest`, `sw.js`, `register-sw.js`, `icons/` | Let the pages be installed as a web app. The service worker only caches the page files, never video or status. |

**Why "keep the page in front".** Browsers slow a background tab down to about one timer tick per second. A camera page sitting in a background tab therefore sends about 1 frame per second, which looks like huge lag. Use the dashboard's own camera button on a laptop, or the iPhone app on a phone.

**Recordings tab.** It turns saving on and off, lists saved recordings, and has Download (blurred / original) and Delete for each. Recordings are deleted after 14 days. The list and downloads only work when the dashboard is open on the laptop itself.

**After updating the code,** if the dashboard looks old, press Cmd+Shift+R once. The server now tells browsers to always check for newer files, so after that one refresh it updates by itself.

Not built yet: **tap-to-unblur.** It needs track IDs from `detectors/faces.py` (the faces and tracking lead's work).
