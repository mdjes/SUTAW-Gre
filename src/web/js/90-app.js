// ---------------- shell, routing, polling
const VIEWS = { home: Home, tunnels: Tunnels, tunnel: Tunnel, nodes: Nodes, topology: Topology, bench: Bench, incidents: Incidents, events: Events, usage: Usage, tools: Tools, cores: Cores, settings: Settings };
const MENU = [["نمای کلی", ["home", "topology"]], ["شبکه", ["tunnels", "nodes"]], ["تحلیل", ["incidents", "events", "bench", "tools", "usage"]], ["سیستم", ["cores", "settings"]]];
const link = (v) => h("a", { href: "#/" + (v === "home" ? "" : v), "data-v": v, title: VIEWS[v].title }, icon(v), h("span", null, VIEWS[v].title));
add($("nav"), MENU.map(([g, vs]) => [h("h4", null, g), vs.map(link)]));
add($("tabs"), [["home", "tunnels", "topology", "events"].map(link), h("button", { type: "button", id: "more-btn", onclick: () => openModal("بیشتر", h("nav.more", null, ["incidents", "nodes", "bench", "tools", "usage", "cores", "settings"].map((v) => { const a = link(v); a.addEventListener("click", closeModal); return a; }), h("button", { type: "button", onclick: logout }, icon("out"), h("span", null, "خروج")))) }, icon("more"), h("span", null, "بیشتر"))]);

function crumb(parts) {
  slot($("crumbs"), parts, () => parts.map(([t, href], i) => [i ? h("i", { "aria-hidden": "true" }, "/") : null, href ? h("a", { href }, t) : h("b", null, t)]));
}
function navigate() {
  const m = /^#\/(?:t\/(\d+)(?:\/(\w+))?|(\w+)(?:\/(\w+))?)?/.exec(location.hash) || [];
  const name = m[1] ? "tunnel" : m[3] !== "tunnel" && VIEWS[m[3]] ? m[3] : "home", keep = S.view === "tunnel" && name === "tunnel";
  if (S.view && VIEWS[S.view].destroy) VIEWS[S.view].destroy();
  $("tip").classList.add("hidden");
  S.view = name;
  const root = $("view");
  root.replaceChildren(); root.className = "v-" + name;
  VIEWS[name].build(root, m[1] ? +m[1] : +m[4] || undefined, m[2] || m[4] || "");
  crumb([[VIEWS[name].title]]);
  const cur = name === "tunnel" ? "tunnels" : name;
  document.querySelectorAll("#nav a,#tabs a").forEach((a) => { if (a.dataset.v === cur) a.setAttribute("aria-current", "page"); else a.removeAttribute("aria-current"); });
  $("more-btn").classList.toggle("on", ["incidents", "nodes", "bench", "tools", "usage", "cores", "settings"].includes(cur));
  if (!keep) scrollTo(0, 0);
  if (S.state) VIEWS[name].update(S.state);
}
function renderSide(s) {
  const v = s.server;
  slot($("side-server"), [v.public_ip, v.role, v.version, v.service, v.latest], () => [h("span.state." + (v.service === "active" ? "online" : "down"), null, v.service === "active" ? "سرویس فعال" : "سرویس متوقف"), mono(v.public_ip), h("span.hint", null, "نسخه ", ltr(v.version || "—"), v.latest && newer(v.latest, v.version) ? h("a", { href: "#/settings" }, " آپدیت هست") : null), h("span.hint", null, "ساخته‌ی MDJE")]);
  const bad = s.tunnels.filter(isDown).length;
  document.title = (bad ? "(" + bad + " قطع) " : "") + "SUTAW Tunnel";
}
function renderBell() {
  const n = (S.events || []).filter((e) => e.id > S.seen && e.level !== "info").length;
  $("bell-n").textContent = n > 9 ? "9+" : n; $("bell-n").classList.toggle("hidden", !n);
}
$("bell-btn").addEventListener("click", () => {
  const ev = (S.events || []).slice(0, 25);
  openModal("اعلان‌ها", ev.length ? eventList(ev) : h("div.empty", null, "اعلانی نیست."), h("div.actions", null, h("a.btn", { href: "#/events", onclick: closeModal }, "همه‌ی رویدادها")));
  if (ev.length) { S.seen = ev[0].id; pref("seen", String(S.seen)); } renderBell();
});

