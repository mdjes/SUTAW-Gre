// ---------------- network tools: run from this server or from the other end of a tunnel
const TOOLS = { ping: ["Ping", "تأخیر، نوسان و گم شدن بسته (ده بسته)"], tcp: ["پورت TCP", "آیا یک پورت باز است و چقدر طول می‌کشد"], dns: ["DNS", "آدرس‌های یک نام دامنه"], trace: ["مسیریابی", "مسیریاب‌های بین راه (Traceroute)"], mtu: ["MTU", "بزرگ‌ترین بسته‌ای که سالم می‌رسد"] };
const Tools = {
  title: "ابزار شبکه",
  build(root) {
    this.tool = h("select", null, Object.entries(TOOLS).map(([v, t]) => h("option", { value: v }, t[0])));
    this.where = h("select", null, h("option", { value: "" }, "این سرور (پنل)"));
    this.host = h("input", { type: "text", dir: "ltr", placeholder: "45.0.2.2 یا example.com", autocomplete: "off", spellcheck: "false" });
    this.port = h("input", { type: "number", dir: "ltr", min: "1", max: "65535", value: "443" });
    const about = h("small.hint"), portField = h("label.field", null, h("span", null, "پورت"), this.port);
    const sync = () => { about.textContent = TOOLS[this.tool.value][1]; portField.classList.toggle("hidden", this.tool.value !== "tcp"); };
    this.tool.addEventListener("change", sync);
    this.hosts = h("div.chips"); this.out = h("section.card.hidden", { "aria-live": "polite" });
    const go = button("اجرا", "primary", (b) => this.run(b));
    this.host.addEventListener("keydown", (e) => { if (e.key === "Enter") go.click(); });
    if (!can("operator")) go.disabled = true;
    add(root, [pageHead("ابزار شبکه"), h("section.card", null, h("div.form", null,
      h("div.form-row.three", null, h("label.field", null, h("span", null, "ابزار"), this.tool, about), h("label.field", null, h("span", null, "از کجا"), this.where), portField),
      h("label.field", null, h("span", null, "مقصد"), this.host), this.hosts, h("div.actions", null, go))), this.out]);
    sync();
  },
  update(s) {
    const linked = s.tunnels.filter((t) => t.link && t.link.up && !t.node_of_other);
    slot(this.where, linked.map((t) => [t.id, t.name]), () => [h("option", { value: "" }, "این سرور (پنل)"), linked.map((t) => h("option", { value: String(t.id) }, "سرور مقابلِ " + t.name))]);
    const hosts = [...new Set(s.tunnels.flatMap((t) => [t.peer, t.peer_tun]).filter(Boolean))];
    slot(this.hosts, hosts, () => hosts.map((x) => h("button.chip", { type: "button", onclick: () => { this.host.value = x; } }, ltr(x))));
  },
  destroy() { this.out = null; },
  async run(b) {
    const tool = this.tool.value, host = this.host.value.trim(), where = this.where.value;
    if (!host) return toast("مقصد را وارد کنید", "err");
    this.out.classList.remove("hidden");
    this.out.replaceChildren(h("p.hint", null, "در حال اجرا… (حداکثر حدود نیم دقیقه)"));
    b.disabled = true;
    try {
      const r = await api("POST", "nettool", { tool, host, port: tool === "tcp" ? +this.port.value : 0, tunnel: where ? +where : 0 });
      if (this.out) this.out.replaceChildren(h("h2", null, TOOLS[tool][0] + " ", mono(host)), h("p", null, h("span.state." + (r.passed ? "online" : "down"), null, r.summary)), h("pre.output", { dir: "ltr" }, r.lines.join("\n")));
    } catch (e) { if (this.out) this.out.replaceChildren(h("p.form-err", null, e.message)); }
    b.disabled = false;
  }
};
