// ---------------- helpers
const $ = (id) => document.getElementById(id);
const fa = new Intl.NumberFormat(LOCALE);
const S = { state: null, timer: null, view: "", proto: {}, seen: 0 };

// h("div.card", {onclick}, child, "text") - text is always inserted as text, never as HTML.
function h(spec, props, ...kids) {
  const [tag, ...cls] = spec.split(".");
  const e = document.createElement(tag || "div");
  if (cls.length) e.className = cls.join(" ");
  for (const k in props || {}) {
    const v = props[k];
    if (v == null || v === false) continue;
    if (k.startsWith("on")) e.addEventListener(k.slice(2), v);
    else if (k in e && k !== "list" && typeof v !== "string") e[k] = v;
    else e.setAttribute(k, v === true ? "" : v);
  }
  add(e, kids);
  return e;
}
function add(e, kids) {
  for (const k of kids.flat(Infinity)) if (k != null && k !== false) e.append(k instanceof Node ? k : document.createTextNode(k));
  return e;
}
function svg(tag, attrs, ...kids) {
  const e = document.createElementNS("http://www.w3.org/2000/svg", tag);
  for (const k in attrs) if (attrs[k] != null) e.setAttribute(k, attrs[k]);
  return add(e, kids);
}
const icon = (n) => { const s = svg("svg", { class: "ic" }); s.append(svg("use", { href: "#i-" + n })); return s; };
// Rebuild a part of the page only when the data it shows has changed.
function slot(node, data, build) {
  const sig = JSON.stringify(data);
  if (node._sig === sig) return;
  node._sig = sig;
  node.replaceChildren();
  add(node, [build()]);
}

