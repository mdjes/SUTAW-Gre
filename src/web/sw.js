// The only job: a readable page when the panel cannot be reached. Nothing of the panel is ever cached.
const OFFLINE = '<!DOCTYPE html><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>SUTAW Tunnel</title>' +
  '<body style="margin:0;min-height:100vh;display:grid;place-content:center;gap:14px;text-align:center;padding:24px;background:#090e17;color:#f1f5f9;font:16px/1.8 system-ui">' +
  '<h1 style="margin:0;font-size:20px">SUTAW Tunnel</h1><p dir="rtl" style="margin:0">ارتباط با پنل برقرار نیست.</p><p style="margin:0;color:#94a3b8">The panel cannot be reached.</p><a href="./" style="color:#38bdf8">دوباره · Retry</a>';
self.addEventListener("install", () => self.skipWaiting());
self.addEventListener("activate", (e) => e.waitUntil(self.clients.claim()));
self.addEventListener("fetch", (e) => {
  if (e.request.mode !== "navigate") return;
  e.respondWith(fetch(e.request).catch(() => new Response(OFFLINE, { headers: { "Content-Type": "text/html; charset=utf-8" } })));
});
