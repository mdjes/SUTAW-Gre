// ---------------- shared parts
const STATUS = { online: "سالم", degraded: "دارای اختلال", "no-reply": "قطع", down: "ساخته نشده", disabled: "متوقف", checking: "در حال بررسی", switching: "در حال تغییر" };
const P = (id) => S.proto[id] || { id, name: id, net: "", enc: false, group: "kernel", level: "stable", fit: "", limit: "", deps: "", overhead: 0 };
const GROUPS = [["kernel", "کرنل", "بیشترین سرعت، بدون رمزنگاری"], ["encrypted", "رمزنگاری‌شده", "داده‌ها در مسیر رمز می‌شوند"], ["carrier", "داخل TLS، وب‌سوکت، QUIC و KCP", "WireGuard که GOST آن را حمل می‌کند"], ["reverse", "FRP و Rathole", "WireGuard که یک تانل معکوس آن را حمل می‌کند"], ["hysteria", "Hysteria 2", "WireGuard داخل QUIC با Hysteria 2"], ["stealth", "استتار", "ترافیک شبیه چیز دیگری دیده می‌شود"], ["emergency", "اضطراری", "برای وقتی که مسیرهای معمول فیلتر شده‌اند"], ["backhaul", "Backhaul", "پورت‌فوروارد با Multiplexing؛ آی‌پی داخلی و TUN ندارد"], ["backpack", "BackPack", "پورت‌فوروارد رمزنگاری‌شده؛ بر پایه‌ی BackPack از AminMGMT"]];
const POLICY = { balanced: "متعادل", speed: "بیشترین سرعت", latency: "کمترین تاخیر", stability: "بیشترین پایداری", secure: "فقط رمزنگاری‌شده" };
const netLabel = (p) => ({ gre: "IP 47", ipip: "IP 4", udp: "UDP", tcp: "TCP", icmp: "ICMP", dns: "DNS 53" })[p.net] || "";
const isIran = () => S.state.server.role === "iran";
const otherSide = () => isIran() ? "خارج" : "ایران";
// What the signed-in person may do; the server checks it again.
const ROLE = { viewer: "بیننده", operator: "اپراتور", admin: "مدیر", owner: "مالک" };
const can = (role) => Object.keys(ROLE).indexOf(S.me ? S.me.role : "viewer") >= Object.keys(ROLE).indexOf(role);
const tname = (t) => t.name || "تانل " + fa.format(t.id);
const isDown = (t) => t.status === "no-reply" || t.status === "down";
// What the measurements say, on top of the plain up/down state.
const look = (t) => t.status === "online" && t.health.score != null && t.health.score < 70 ? "degraded" : t.status;
const stateTag = (t) => h("span.state." + look(t), null, STATUS[look(t)]);
const ms = (v) => v == null ? "—" : (v < 10 ? v.toFixed(1) : Math.round(v)) + " ms";
const metric = (label, v, sub) => h("div.m", null, h("span", null, label), h("b", null, ltr(v)), sub ? h("small", null, sub) : null);
const panelCard = (title, side, ...body) => h("section.card", null, h("div.card-head", null, h("h2", null, title), side || null), body);
const pageHead = (title, ...acts) => h("div.page-head", null, h("h1", null, title), acts.length ? h("div.actions", null, acts) : null);
const protoTag = (id) => h("span.proto", null, P(id).enc ? icon("lock") : null, ltr(P(id).name));

function ring(score, size) {
  const r = 15.5, c = 2 * Math.PI * r, cls = score == null ? "none" : score >= 85 ? "ok" : score >= 60 ? "warn" : "bad";
  const e = svg("svg", { class: "ring " + cls + (size ? " " + size : ""), viewBox: "0 0 40 40", role: "img", "aria-label": "امتیاز سلامت " + (score == null ? "نامشخص" : score) },
    svg("circle", { cx: 20, cy: 20, r, class: "back" }), !score ? null : svg("circle", { cx: 20, cy: 20, r, class: "fill", "stroke-dasharray": c * (score || 0) / 100 + " " + c, transform: "rotate(-90 20 20)" }),
    svg("text", { x: 20, y: 24.3, "text-anchor": "middle" }, score == null ? "—" : String(score)));
  return e;
}
const PART = { loss: ["گم شدن بسته", "%"], jitter: ["نوسان تاخیر", " ms"], rtt: ["تاخیر بیشتر از معمول", " ms"], service: ["سرویس خاموش", ""], conntrack: ["پر شدن جدول اتصال‌ها", "%"], cpu: ["پردازنده‌ی پر", "%"], mtu: ["بسته‌ی بزرگ رد نمی‌شود", ""] };
const healthWhy = (t) => t.health.parts.length ? t.health.parts.map((p) => h("div.why", null, h("span", null, PART[p.key][0], " ", p.key === "mtu" ? null : ltr(p.value + PART[p.key][1])), h("b", null, ltr("−" + p.points))))
  : [h("p.hint", null, t.health.score == null ? "هنوز داده‌ی کافی نیست." : t.health.score === 0 ? "تانل جواب نمی‌دهد." : "هیچ مشکلی اندازه‌گیری نشده است.")];