const errors = [
  [/^forbidden$/, () => "سطح دسترسی شما برای این کار کافی نیست"],
  [/overlaps between tunnel/, (m) => "پورت با تانل دیگری تداخل دارد: " + m],
  [/is reserved \(SSH/, (m) => "این پورت برای SSH، پنل یا استثناها رزرو است: " + m],
  [/already exists/, () => "برای این آی‌پی از قبل تانل وجود دارد"],
  [/Only one tunnel can forward/, () => "فقط یک تانل می‌تواند «همه‌ی پورت‌ها» را بفرستد"],
  [/Invalid ports|invalid ports/, () => "فرمت پورت‌ها درست نیست"],
  [/Invalid Foreign IPv4|invalid foreign IP/, () => "آی‌پی سرور خارج معتبر نیست"],
  [/kernel does not support/, () => "کرنل این سرور از این نوع تانل پشتیبانی نمی‌کند"],
  [/GOST could not be downloaded/, () => "فایل GOST از گیت‌هاب دانلود نشد. فایل را روی سرور کپی کنید و دستور mdtun carrier-install را با مسیر فایل بزنید"],
  [/OpenVPN could not be installed/, () => "OpenVPN نصب نشد؛ دستور apt-get install openvpn را روی سرور بزنید"],
  [/^no answer$/, () => "جواب نداد؛ این پروتکل در مسیر باز نیست"],
  [/Port (\d+) is used/, (m) => "پورت را برنامه‌ی دیگری گرفته است: " + m],
  [/WireGuard tools could not/, () => "ابزار WireGuard نصب نشد؛ دستور apt-get install wireguard-tools را روی سرور بزنید"],
  [/has no token yet/, () => "اول دستور اتصال را یک بار روی سرور مقابل اجرا کنید"],
  [/Another SUTAW|Deployment busy/, () => "عملیات دیگری در حال انجام است؛ چند ثانیه دیگر دوباره بزنید"],
  [/Invalid name/, () => "نام معتبر نیست (حداکثر ۴۰ حرف، بدون علامت خاص)"]
];
function trErr(m) {
  for (const [re, f] of errors) if (re.test(m)) return f(m);
  return m || "خطای ناشناخته";
}
async function api(method, path, body) {
  const opt = { method, headers: { "X-SUTAW": "1" }, credentials: "same-origin" };
  if (body !== undefined) { opt.headers["Content-Type"] = "application/json"; opt.body = JSON.stringify(body); }
  let r;
  try { r = await fetch("api/" + path, opt); } catch (e) { throw Object.assign(new Error("ارتباط با پنل قطع است"), { net: true }); }
  const j = await r.json().catch(() => ({}));
  if (r.status === 401) { showLogin(); throw Object.assign(new Error("دوباره وارد شوید"), { auth: true }); }
  if (!r.ok || j.ok === false) throw new Error(trErr(j.error || "خطا " + r.status));
  return j;
}
function toast(msg, kind) {
  const t = h("div.toast" + (kind ? "." + kind : ""), null, msg);
  $("toasts").append(t);
  setTimeout(() => t.remove(), kind === "err" ? 7000 : 3500);
}
// Runs an action from a button: disables it, shows errors, refreshes.
async function act(btn, fn, done) {
  btn.disabled = true;
  try { const r = await fn(); if (done) toast(done); await refresh(); return r; }
  catch (e) { toast(e.message, "err"); }
  finally { btn.disabled = false; }
}
const button = (label, cls, fn) => h("button.btn" + (cls ? "." + cls : ""), { type: "button", onclick: (e) => fn(e.currentTarget) }, label);
const ltr = (t) => h("bdi.ltr", null, t);
const mono = (t) => h("bdi.mono", null, t);

function rate(b) {
  if (b == null) return "—";
  if (b >= 1e9) return (b / 1e9).toFixed(2) + " Gb/s";
  if (b >= 1e6) return (b / 1e6).toFixed(1) + " Mb/s";
  if (b >= 1e3) return (b / 1e3).toFixed(b < 1e4 ? 1 : 0) + " Kb/s";
  return Math.round(b) + " b/s";
}
// Decimal units, like the traffic quotas of hosting providers.
function bytes(b) {
  if (b == null) return "—";
  const u = ["B", "KB", "MB", "GB", "TB"];
  let i = 0;
  while (b >= 1000 && i < 4) { b /= 1000; i++; }
  return (i && b < 100 ? b.toFixed(1) : Math.round(b)) + " " + u[i];
}
function dur(s) {
  s = Math.max(0, Math.round(s));
  if (s < 60) return fa.format(s) + " ثانیه";
  if (s < 3600) return fa.format(Math.floor(s / 60)) + " دقیقه";
  if (s < 86400) return fa.format(Math.floor(s / 3600)) + " ساعت" + (s % 3600 >= 60 ? " و " + fa.format(Math.floor(s % 3600 / 60)) + " دقیقه" : "");
  return fa.format(Math.floor(s / 86400)) + " روز";
}
const fmtTime = new Intl.DateTimeFormat(LOCALE, { hour: "2-digit", minute: "2-digit" });
const fmtDay = new Intl.DateTimeFormat(LOCALE, { day: "numeric", month: "long" });
const fmtShort = new Intl.DateTimeFormat(LOCALE, { day: "numeric", month: "numeric" });
const when = (t) => { const d = new Date(t * 1000); return d.toDateString() === new Date().toDateString() ? "امروز " + fmtTime.format(d) : fmtDay.format(d) + "، " + fmtTime.format(d); };
const newer = (a, b) => { const x = String(a || 0).split("."), y = String(b || 0).split("."); for (let i = 0; i < 3; i++) if (+(x[i] || 0) !== +(y[i] || 0)) return +(x[i] || 0) > +(y[i] || 0); return false; };
const last = (a) => (a && a.length ? a[a.length - 1] : null);
const pct = (v) => v == null ? "—" : (v >= 99.995 ? "100" : v.toFixed(v > 99 ? 2 : 1)) + "%";

function copyText(txt) {
  const fallback = () => {
    const ta = h("textarea"); ta.value = txt; ta.style.cssText = "position:fixed;opacity:0";
    document.body.append(ta); ta.select(); document.execCommand("copy"); ta.remove();
  };
  (navigator.clipboard ? navigator.clipboard.writeText(txt).catch(fallback) : Promise.resolve(fallback())).then(() => toast("کپی شد"));
}
const cmdBox = (txt) => h("div.cmd", null, h("code", null, txt), button("کپی", "primary", () => copyText(txt)));

// ---------------- modal
let modalFocus = null;
function openModal(title, ...body) {
  modalFocus = document.activeElement;
  $("modal-title").textContent = title;
  $("modal-body").replaceChildren();
  $("modal").querySelector(".modal-card").classList.remove("wide");
  add($("modal-body"), body);
  $("modal").classList.remove("hidden");
  const f = $("modal-body").querySelector("input,select,button");
  (f || $("modal-close")).focus();
}
function closeModal() { $("modal").classList.add("hidden"); if (modalFocus) modalFocus.focus(); }
$("modal-close").addEventListener("click", closeModal);
$("modal").addEventListener("mousedown", (e) => { if (e.target === $("modal")) closeModal(); });
document.addEventListener("keydown", (e) => {
  if ($("modal").classList.contains("hidden")) return;
  if (e.key === "Escape") closeModal();
  if (e.key === "Tab") {
    const f = [...$("modal").querySelectorAll("button,input,select,a")].filter((x) => !x.disabled && x.offsetParent);
    if (e.shiftKey && document.activeElement === f[0]) { e.preventDefault(); f[f.length - 1].focus(); }
    else if (!e.shiftKey && document.activeElement === f[f.length - 1]) { e.preventDefault(); f[0].focus(); }
  }
});
function confirmBox(title, text, label, fn) {
  const ok = button(label, "primary", async (b) => { if (await act(b, async () => { await fn(); return true; })) closeModal(); });
  openModal(title, h("div.form", null, h("p", null, text), h("div.actions", null, ok, button("انصراف", "", closeModal))));
  ok.focus();
}

// ---------------- tooltip
function tip(node, build) {
  node.addEventListener("pointermove", (e) => {
    const t = $("tip");
    t.replaceChildren(); add(t, [build()]);
    t.classList.remove("hidden");
    t.style.left = Math.max(8, Math.min(e.clientX + 14, innerWidth - t.offsetWidth - 8)) + "px";
    t.style.top = Math.max(8, e.clientY - t.offsetHeight - 12) + "px";
  });
  node.addEventListener("pointerleave", () => $("tip").classList.add("hidden"));
}
// Small per-browser choices: theme, table view, positions. Never secrets.
function pref(key, value) {
  try { if (value === undefined) return localStorage.getItem("sutaw." + key); localStorage.setItem("sutaw." + key, value); } catch (e) { /* private mode */ }
  return null;
}
