// ---------------- incidents: one outage or fault, with what was measured and what was done about it
const SURE = { yes: ["علت مشخص است", "online"], likely: ["علت احتمالی", "degraded"], unknown: ["علت نامشخص", "checking"] };
const incState = (x) => x.kind === "loss" ? ["degraded", "ثبت شد"] : x.end ? ["online", "رفع شد"] : [x.kind === "service" ? "degraded" : "down", "در جریان"];
const incName = (x) => x.name || "تانل حذف شده";
const incLength = (x) => x.kind === "loss" ? null : (x.end || Date.now() / 1000) - x.t;

// The recorded minutes around the incident: connection first, then delay and traffic.
function aroundStrip(around) {
  const e = h("div.strip.around", { role: "img", "aria-label": "وضعیت اتصال پیش و پس از قطعی" });
  for (const p of around.points) {
    const i = h("i" + (p.up == null ? "" : p.up >= 99 ? ".ok" : p.up >= 50 ? ".warn" : ".bad"));
    tip(i, () => [h("b", null, when(p.t)), p.up == null ? "ثبت نشده" : ["وصل: ", ltr(pct(p.up))]]);
    e.append(i);
  }
  const at = (p) => h("span", null, fmtTime.format(new Date(p.t * 1000)));
  return h("div.stack.tight", null, e, h("div.span", null, at(around.points[0]), at(last(around.points))),
    h("div.legend.wrap", null, [["ok", "وصل"], ["warn", "نیمه‌وصل"], ["bad", "قطع"], ["none", "ثبت نشده"]].map(([c, l]) => h("span", null, h("i.key." + c), l))));
}
function aroundCard(around) {
  if (!around) return h("section.card", null, h("h2", null, "قبل، هنگام و بعد"), h("div.empty", null, "برای این بازه داده‌ای نگه داشته نشده است. داده‌ی دقیقه‌ای ۸ روز می‌ماند."));
  const card = h("section.card", null, h("h2", null, "قبل، هنگام و بعد"), aroundStrip(around));
  if (around.points.some((p) => p.rtt != null)) {
    const box = h("div.chart"); add(card, [h("h3", null, "تاخیر"), box]);
    latencyChart(box, around.points.map((p) => ({ t: p.t, rtt: p.rtt, loss: p.up == null ? null : 100 - p.up })));
  }
  if (around.points.some((p) => p.rx || p.tx)) {
    const box = h("div.chart"); add(card, [h("h3", null, "ترافیک"), box]);
    trafficChart(box, around.points.map((p) => ({ t: p.t, rx: p.rx || 0, tx: p.tx || 0 })), around.step);
  }
  return card;
}

// Every step of one incident in order: the start, what was done, the end.
function incSteps(x) {
  const out = [[x.t, x.kind === "loss" ? "افت کیفیت ثبت شد" : "مشکل شروع شد", "bad"]];
  for (const a of x.actions || []) out.push([a.t, [a.text, a.n > 1 ? h("small.hint", null, " (", fa.format(a.n), " بار)") : null], "info"]);
  if (x.end && x.kind !== "loss") out.push([x.end, x.recovery || "رفع شد", "ok"]);
  return h("ol.events", null, out.map(([t, text, level]) => h("li." + level, null, h("i"), h("div", null, h("p", null, text)), h("time", null, when(t)))));
}
function incPath(x) {
  if (!x.peer) return "—";
  const ends = x.here === "foreign" ? ["خارج", "ایران"] : ["ایران", "خارج"];
  return [ends[0], x.via ? " ← رله " : " ← ", x.via ? ltr(x.via) : null, x.via ? " ← " : null, ends[1], " ", mono(x.peer)];
}
function incDetail(x, around) {
  const [state, label] = incState(x), len = incLength(x), sure = SURE[x.sure];
  const item = (l, v) => h("div.m", null, h("span", null, l), h("b", null, v));
  const report = () => save("sutaw-incident-" + x.id + ".json", "application/json", JSON.stringify({ incident: x, around }, null, 2));
  return [
    h("section.card", null,
      h("div.card-head", null, h("div", null, h("h2", null, x.title), h("span.hint", null, incName(x))), h("span.state." + state, null, label)),
      h("div.nums.inc-nums", null, item("شروع", when(x.t)), x.end && x.kind !== "loss" ? item("پایان", when(x.end)) : null, len != null ? item("مدت", dur(len)) : null,
        x.type ? item("نوع تانل", P(x.type).name) : null, x.peer ? item("مسیر", incPath(x)) : null),
      h("div.actions", null, x.tid ? h("a.btn", { href: "#/t/" + x.tid }, "باز کردن تانل") : null,
        x.tid && can("operator") ? button("تست کامل", "", () => { Tunnel.autotest = true; location.hash = "#/t/" + x.tid + "/diag"; }) : null,
        button("دانلود گزارش", "quiet", report))),
    h("section.card", null, h("div.card-head", null, h("h2", null, "علت و پیشنهاد"), sure ? h("span.state." + sure[1], null, sure[0]) : null),
      h("p", null, x.detail || "—"), x.recovery ? h("p.hint", null, x.recovery) : null),
    aroundCard(around),
    h("div.cols", null,
      h("section.card", null, h("h2", null, "شواهد"), x.facts && x.facts.length ? h("ul.inc-facts", null, x.facts.map((f) => h("li", null, f)))
        : h("div.empty", null, "برای این مورد شواهدی ثبت نشده است. شواهد از این نسخه به بعد ثبت می‌شود.")),
      h("section.card", null, h("h2", null, "روند رویداد"), incSteps(x)))
  ];
}