// ---------------- search and commands
function palette() {
  if (!S.state) return;
  const ts = S.state.tunnels, go = (x) => () => { location.hash = x; };
  const items = [...Object.keys(VIEWS).filter((v) => v !== "tunnel").map((v) => [VIEWS[v].title, "صفحه", go("#/" + (v === "home" ? "" : v))]), ...ts.flatMap((t) => [[tname(t), P(t.type).name + " · " + t.peer, go("#/t/" + t.id)], ["تست کامل " + tname(t), "فرمان", () => { Tunnel.autotest = true; location.hash = "#/t/" + t.id + "/diag"; }], ["تست پروتکل‌ها روی " + tname(t), "فرمان", go("#/bench/" + t.id)]]),
    ...(can("admin") ? [["افزودن سرور", "فرمان", addModal]] : []), ["تغییر حالت روشن و تاریک", "فرمان", toggleTheme], [LANG === "fa" ? "English" : "فارسی", "فرمان", () => setLang(LANG === "fa" ? "en" : "fa")], ["خروج", "فرمان", logout]];
  let at = 0, shown = [];
  const list = h("div.pal", { role: "listbox" }), q = h("input", { type: "search", placeholder: "نام تانل، آی‌پی، صفحه یا فرمان", "aria-label": "جستجو", oninput: () => { at = 0; draw(); }, onkeydown: (e) => {
    if (e.key === "ArrowDown" || e.key === "ArrowUp") { e.preventDefault(); at = (at + (e.key === "ArrowDown" ? 1 : -1) + shown.length) % (shown.length || 1); draw(); }
    if (e.key === "Enter" && shown[at]) { e.preventDefault(); closeModal(); shown[at][2](); } } });
  const draw = () => {
    const v = q.value.trim().toLowerCase(); shown = items.filter((i) => !v || (i[0] + " " + i[1]).toLowerCase().includes(v)).slice(0, 9);
    list.replaceChildren(...shown.map((i, n) => h("button", { type: "button", role: "option", "aria-selected": String(n === at), onclick: () => { closeModal(); i[2](); } }, h("span", null, i[0]), h("small", null, i[1]))));
    if (!shown.length) list.append(h("div.empty", null, "چیزی پیدا نشد."));
  };
  openModal("جستجو و فرمان", q, list); draw(); q.focus();
}
$("find-btn").addEventListener("click", palette);
// Installable on a phone. Browsers allow it only with a trusted certificate; with the self-signed one this does nothing.
if ("serviceWorker" in navigator) navigator.serviceWorker.register("sw.js").catch(() => {});
document.querySelectorAll("[data-lang]").forEach((b) => { b.textContent = LANG === "fa" ? "English" : "فارسی"; if (b.classList.contains("lang")) b.textContent = LANG === "fa" ? "EN" : "فا"; b.setAttribute("lang", LANG === "fa" ? "en" : "fa"); b.addEventListener("click", () => setLang(LANG === "fa" ? "en" : "fa")); });
document.addEventListener("keydown", (e) => { if ((e.ctrlKey || e.metaKey) && e.code === "KeyK") { e.preventDefault(); palette(); } });

