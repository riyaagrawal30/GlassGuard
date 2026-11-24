// Turns on the service worker (sw.js) so the pages can be installed as a phone or desktop app. Owner: Aryan.
if ("serviceWorker" in navigator) {
  navigator.serviceWorker.register("/sw.js").catch(() => { /* not fatal: the pages still work as a website */ });
}
