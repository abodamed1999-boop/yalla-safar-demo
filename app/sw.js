const CACHE = "yalla-safar-v7-4";
const SHELL = ["./", "./index.html", "./config.js", "./manifest.webmanifest", "./icon.svg"];
self.addEventListener("install", (e) => { e.waitUntil(caches.open(CACHE).then((c) => c.addAll(SHELL)).then(() => self.skipWaiting())); });
self.addEventListener("activate", (e) => { e.waitUntil(caches.keys().then((ks) => Promise.all(ks.filter((k) => k !== CACHE).map((k) => caches.delete(k)))).then(() => self.clients.claim())); });
self.addEventListener("fetch", (e) => {
  const url = new URL(e.request.url);
  // Network-only for APIs / maps data
  if (url.hostname.includes("supabase.co") || url.hostname.includes("openstreetmap.org") && url.pathname.includes("search") || url.hostname.includes("router.project-osrm.org") || url.hostname.includes("nominatim")) return;
  if (e.request.method !== "GET") return;
  e.respondWith(caches.match(e.request).then((hit) => {
    const net = fetch(e.request).then((res) => { if (res.ok && url.origin === self.location.origin) { const cl = res.clone(); caches.open(CACHE).then((c) => c.put(e.request, cl)); } return res; }).catch(() => hit);
    return hit || net;
  }));
});
