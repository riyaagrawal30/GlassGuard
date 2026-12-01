// Camera relay page. Owner: Streaming and glasses lead (Aryan).
// In plain words: wires the page's buttons to the shared camera sender in camera.js.

const $ = (id) => document.getElementById(id);

const camera = new GGCamera({
  video: $("video"),
  onStatus: (text, state) => {
    $("status").textContent = text;
    $("pill-conn").textContent = { good: "Sending", warn: "Paused", bad: "No camera" }[state] || "Not sending";
    $("pill-conn").dataset.state = state || "";
  },
  onFps: (fps) => { $("pill-fps").textContent = `${fps.toFixed(1)} fps`; },
});

$("start").addEventListener("click", async () => {
  const [short, fps] = $("quality").value.split(",").map(Number);
  if (await camera.start({ facing: $("facing").value, short, fps })) {
    $("start").disabled = true; $("stop").disabled = false;
  }
});
$("stop").addEventListener("click", () => {
  camera.stop();
  $("start").disabled = false; $("stop").disabled = true;
});
