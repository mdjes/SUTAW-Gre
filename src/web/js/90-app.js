// ---------------- shell, routing, polling
const VIEWS = { home: Home, events: Events, usage: Usage, settings: Settings, tunnel: Tunnel };
function navigate() {
  const m = /^#\/(?:t\/(\d+)|(\w+))?/.exec(location.hash) || [];
  const name = m[1] ? "tunnel" : VIEWS[m[2]] ? m[2] : "home";
  if (S.view && VIEWS[S.view].destroy) VIEWS[S.view].destroy();
  $("tip").classList.add("hidden");
  S.view = name;
  const root = $("view");
  root.replaceChildren();
  VIEWS[name].build(root, m[1] ? +m[1] : undefined);
  document.querySelectorAll("#nav a").forEach((a) => {
    if (a.dataset.v === (name === "tunnel" ? "home" : name)) a.setAttribute("aria-current", "page"); else a.removeAttribute("aria-current");
  });
  scrollTo(0, 0);
  if (S.state) VIEWS[name].update(S.state);
}
function renderSide(s) {
  const v = s.server;
  slot($("side-server"), [v.hostname, v.public_ip, v.role, v.version, Math.floor(v.uptime / 600), v.service], () => h("dl", null,
    h("dt", null, "سرور"), h("dd", null, ltr(v.hostname || "—")), h("dt", null, v.role === "iran" ? "ایران" : "خارج"), h("dd", null, mono(v.public_ip)),
    h("dt", null, "نسخه"), h("dd", null, ltr(v.version || "—")), h("dt", null, "روشن"), h("dd", null, v.uptime ? dur(v.uptime) : "—")));
  const bad = s.tunnels.filter((t) => t.status === "no-reply" || t.status === "down").length;
  document.title = (bad ? "(" + bad + " قطع) " : "") + "SUTAW-Gre";
}
let offline = false;
async function refresh() {
  try {
    const s = await api("GET", "state");
    if (offline) { offline = false; toast("ارتباط با پنل برقرار شد"); }
    // After an update the page itself is old.
    if (S.state && S.state.server.version && s.server.version && s.server.version !== S.state.server.version) return location.reload();
    S.state = s;
    renderSide(s);
    VIEWS[S.view].update(s);
  } catch (e) {
    if (e.net && !offline) { offline = true; toast("ارتباط با پنل قطع شد؛ دوباره تلاش می‌کنم", "err"); }
    else if (!e.net && !e.auth) console.error(e);
  }
}
function loop() { clearTimeout(S.timer); S.timer = setTimeout(async () => { if (!document.hidden) await refresh(); if (S.timer) loop(); }, 3000); }
function showLogin() {
  clearTimeout(S.timer); S.timer = null; S.state = null;
  $("modal").classList.add("hidden"); $("app").classList.add("hidden"); $("login").classList.remove("hidden"); $("lp").focus();
}
async function showApp() {
  $("login").classList.add("hidden"); $("app").classList.remove("hidden");
  if (!S.view) navigate(); else if (S.view === "tunnel") navigate();
  await refresh(); loop();
}
$("login-form").addEventListener("submit", async (e) => {
  e.preventDefault();
  $("login-err").textContent = ""; $("login-btn").disabled = true;
  try {
    const r = await fetch("api/login", { method: "POST", headers: { "Content-Type": "application/json" }, credentials: "same-origin", body: JSON.stringify({ user: $("lu").value, password: $("lp").value }) });
    if (!r.ok) throw new Error(r.status === 429 ? "تلاش زیاد بود؛ ۵ دقیقه صبر کنید." : "نام کاربری یا رمز عبور درست نیست.");
    $("lp").value = ""; await showApp();
  } catch (x) { $("login-err").textContent = x instanceof TypeError ? "ارتباط با پنل برقرار نشد." : x.message; }
  $("login-btn").disabled = false;
});
$("logout-btn").addEventListener("click", () => api("POST", "logout", {}).catch(() => {}).then(showLogin));
$("theme-btn").addEventListener("click", () => {
  const root = document.documentElement, dark = root.dataset.theme ? root.dataset.theme === "dark" : matchMedia("(prefers-color-scheme: dark)").matches;
  root.dataset.theme = dark ? "light" : "dark";
  try { localStorage.setItem("theme", root.dataset.theme); } catch (e) { /* private mode */ }
});
try { const t = localStorage.getItem("theme"); if (t) document.documentElement.dataset.theme = t; } catch (e) { /* private mode */ }
addEventListener("hashchange", navigate);
document.addEventListener("visibilitychange", () => { if (!document.hidden && S.timer) refresh(); });
fetch("api/session", { credentials: "same-origin" }).then((r) => r.json()).then((j) => j.ok ? showApp() : showLogin()).catch(showLogin);
