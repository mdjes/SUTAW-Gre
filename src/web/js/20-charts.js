// ---------------- charts (time always runs left to right)
function niceMax(v) {
  if (!(v > 0)) return 1;
  const p = Math.pow(10, Math.floor(Math.log10(v)));
  for (const m of [1, 2, 2.5, 5, 10]) if (v <= m * p) return m * p;
}
function axis(root, w, H, pad, max, fmt) {
  for (let i = 0; i <= 2; i++) {
    const y = pad.t + (H - pad.t - pad.b) * (1 - i / 2);
    root.append(svg("line", { x1: pad.l, x2: w, y1: y, y2: y, stroke: "var(--grid)" }),
      svg("text", { x: pad.l - 8, y: y + 4, "text-anchor": "end" }, fmt(max * i / 2)));
  }
}
function bucketLabel(t, size) {
  const d = new Date(t * 1000);
  return size >= 86400 ? fmtDay.format(d) : size > 3600 ? fmtDay.format(d) + "، از " + fmtTime.format(d) : fmtTime.format(d);
}
// Stacked columns: received + sent per bucket.
function trafficChart(box, data, size) {
  const draw = () => {
    const w = box.clientWidth; if (!w) return;
    const H = 220, pad = { l: 58, t: 10, b: 26 }, max = niceMax(Math.max(...data.map((d) => d.rx + d.tx)));
    const root = svg("svg", { height: H, viewBox: `0 0 ${w} ${H}`, role: "img", "aria-label": "نمودار ترافیک" });
    axis(root, w, H, pad, max, bytes);
    const step = (w - pad.l) / data.length, bw = Math.min(24, step * 0.66), base = H - pad.b, k = (base - pad.t) / max;
    const every = Math.ceil(data.length / (w < 560 ? 4 : 8));
    data.forEach((d, i) => {
      const x = pad.l + i * step, bx = x + (step - bw) / 2;
      const col = (y0, hgt, color, round) => {
        if (hgt < 0.5) return;
        const r = round ? Math.min(4, hgt, bw / 2) : 0;
        root.append(svg("path", { fill: color, d: `M${bx} ${y0}v${-(hgt - r)}q0 ${-r} ${r} ${-r}h${bw - 2 * r}q${r} 0 ${r} ${r}v${hgt - r}z` }));
      };
      const a = d.rx * k, b = d.tx * k, gap = a > 3 && b > 3 ? 2 : 0;
      col(base, a, "var(--s1)", b < 0.5); col(base - a - gap, Math.max(0, b - gap), "var(--s2)", true);
      if ((data.length - 1 - i) % every === 0)
        root.append(svg("text", { x: x + step / 2, y: H - 8, "text-anchor": "middle" }, size >= 21600 ? fmtShort.format(new Date(d.t * 1000)) : fmtTime.format(new Date(d.t * 1000))));
      const hit = svg("rect", { class: "hit", x, y: pad.t, width: step, height: base - pad.t });
      tip(hit, () => [h("b", null, bucketLabel(d.t, size)), h("div", null, h("i.key.s1"), "دریافت ", ltr(bytes(d.rx))), h("div", null, h("i.key.s2"), "ارسال ", ltr(bytes(d.tx)))]);
      root.append(hit);
    });
    box.replaceChildren(root);
  };
  watchSize(box, draw);
}
function latencyChart(box, data) {
  const draw = () => {
    const w = box.clientWidth; if (!w) return;
    const H = 180, pad = { l: 58, t: 12, b: 26 }, vals = data.map((d) => d.rtt).filter((v) => v != null), max = niceMax(Math.max(...vals) * 1.1);
    const root = svg("svg", { height: H, viewBox: `0 0 ${w} ${H}`, role: "img", "aria-label": "نمودار تاخیر" });
    axis(root, w, H, pad, max, (v) => +v.toFixed(1) + " ms");
    const step = (w - pad.l) / data.length, base = H - pad.b, X = (i) => pad.l + (i + 0.5) * step, Y = (v) => base - v / max * (base - pad.t);
    let d = "", open = false;
    data.forEach((p, i) => {
      if (p.rtt == null) { open = false; return; }
      const alone = !open && (i === data.length - 1 || data[i + 1].rtt == null);
      d += (open ? "L" : "M") + X(i).toFixed(1) + " " + Y(p.rtt).toFixed(1) + (alone ? "h0.01" : "");
      open = true;
    });
    root.append(svg("path", { d, fill: "none", stroke: "var(--s1)", "stroke-width": 2, "stroke-linecap": "round", "stroke-linejoin": "round" }));
    const every = Math.ceil(data.length / (w < 560 ? 4 : 8));
    data.forEach((p, i) => {
      if ((data.length - 1 - i) % every === 0)
        root.append(svg("text", { x: X(i), y: H - 8, "text-anchor": "middle" }, (data.length > 150 ? fmtShort : fmtTime).format(new Date(p.t * 1000))));
      const hit = svg("rect", { class: "hit", x: pad.l + i * step, y: pad.t, width: step, height: base - pad.t });
      tip(hit, () => [h("b", null, when(p.t)), h("div", null, "تاخیر ", ltr(p.rtt == null ? "بدون پاسخ" : p.rtt.toFixed(1) + " ms")), h("div", null, "پکت‌لاس ", ltr(p.loss == null ? "—" : p.loss.toFixed(1) + "%"))]);
      root.append(hit);
    });
    box.replaceChildren(root);
  };
  watchSize(box, draw);
}
function watchSize(box, draw) {
  if (box._ro) box._ro.disconnect();
  let w = 0;
  box._ro = new ResizeObserver(() => { if (box.clientWidth !== w) { w = box.clientWidth; draw(); } });
  box._ro.observe(box);
}
function strip(data) {
  const e = h("div.strip", { role: "img", "aria-label": "وضعیت ۲۴ ساعت گذشته" });
  for (const b of data) {
    const c = b.up == null ? "" : b.up >= 99 ? ".ok" : b.up >= 80 ? ".warn" : ".bad";
    const i = h("i" + c);
    tip(i, () => [h("b", null, when(b.t) + " تا " + fmtTime.format(new Date((b.t + 1800) * 1000))), b.up == null ? "ثبت نشده" : ["وصل: ", ltr(pct(b.up))]]);
    e.append(i);
  }
  return e;
}
function segmented(options, value, onpick) {
  const e = h("div.seg", { role: "group" });
  for (const [v, label] of options) e.append(h("button", { type: "button", "aria-pressed": String(v === value), onclick: (ev) => {
    e.querySelectorAll("button").forEach((b) => b.setAttribute("aria-pressed", String(b === ev.currentTarget))); onpick(v);
  } }, label));
  return e;
}
// Traffic card shared by the usage page and the tunnel page.
function historyCard(title, path, withLatency) {
  let rng = "24h", table = false, data = null;
  const body = h("div.stack"), card = h("section.card", null, h("div.card-head", null, h("h2", null, title),
    segmented([["24h", "۲۴ ساعت"], ["7d", "۷ روز"], ["30d", "۳۰ روز"]], rng, (v) => { rng = v; load(); })), body);
  const draw = () => {
    const sum = data.traffic.reduce((a, d) => ({ rx: a.rx + d.rx, tx: a.tx + d.tx }), { rx: 0, tx: 0 });
    body.replaceChildren();
    const box = h("div.chart");
    add(body, [h("div.card-head", null, h("div.legend", null, h("span", null, h("i.key.s1"), "دریافت ", ltr(bytes(sum.rx))), h("span", null, h("i.key.s2"), "ارسال ", ltr(bytes(sum.tx)))),
      button(table ? "نمودار" : "جدول", "quiet", () => { table = !table; draw(); }))]);
    if (table) add(body, [h("div.scroll", null, h("table", null, h("thead", null, h("tr", null, ["زمان", "دریافت", "ارسال"].map((x) => h("th", null, x)))),
      h("tbody", null, data.traffic.slice().reverse().map((d) => h("tr", null, h("td", null, bucketLabel(d.t, data.bucket)), h("td.n", null, ltr(bytes(d.rx))), h("td.n", null, ltr(bytes(d.tx))))))))]);
    else if (sum.rx + sum.tx === 0) add(body, [h("div.empty", null, "در این بازه ترافیکی ثبت نشده است.")]);
    else { add(body, [box]); trafficChart(box, data.traffic, data.bucket); }
    if (withLatency && !table && data.latency.some((d) => d.rtt != null)) {
      const l = h("div.chart"); add(body, [h("h3", null, rng === "24h" ? "تاخیر" : "تاخیر ۷ روز گذشته"), l]); latencyChart(l, data.latency);
    }
  };
  async function load() { try { data = await api("GET", path + "?range=" + rng); draw(); if (card.onhistory) card.onhistory(data); } catch (e) { if (!e.auth) body.textContent = e.message; } }
  card.reload = load; load();
  return card;
}