// ---------------- data
let lost = 0, evAt = 0;
async function refresh() {
  try {
    const s = await api("GET", "state");
    lost = 0; $("stale").classList.add("hidden");
    // After an update the page itself is old.
    if (S.state && S.state.server.version && s.server.version && s.server.version !== S.state.server.version) return location.reload();
    S.state = s;
    if (Date.now() > evAt) { evAt = Date.now() + 6000; try { S.events = (await api("GET", "events")).events; } catch (e) { evAt = 0; } if (!S.seen && S.events && S.events[0] && pref("seen") == null) { S.seen = S.events[0].id; pref("seen", String(S.seen)); } renderBell(); }
    renderSide(s);
    VIEWS[S.view].update(s);
  } catch (e) {
    if (e.net) { lost = lost || Date.now(); $("stale").textContent = "ارتباط با پنل قطع است؛ اطلاعات این صفحه مال " + (S.state ? when(S.state.now) : "قبل") + " است."; $("stale").classList.remove("hidden"); }
    else if (!e.auth) console.error(e);
  }
}
function loop() { clearTimeout(S.timer); S.timer = setTimeout(async () => { if (!document.hidden) await refresh(); if (S.timer) loop(); }, 3000); }
function showLogin() {
  clearTimeout(S.timer); S.timer = null; S.state = null;
  $("modal").classList.add("hidden"); $("app").classList.add("hidden"); $("login").classList.remove("hidden"); $("lp").focus();
}
async function showApp() {
  $("login").classList.add("hidden"); $("app").classList.remove("hidden");
  try { S.me = await api("GET", "me"); } catch (e) { if (e.auth) return; }
  try { S.proto = Object.fromEntries((await api("GET", "protocols")).protocols.map((p) => [p.id, p])); } catch (e) { if (e.auth) return; }
  navigate(); await refresh(); loop();
}
function logout() { api("POST", "logout", {}).catch(() => {}).then(showLogin); }
function toggleTheme() {
  const root = document.documentElement;
  root.dataset.theme = root.dataset.theme === "light" ? "dark" : "light"; pref("theme", root.dataset.theme);
}
$("login-form").addEventListener("submit", async (e) => {
  e.preventDefault();
  const ask = (on) => { $("lc-box").classList.toggle("hidden", !on); $("lc").required = on; if (!on) $("lc").value = ""; };
  $("login-err").textContent = ""; $("login-btn").disabled = true;
  try {
    const r = await fetch("api/login", { method: "POST", headers: { "Content-Type": "application/json" }, credentials: "same-origin", body: JSON.stringify({ user: $("lu").value, password: $("lp").value, code: $("lc").value.trim(), remember: $("lr").checked }) });
    const why = r.ok ? "" : (await r.json().catch(() => ({}))).error;
    if (why === "otp") { ask(true); $("lc").focus(); $("login-btn").disabled = false; return; }
    if (why === "otp wrong") { $("lc").value = ""; $("lc").focus(); throw new Error("کد دومرحله‌ای درست نیست یا قبلاً استفاده شده است."); }
    if (!r.ok) throw new Error(r.status === 429 ? "تلاش زیاد بود؛ ۵ دقیقه صبر کنید." : "نام کاربری یا رمز عبور درست نیست.");
    // Ask the browser to keep the password too. Only some browsers can, and none on a certificate they do not trust.
    if ($("lr").checked && window.PasswordCredential) navigator.credentials.store(new PasswordCredential({ id: $("lu").value, password: $("lp").value })).catch(() => {});
    pref("remember", $("lr").checked ? "" : "no");
    $("lp").value = ""; if ($("lp").type === "text") $("lp-show").click(); ask(false); await showApp();
  } catch (x) { $("login-err").textContent = x instanceof TypeError ? "ارتباط با پنل برقرار نشد." : x.message; }
  $("login-btn").disabled = false;
});
$("logout-btn").addEventListener("click", logout);
$("lp-show").addEventListener("click", (e) => { const on = $("lp").type === "password"; $("lp").type = on ? "text" : "password"; e.currentTarget.textContent = on ? "پنهان" : "نمایش"; e.currentTarget.setAttribute("aria-pressed", String(on)); });
$("theme-btn").addEventListener("click", toggleTheme);
$("side-btn").addEventListener("click", () => { const on = $("app").classList.toggle("slim"); pref("slim", on ? "1" : ""); });
document.documentElement.dataset.theme = pref("theme") === "light" ? "light" : "dark";
if (pref("slim")) $("app").classList.add("slim");
S.seen = +(pref("seen") || 0);
$("lr").checked = pref("remember") !== "no";
addEventListener("hashchange", () => { if (S.state || S.timer) navigate(); });
document.addEventListener("visibilitychange", () => { if (!document.hidden && S.timer) refresh(); });
fetch("api/session", { credentials: "same-origin" }).then((r) => r.json()).then((j) => j.ok ? showApp() : showLogin()).catch(showLogin);