const isForward = (id) => ["backhaul", "backpack", "reality"].includes(P(id).kind);
// One direction of the wire. The dashes run faster the more traffic there is.
function lane(cls, bits) {
  const i = h("i.lane." + cls);
  i.style.setProperty("--dur", Math.max(0.45, Math.min(2.8, 3 - Math.log10(Math.max(10, bits || 0)) / 3)).toFixed(2) + "s");
  return i;
}
// The two servers and the tunnel between them, drawn with Iran on the left.
function route(t) {
  let iran = isIran() ? t.local_tun : t.peer_tun, out = isIran() ? t.peer_tun : t.local_tun;
  if (isForward(t.type)) { iran = "پورت‌ها"; out = "127.0.0.1"; }   // no tunnel addresses: the ports are forwarded directly
  const toOut = last(isIran() ? t.tx_hist : t.rx_hist), toIran = last(isIran() ? t.rx_hist : t.tx_hist);
  const end = (name, addr) => h("div.end", null, h("span.node-ic", null, icon("server")), h("span", null, h("b", null, name), mono(addr)));
  return h("div.route." + look(t), null, end("ایران", iran), h("div.wire", null, h("div.flow", { "aria-hidden": "true" }, lane("up", toOut), lane("down.back", toIran)),
    h("span.via", null, P(t.type).enc ? icon("lock") : null, ltr(P(t.type).name))), end("خارج", out));
}
// Start the full test of one tunnel and show how it ended, without leaving the list.
function testButton(t) {
  const x = t.test, run = x && x.state === "running";
  const b = button(run ? "در حال تست..." : "تست", "small", (e) => act(e, () => api("POST", "tunnels/" + t.id + "/test", {}))); b.disabled = run || !t.enabled || !can("operator"); b.setAttribute("aria-label", "تست " + tname(t));
  const v = !x || run ? null : x.state === "error" ? ["bad", "تست کامل نشد"] : { ok: ["ok", "تست سالم"], warn: ["warn", "تست با هشدار"], fail: ["bad", "تست ناموفق"] }[x.verdict];
  return h("span.testline", null, b, run ? h("span.mark.run.spin") : v ? h("a.tag-" + v[0], { href: "#/t/" + t.id + "/diag", title: when(x.at) }, v[1]) : null);
}
function spark(a, cls) {
  const v = a.filter((x) => x != null).slice(-40), max = Math.max(1, ...v), n = Math.max(1, v.length - 1);
  const d = v.map((y, i) => (i ? "L" : "M") + (i / n * 100).toFixed(1) + " " + (30 - y / max * 26).toFixed(1)).join("") || "M0 30h100";
  return svg("svg", { class: "spark " + (cls || ""), viewBox: "0 0 100 32", preserveAspectRatio: "none", "aria-hidden": "true" },
    svg("path", { class: "area", d: d + "L100 32L0 32Z" }), svg("path", { class: "edge", d }));
}
function problem(t, compact) {
  const acts = [];
  if (t.op) return h("div.notice." + (t.op.done ? (t.op.ok ? "ok" : "warn") : "info"), null, h("div", null, h("h3", null, trErr(t.op.text))));
  if (!isDown(t)) return null;
  if (!compact && t.managed && !t.link.up && t.join) acts.push(button("دستور اتصال", "", () => joinModal(t)));
  if (compact) acts.push(h("a.btn", { href: "#/t/" + t.id }, "بررسی و رفع"));
  const d = t.diag;
  return h("div.notice", null, h("div", null, h("h3", null, compact ? tname(t) + ": " : "", d ? d.title : "تانل جواب نمی‌دهد؛ در حال پیدا کردن علت..."),
    h("p", null, d ? d.hint : "این بررسی حدود ۱۵ ثانیه طول می‌کشد.")), acts.length ? h("div.actions", null, acts) : null);
}
// Live throughput of the last minutes, received and sent.
function liveChart(box, rx, tx) {
  const w = box.clientWidth; if (!w) return;
  const H = 190, pad = { l: 64, t: 10, b: 12 }, n = Math.max(rx.length, tx.length, 2), max = niceMax(Math.max(1000, ...rx, ...tx));
  const root = svg("svg", { height: H, viewBox: `0 0 ${w} ${H}`, role: "img", "aria-label": "سرعت لحظه‌ای" });
  axis(root, w, H, pad, max, rate);
  const X = (i, len) => pad.l + (i + n - len) / (n - 1) * (w - pad.l - 4), Y = (v) => H - pad.b - v / max * (H - pad.t - pad.b);
  for (const [a, c] of [[rx, "var(--s1)"], [tx, "var(--s2)"]]) {
    if (!a.length) continue;
    const d = a.map((v, i) => (i ? "L" : "M") + X(i, a.length).toFixed(1) + " " + Y(v).toFixed(1)).join("");
    root.append(svg("path", { d: d + `L${X(a.length - 1, a.length).toFixed(1)} ${H - pad.b}L${X(0, a.length).toFixed(1)} ${H - pad.b}Z`, fill: c, "fill-opacity": 0.12 }),
      svg("path", { d, fill: "none", stroke: c, "stroke-width": 2, "stroke-linejoin": "round" }));
  }
  const hit = svg("rect", { class: "hit flat", x: pad.l, y: 0, width: Math.max(0, w - pad.l), height: H });
  let at = 0;
  hit.addEventListener("pointermove", (e) => { const b = hit.getBoundingClientRect(); at = Math.round((e.clientX - b.left) / b.width * (n - 1)); }, true);
  tip(hit, () => { const i = (a) => a[at - (n - a.length)]; return [h("b", null, at >= n - 1 ? "همین حالا" : fa.format((n - 1 - at) * 3) + " ثانیه پیش"), h("div", null, h("i.key.s1"), "دریافت ", ltr(rate(i(rx)))), h("div", null, h("i.key.s2"), "ارسال ", ltr(rate(i(tx))))]; });
  root.append(hit);
  box.replaceChildren(root);
}
const liveLegend = (rx, tx) => h("div.legend", null, h("span", null, h("i.key.s1"), "دریافت ", ltr(rate(rx))), h("span", null, h("i.key.s2"), "ارسال ", ltr(rate(tx))));
const sumSeries = (ts, k) => { const n = Math.max(0, ...ts.map((t) => t[k].length)), out = Array(n).fill(0); for (const t of ts) t[k].forEach((v, i) => { out[i + n - t[k].length] += v; }); return out; };
function save(name, type, text) {
  const a = h("a", { href: URL.createObjectURL(new Blob([text], { type })), download: name });
  document.body.append(a); a.click(); a.remove(); setTimeout(() => URL.revokeObjectURL(a.href), 5000);
}
const csv = (rows) => "\ufeff" + rows.map((r) => r.map((c) => '"' + String(c == null ? "" : c).replace(/^([=+\-@])/, "'$1").replace(/"/g, '""') + '"').join(",")).join("\r\n");

// ---------------- protocol picker
function support(id, link, ports) {
  const sv = S.state.server, here = (sv.types || []).includes(id), later = (sv.installable || []).includes(id);
  if (isForward(id) && !isIran()) return ["no", "فقط وقتی پنل روی سرور ایران است"];
  if (isForward(id) && ports === "all") return ["no", "فهرست پورت می‌خواهد؛ «همه‌ی پورت‌ها» ندارد"];
  if (sv.types && !here && !later) return ["no", "کرنل این سرور پشتیبانی نمی‌کند"];
  if (link && link.up && link.types) {
    if (!link.types.includes(id) && !(link.installable || []).includes(id)) return ["no", link.version && link.version !== sv.version ? "اول سرور مقابل را از صفحه‌ی «نودها» آپدیت کنید" : "سرور مقابل پشتیبانی نمی‌کند"];
    if (!link.types.includes(id)) return ["install", "روی سرور مقابل خودکار نصب می‌شود"];
  }
  return sv.types && !here ? ["install", "نیازهایش خودکار نصب می‌شود"] : ["ok", "آماده"];
}
const wantsDomain = (p) => p.net === "dns" || p.kind === "reality";
const carries = (p) => p.kind !== "backhaul" || p.via === "tcp" ? "هر دو" : p.via === "udp" ? "فقط UDP" : "فقط TCP";
// Change the protocol of a tunnel on both servers, after saying what will happen.
function switchType(t, type, opts) {
  confirmBox("تغییر به " + P(type).name, t.link.up ? "هر دو سرور با هم تغییر می‌کنند و اتصال چند ثانیه قطع می‌شود. اگر پروتکل جدید جواب ندهد، خودکار به قبلی برمی‌گردد."
    : "سرور مقابل به پنل وصل نیست؛ بعد از تغییر باید دستور اتصال را روی آن هم اجرا کنید و تا آن موقع تانل قطع است.", "تغییر پروتکل", async () => {
    const r = await api("POST", "tunnels/" + t.id + "/type", Object.assign({ type, port: "", dial: t.dial }, opts));
    if (r.command) setTimeout(() => joinModal(Object.assign({}, t, { join: r.command })), 50);
  });
}
// The list of protocols beside the details of the chosen one. opts.results adds the last test of each
// on this path; opts.footer is shown under the details (the apply button and its fields).
function protoPicker(value, link, onpick, ports, opts) {
  const o = opts || {}, e = h("div.picker"), info = h("div.pk-info"), none = h("p.hint.pk-none.hidden", null, "پروتکلی با این جستجو پیدا نشد.");
  let only = "all", results = o.results || {};
  e.value = value;
  const draw = () => {
    const p = P(e.value), s = support(e.value, link, ports), r = results[e.value];
    info.replaceChildren(); add(info, [h("div.pk-head", null, h("h3", null, p.enc ? icon("lock") : null, ltr(p.name)), p.level === "beta" ? h("span.badge", null, "آزمایشی") : null, h("span.grow"), h("span.pk-state", null, h("span.dot." + s[0]), s[1])),
      h("p", null, p.fit), h("p.hint", null, p.limit),
      h("dl.facts", null, [["انتقال", ltr(netLabel(p) || "—")], ["رمزنگاری", p.enc ? "دارد" : "ندارد"], ["عبور TCP و UDP", carries(p)], ["سربار هر بسته", ["backhaul", "backpack", "reality"].includes(p.kind) ? "بسته به تنظیمات" : ltr("~" + p.overhead + " B")]].map(([a, b]) => h("div", null, h("dt", null, a), h("dd", null, b)))),
      !o.results ? null : h("div.pk-test", null, !r ? h("span.hint", null, "روی این مسیر هنوز تست نشده است.")
        : r.ok ? [ring(r.score), metric("به ایران", rate(r.down)), metric("به خارج", rate(r.up)), metric("تاخیر", ms(r.rtt)), h("small.hint", null, when(r.t))]
          : [h("span.tag-bad", null, "در آخرین تست جواب نداد"), h("span", null, trErr(r.error)), h("small.hint", null, when(r.t))])]);
  };
  // Beside each name: how fast it was on this path, or that it did not answer.
  const mark = (b) => {
    const r = results[b.dataset.id], box = b.querySelector(".pi-res");
    box.replaceChildren(); box.className = "pi-res" + (r ? r.ok ? " tag-ok" : " tag-bad" : "");
    if (r) add(box, [r.ok ? ltr(rate(Math.max(r.down || 0, r.up || 0))) : "ناموفق"]);
  };
  const filter = () => {
    const q = search.value.trim().toLowerCase();
    let shown = 0;
    for (const g of groups) {
      let n = 0;
      for (const b of g.querySelectorAll(".pitem")) {
        const p = P(b.dataset.id);
        const hit = (!q || [p.name, p.id, netLabel(p), p.fit].join(" ").toLowerCase().includes(q))
          && (only === "all" || (only === "worked" ? !!(results[p.id] && results[p.id].ok) : only === "ready" ? b.dataset.s === "ok" : only === "tcp" ? p.net === "tcp" : p.enc));
        b.classList.toggle("hidden", !hit); if (hit) n++;
      }
      g.classList.toggle("hidden", !n); shown += n;
    }
    none.classList.toggle("hidden", !!shown);
  };
  const search = h("input", { type: "search", placeholder: "جستجوی پروتکل", "aria-label": "جستجوی پروتکل", oninput: filter, onkeydown: (ev) => { if (ev.key === "Enter") ev.preventDefault(); } });
  const groups = GROUPS.map(([g, title, sub]) => h("div.pk-group", null, h("div.pick-title", null, h("b", null, title), h("span", null, sub)), h("div.pk-items", null, Object.values(S.proto).filter((p) => p.group === g).map((p) => {
    const [s, why] = support(p.id, link, ports);
    return h("button.pitem", { type: "button", disabled: s === "no", "aria-pressed": String(p.id === value), "data-id": p.id, "data-s": s, title: why, onclick: () => {
      e.value = p.id; e.querySelectorAll(".pitem").forEach((b) => b.setAttribute("aria-pressed", String(b.dataset.id === p.id))); draw(); if (onpick) onpick(p.id);
    } }, h("span.dot." + s), h("span.pi-name", null, p.enc ? icon("lock") : null, h("span", null, ltr(p.name))), h("span.pi-net", null, netLabel(p) ? ltr(netLabel(p)) : null), h("span.pi-res"));
  }))));
  const list = h("div.pk-list", null, groups, none);
  add(e, [h("div.pick-bar", null, search, segmented([["all", "همه"], o.results ? ["worked", "جواب داده"] : null, ["ready", "آماده"], ["tcp", "TCP"], ["enc", "رمزدار"]].filter(Boolean), only, (v) => { only = v; filter(); })),
    h("div.pk", null, list, h("div.pk-detail", null, info, o.footer || null)),
    h("p.pk-legend.hint", null, h("span.dot.ok"), "آماده", h("span.dot.install"), "موقع اولین استفاده نصب می‌شود")]);
  e.setResults = (r) => { results = r; e.querySelectorAll(".pitem").forEach(mark); draw(); filter(); };
  e.querySelectorAll(".pitem").forEach(mark);
  draw();
  // Open the list at the chosen protocol.
  requestAnimationFrame(() => { const on = list.querySelector("[aria-pressed=true]"); if (on && on.offsetTop > list.clientHeight - 60) list.scrollTop = on.offsetTop - list.clientHeight / 2; });
  return e;
}

// ---------------- add a server, step by step
const PORTS_RE = /^(\d+(-\d+|:\d+)?)( \d+(-\d+|:\d+)?)*$/;
const normPorts = (v) => v.replace(/[،,]/g, " ").replace(/\s+/g, " ").trim().toLowerCase();
const PORT_HINT = ["با فاصله جدا کنید: ", mono("2050"), " همان پورت، ", mono("2080:443"), " پورت ۲۰۸۰ ایران به ۴۴۳ خارج، ", mono("3000-3100"), " بازه، ", mono("all"), " همه‌ی پورت‌ها."];
function addModal() {
  const iran = isIran(), known = new Set(S.state.tunnels.map((t) => t.id));
  const d = { name: "", peer: "", type: ["gre", "vxlan"].concat(Object.keys(S.proto)).find((k) => support(k)[0] !== "no") || "gre", ports: "" };
  let step = 0, created = null, timer = null;
  const titles = ["سرورها", "پروتکل", "پورت‌ها", "بررسی", "اتصال"], box = h("div.form");
  const head = () => h("ol.wizard", null, titles.map((t, i) => h("li" + (i < step ? ".done" : i === step ? ".now" : ""), i === step ? { "aria-current": "step" } : null, h("i", null, i < step ? "✓" : fa.format(i + 1)), h("span", null, t))));
  const err = h("div.form-err", { role: "alert" });
  const show = (body, next, label) => {
    err.textContent = "";
    const ok = h("button.btn.primary", { type: "submit" }, label || "ادامه");
    const form = h("form.form", { onsubmit: async (e) => { e.preventDefault(); err.textContent = ""; ok.disabled = true; try { await next(); } catch (x) { err.textContent = x.message; } finally { ok.disabled = false; } } }, body, err,
      h("div.actions.spread", null, step ? button("قبلی", "", () => { step--; draw(); }) : h("span"), ok));
    box.replaceChildren(head(), form);
    const f = form.querySelector("input"); if (f) f.focus();
  };
  const draw = () => {
    const card = box.closest(".modal-card"); if (card) card.classList.toggle("wide", step === 1);
    if (step === 0) {
      const name = h("input", { maxlength: "40", value: d.name, placeholder: iran ? "مثلاً فنلاند" : "مثلاً تهران ۱" }), ip = h("input", { dir: "ltr", value: d.peer, placeholder: "65.109.0.0" });
      show([h("label.field", null, h("span", null, "نام سرور " + otherSide()), name), iran ? h("label.field", null, h("span", null, "آی‌پی سرور خارج (اختیاری)"), ip, h("small.hint", null, "اگر خالی باشد، سرور هنگام اجرای دستور خودش معرفی می‌شود.")) : null],
        () => { d.name = name.value.trim(); d.peer = ip.value.trim(); step++; draw(); });
    } else if (step === 1) {
      const pick = protoPicker(d.type, null, (k) => { d.type = k; });
      show([pick, h("p.hint", null, "بعداً با یک کلیک عوض می‌شود، و اگر این پروتکل در مسیر بسته شود پنل خودش پروتکل دیگری را آزمایش و جایگزین می‌کند.")], () => { step++; draw(); });
    } else if (step === 2) {
      const ports = h("input", { dir: "ltr", value: d.ports, placeholder: "2050 2080:443" });
      show([h("label.field", null, h("span", null, "پورت‌هایی که از ایران به خارج می‌روند"), ports), h("p.hint", null, PORT_HINT)], () => {
        const p = normPorts(ports.value);
        if (p !== "all" && !PORTS_RE.test(p)) throw new Error(p ? "فرمت پورت‌ها درست نیست." : "پورت‌ها را وارد کنید، یا all برای همه.");
        if (p === "all" && isForward(d.type)) throw new Error("این پروتکل فهرست پورت می‌خواهد؛ «all» ندارد.");
        d.ports = p; step++; draw();
      });
    } else if (step === 3) {
      show([h("dl.facts", null, [["نام", d.name || "خودکار"], ["سرور " + otherSide(), d.peer ? mono(d.peer) : "هنگام اتصال مشخص می‌شود"], ["پروتکل", ltr(P(d.type).name)], ["پورت‌ها", d.ports === "all" ? "همه، به جز SSH و پنل" : mono(d.ports)]].map(([a, b]) => [h("dt", null, a), h("dd", null, b)])),
        d.peer ? h("p.hint", null, "با ساختن تانل، تانل‌های دیگر چند ثانیه دوباره راه‌اندازی می‌شوند.") : null], async () => {
        const body = { name: d.name, ports: d.ports, type: d.type };
        created = d.peer ? await api("POST", "tunnels", Object.assign(body, { peer: d.peer })) : await api("POST", "invites", body);
        step++; draw(); refresh();
      }, "ساخت دستور اتصال");
    } else {
      const live = h("div.notice.info", null, h("div", null, h("h3", null, "منتظر اتصال سرور " + otherSide() + "..."), h("p", null, "وقتی دستور اجرا شود، همین‌جا وصل شدنش را می‌بینید.")));
      box.replaceChildren(head(), h("p", null, "این دستور را روی سرور " + otherSide() + " با دسترسی root اجرا کنید:"), cmdBox(created.command),
        h("p.hint", null, d.peer ? "این کد فقط برای همان سرور است و اجرای دوباره‌اش امن است." : "کد یک‌بار مصرف است و ۲۴ ساعت اعتبار دارد."), live, h("div.actions", null, button("بستن", "", closeModal)));
      timer = setInterval(() => {
        if ($("modal").classList.contains("hidden") || !box.isConnected) return clearInterval(timer);
        const t = S.state && S.state.tunnels.find((x) => d.peer ? x.peer === d.peer : !known.has(x.id));
        if (!t || t.status !== "online") return;
        clearInterval(timer);
        live.className = "notice ok"; live.replaceChildren(h("div", null, h("h3", null, "وصل شد"), h("p", null, "تاخیر ", ltr(ms(t.rtt)))), h("div.actions", null, button("اجرای تست کامل", "primary", () => { closeModal(); location.hash = "#/t/" + t.id + "/diag"; Tunnel.autotest = true; })));
      }, 1000);
    }
  };
  openModal("افزودن سرور " + otherSide(), box); draw();
}
function joinModal(t) {
  openModal("دستور اتصال سرور خارج", h("div.form", null, h("p", null, "روی سرور ", mono(t.peer), " با دسترسی root اجرا کنید:"), cmdBox(t.join),
    h("p.hint", null, "اجرای دوباره‌اش امن است: سرور را آپدیت و به پنل وصل می‌کند. پورت‌ها و نام تانل عوض نمی‌شوند.")));
}