const Incidents = {
  title: "قطعی‌ها",
  build(root, id) {
    this.id = id || 0; this.kind = "all"; this.all = null; this.at = 0; this.seq = (this.seq || 0) + 1;
    this.sum = h("div.figures.four"); this.list = h("section.card.flush.inc-list"); this.detail = h("div.stack.inc-detail");
    const filter = segmented([["all", "همه"], ["open", "در جریان"], ["down", "قطعی"], ["other", "اختلال"]], this.kind, (v) => { this.kind = v; this.draw(); });
    const report = () => save("sutaw-incidents.csv", "text/csv", csv([["start", "end", "tunnel", "kind", "title", "advice", "evidence", "actions"]].concat(this.rows().map((x) =>
      [new Date(x.t * 1000).toISOString(), x.end ? new Date(x.end * 1000).toISOString() : "", x.name, x.kind, x.title, x.detail, (x.facts || []).join(" | "), (x.actions || []).map((a) => a.text).join(" | ")]))));
    add(root, [pageHead("قطعی‌ها و اختلال‌ها", button("خروجی CSV", "", report)), this.sum,
      h("div.inc" + (id ? ".one" : ""), null, h("div.stack.inc-side", null, filter, this.list), h("div.stack", null, h("a.link.inc-back", { href: "#/incidents" }, "بازگشت به فهرست"), this.detail))]);
  },
  rows() {
    return (this.all || []).filter((x) => this.kind === "all" || (this.kind === "open" ? !x.end : this.kind === "down" ? x.kind === "down" : x.kind !== "down"));
  },
  async load() {
    this.at = Date.now() + 8000;
    const seq = this.seq, here = () => S.view === "incidents" && seq === this.seq;
    try {
      const all = (await api("GET", "incidents")).incidents;
      if (!here()) return;
      this.all = all; this.draw();
      const pick = this.id || (all[0] && all[0].id);
      if (!pick) return slot(this.detail, "none", () => null);
      const d = await api("GET", "incidents/" + pick);
      // A finished incident no longer changes, so its charts are not redrawn under the pointer.
      if (here()) slot(this.detail, [d.incident, d.incident.end ? 0 : d.around], () => incDetail(d.incident, d.around));
    } catch (e) {
      if (here() && !e.auth) slot(this.detail, e.message, () => h("div.empty", null, e.message));
    }
  },
  draw() {
    const all = this.all || [], now = Date.now() / 1000, week = all.filter((x) => x.kind === "down" && x.t > now - 7 * 86400), done = week.filter((x) => x.end);
    const lost = week.reduce((a, x) => a + (x.end || now) - x.t, 0), open = all.filter((x) => !x.end).length;
    slot(this.sum, [open, week.length, Math.floor(lost / 60)], () => [["در جریان", fa.format(open)], ["قطعی در ۷ روز", fa.format(week.length)],
      ["مجموع زمان قطعی", week.length ? dur(lost) : "—"], ["میانگین زمان بازیابی", done.length ? dur(done.reduce((a, x) => a + x.end - x.t, 0) / done.length) : "—"]]
      .map(([l, v]) => h("div.fig", null, h("span", null, l), h("b", null, v))));
    const rows = this.rows(), shown = this.id || (all[0] && all[0].id);
    slot(this.list, [this.kind, shown, rows.map((x) => [x.id, x.end, x.title]), Math.floor(now / 60)], () => rows.length ? rows.map((x) => {
      const [state] = incState(x), len = incLength(x);
      return h("a.inc-item." + state, { href: "#/incidents/" + x.id, "aria-current": x.id === shown ? "true" : null }, h("i"),
        h("div", null, h("b", null, incName(x)), h("span", null, x.title), h("small", null, when(x.t), len != null ? [" · ", dur(len)] : null, !x.end ? [" · ", "در جریان"] : null)));
    }) : h("div.empty", null, all.length ? "موردی با این فیلتر نیست." : "هنوز هیچ قطعی یا اختلالی ثبت نشده است."));
  },
  update() { if (Date.now() > this.at) this.load(); }
};
