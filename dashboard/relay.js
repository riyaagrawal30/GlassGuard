// Camera relay logic. Owner: Streaming and glasses lead (Aryan).
// In plain words: open the camera, and several times a second take a snapshot,
// squeeze it into a JPEG, and send it to the server over a WebSocket.
// If the WebSocket cannot connect (some iPhones refuse it with a self-made
// certificate), fall back to plain HTTP POSTs to /api/ingest. Same frames, same server.
// Nothing is saved on the phone or the server.

const $ = (id) => document.getElementById(id);
const video = $("video"), canvas = $("canvas"), ctx = canvas.getContext("2d");

let stream = null, ws = null, mode = null, running = false;
let inFlight = 0, sentTimes = [], wakeLock = null, timer = null;
const MAX_IN_FLIGHT = 2;   // do not queue up frames if the network is slow; send fresh ones instead

function status(text, pill, state) {
  $("status").textContent = text;
  if (pill) { $("pill-conn").textContent = pill; $("pill-conn").dataset.state = state || ""; }
}

async function start() {
  if (!navigator.mediaDevices?.getUserMedia) {
    status("This page needs HTTPS to use the camera. Start the server with --lan and open the https:// address.",
           "No camera", "bad");
    return;
  }
  const [short, fps] = $("quality").value.split(",").map(Number);
  try {
    stream = await navigator.mediaDevices.getUserMedia({
      audio: false,
      video: { facingMode: $("facing").value, height: { ideal: short }, width: { ideal: Math.round(short * 16 / 9) },
               frameRate: { ideal: fps } },
    });
  } catch (err) {
    status(`Camera blocked: ${err.message}. Allow camera access for this site and try again.`, "No camera", "bad");
    return;
  }
  video.srcObject = stream;
  await video.play();
  running = true;
  $("start").disabled = true; $("stop").disabled = false;
  try { wakeLock = await navigator.wakeLock?.request("screen"); } catch {}  // keep the screen on

  await connect();
  timer = setInterval(sendFrame, 1000 / fps);
}

function connect() {
  return new Promise((resolve) => {
    const url = `${location.protocol === "https:" ? "wss" : "ws"}://${location.host}/ws/ingest`;
    let settled = false;
    const useHttp = () => {
      if (settled) return; settled = true;
      mode = "http"; status("Sending over HTTP (WebSocket was refused).", "Sending (HTTP)", "good"); resolve();
    };
    try { ws = new WebSocket(url); } catch { return useHttp(); }
    ws.binaryType = "arraybuffer";
    const giveUp = setTimeout(useHttp, 3000);
    ws.onopen = () => {
      clearTimeout(giveUp); settled = true; mode = "ws";
      status("Sending to GlassGuard.", "Sending (WebSocket)", "good"); resolve();
    };
    ws.onmessage = () => { inFlight = Math.max(0, inFlight - 1); };   // server says "ok" per frame
    ws.onerror = () => { clearTimeout(giveUp); useHttp(); };
    ws.onclose = () => {
      if (running && mode === "ws") { status("Connection lost, reconnecting…", "Reconnecting", "warn"); inFlight = 0; setTimeout(connect, 1000); }
    };
  });
}

function sendFrame() {
  if (!running || inFlight >= MAX_IN_FLIGHT || !video.videoWidth) return;
  const [short] = $("quality").value.split(",").map(Number);
  const vw = video.videoWidth, vh = video.videoHeight;
  const scale = Math.min(1, short / Math.min(vw, vh));
  canvas.width = Math.round(vw * scale); canvas.height = Math.round(vh * scale);
  ctx.drawImage(video, 0, 0, canvas.width, canvas.height);
  inFlight++;
  canvas.toBlob(async (blob) => {
    if (!blob || !running) { inFlight--; return; }
    try {
      if (mode === "ws" && ws?.readyState === WebSocket.OPEN) {
        ws.send(await blob.arrayBuffer());
      } else if (mode === "http") {
        await fetch("/api/ingest", { method: "POST", body: blob, headers: { "Content-Type": "image/jpeg" } });
        inFlight--;
      } else { inFlight--; return; }
      countSent();
    } catch { inFlight = Math.max(0, inFlight - 1); }
  }, "image/jpeg", 0.75);
}

function countSent() {
  const now = performance.now();
  sentTimes.push(now);
  sentTimes = sentTimes.filter((t) => now - t < 2000);
  $("pill-fps").textContent = `${(sentTimes.length / 2).toFixed(1)} fps`;
}

function stop() {
  running = false;
  clearInterval(timer);
  ws?.close(); ws = null; mode = null; inFlight = 0;
  stream?.getTracks().forEach((t) => t.stop()); stream = null;
  video.srcObject = null;
  wakeLock?.release?.(); wakeLock = null;
  $("start").disabled = false; $("stop").disabled = true;
  $("pill-fps").textContent = "0 fps";
  status("Stopped. The stream shows a blurred hold frame until you start again.", "Not sending", "");
}

$("start").addEventListener("click", start);
$("stop").addEventListener("click", stop);
