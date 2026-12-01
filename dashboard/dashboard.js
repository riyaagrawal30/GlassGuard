// Dashboard logic. Owner: Streaming and glasses lead (Aryan).
// In plain words: show the two video feeds, ask the server for status twice a second,
// and send toggle / slider / start / stop changes back to it.

const $ = (id) => document.getElementById(id);
let settingsLoaded = false;

// The two previews: ask the server for the newest frame, show it, ask again (see preview.js).
new GGPreview({
  blurredImg: $("blurred"),
  rawImg: $("raw"),
  onInfo: ({ ageMs, status }) => status === "missing"
    ? setPill("pill-delay", "Preview: on hold (no camera frames)", "warn")   // the hold frame's age isn't lag
    : setPill("pill-delay", `Preview delay ${ageMs} ms`, ageMs > 500 ? "warn" : "good"),
});

// This computer's camera, sent from this same page (no background tab, so no browser slow-down).
const camera = new GGCamera({
  video: $("local-video"),
  onStatus: (text) => { $("cam-status").textContent = text; },
});
$("cam-start").addEventListener("click", async () => {
  const [short, fps] = $("cam-quality").value.split(",").map(Number);
  if (await camera.start({ facing: "user", short, fps })) { $("cam-start").disabled = true; $("cam-stop").disabled = false; }
});
$("cam-stop").addEventListener("click", () => {
  camera.stop(); $("cam-start").disabled = false; $("cam-stop").disabled = true;
});

async function api(path, body) {
  const res = await fetch(path, body === undefined ? {} : {
    method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(body),
  });
  return res.json();
}

function setPill(id, text, state) {
  const el = $(id);
  el.textContent = text;
  el.dataset.state = state || "";
}

async function refresh() {
  let s;
  try { s = await api("/api/status"); } catch { setPill("pill-input", "Server offline", "bad"); return; }

  const input = s.input, p = s.pipeline, st = s.stream;
  setPill("pill-input", input.connected ? "Camera: connected" : "Camera: none", input.connected ? "good" : "bad");
  $("no-input").hidden = input.connected;
  setPill("pill-fps", `${p.fps} fps`);
  setPill("pill-latency", `p50 ${p.latency_p50_ms ?? "–"} / p95 ${p.latency_p95_ms ?? "–"} ms`);
  setPill("pill-failclosed", `Fail-closed: ${p.fail_closed_total}`, p.fail_closed_total ? "warn" : "");
  const streamState = { live: "good", starting: "warn", error: "bad" }[st.state] || "";
  setPill("pill-stream", `Stream: ${st.state}`, streamState);

  $("p-frames").textContent = p.frames;
  $("p-last").textContent = p.last_status ? p.last_status + (p.last_reason ? ` (${p.last_reason})` : "") : "–";
  $("p-boxes").textContent = p.last_boxes;
  $("p-dropped").textContent = input.dropped;
  const reasons = Object.entries(p.fail_closed_by_reason);
  $("p-reasons").textContent = reasons.length ? reasons.map(([k, v]) => `${k}: ${v}`).join(", ") : "none";

  $("s-platform").textContent = st.platform || "–";
  $("s-url").textContent = st.rtmp_url || "not set";
  $("s-key").textContent = st.key_configured ? "set in .env ✓" : "missing in .env";
  let health = st.state;
  if (st.error) health += ` – ${st.error}`;
  if (st.state === "idle" && st.ffmpeg === false) health = "ffmpeg not installed (brew install ffmpeg)";
  if (st.frames_sent) health += ` – ${st.frames_sent} frames sent, ${st.hold_frames} hold`;
  $("s-health").textContent = health;
  $("s-log").textContent = (st.log || []).join("\n");

  if (!settingsLoaded) {  // fill the controls once from the server's current settings
    settingsLoaded = true;
    for (const box of document.querySelectorAll("[data-cat]")) box.checked = !!s.settings.enabled[box.dataset.cat];
    $("strength").value = s.settings.blur_strength;
    $("strength-val").textContent = s.settings.blur_strength;
  }
}

for (const box of document.querySelectorAll("[data-cat]")) {
  box.addEventListener("change", () => api("/api/settings", { enabled: { [box.dataset.cat]: box.checked } }));
}
$("strength").addEventListener("input", (e) => {
  $("strength-val").textContent = e.target.value;
  api("/api/settings", { blur_strength: Number(e.target.value) });
});
$("start").addEventListener("click", async () => {
  const testMode = $("test-mode").checked;
  if (!testMode && !confirm("Go LIVE publicly? Viewers will see the blurred stream.")) return;
  await api("/api/stream/start", { test_mode: testMode });
  refresh();
});
$("stop").addEventListener("click", async () => { await api("/api/stream/stop", {}); refresh(); });

refresh();
setInterval(refresh, 500);
