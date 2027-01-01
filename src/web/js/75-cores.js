// ---------------- the programs the tunnel types run on
const CORES = {
  kernel: ["کرنل لینوکس", "GPL-2.0", "https://kernel.org", "پروتکل‌های کرنل"], wireguard: ["WireGuard tools", "GPL-2.0", "https://git.zx2c4.com/wireguard-tools", "WireGuard و انواع wg"],
  openvpn: ["OpenVPN", "GPL-2.0", "https://github.com/OpenVPN/openvpn", "OpenVPN"], iodine: ["iodine", "ISC", "https://github.com/yarrick/iodine", "DNS"],
  gost: ["GOST", "MIT", "https://github.com/go-gost/gost", "WireGuard داخل TLS، وب‌سوکت و بقیه"], backhaul: ["Backhaul", "AGPL-3.0", "https://github.com/Musixal/Backhaul", "Backhaul (هفت ترنسپورت)"],
  backpack: ["BackPack (Amin Mohammadi)", "AGPL-3.0", "https://github.com/AminMGMT/BackPack", "BackPack (چهار ترنسپورت رمزنگاری‌شده)"],
  xray: ["Xray", "MPL-2.0", "https://github.com/XTLS/Xray-core", "REALITY"], udp2raw: ["udp2raw", "MIT", "https://github.com/wangyu-/udp2raw", "WireGuard + FakeTCP"],
  frp: ["FRP", "Apache-2.0", "https://github.com/fatedier/frp", "WireGuard + FRP"], rathole: ["rathole", "Apache-2.0", "https://github.com/rapiz1/rathole", "WireGuard + Rathole"],
  hysteria: ["Hysteria", "MIT", "https://github.com/apernet/hysteria", "WireGuard + Hysteria 2"]
};
const INTEGRITY = { verified: ["ok", "SHA-256 تأیید شد"], mismatch: ["bad", "SHA-256 نمی‌خواند"], package: ["", "از مخزن سیستم‌عامل"], kernel: ["", "بخشی از سیستم‌عامل"], none: ["", "—"] };

const Cores = {
  title: "هسته‌ها",
  build(root) {
    this.list = h("section.card", null, h("p.hint", null, "در حال بررسی هسته‌ها…"));
    add(root, [pageHead("هسته‌ها", button("بررسی دوباره", "", (b) => act(b, () => this.load(), "بررسی شد"))), this.list,
      h("p.hint", null, "این فهرست مربوط به همین سرور است. نسخه‌ی GOST، Backhaul، BackPack، Xray، udp2raw، FRP، rathole و Hysteria ثابت است و فقط فایلی با همان SHA-256 پذیرفته می‌شود. نصب بدون اینترنت گیت‌هاب: فایل را روی سرور کپی کنید و ", mono("mdtun core-install backhaul FILE"), " را بزنید."),
      h("p.hint", null, "Backhaul Premium (UTCPMUX، UWSMUX، TCPTUN، FAKETCPTUN) سورس عمومی ندارد و پشتیبانی نمی‌شود.")]);
    this.load().catch((e) => { if (this.list) this.list.replaceChildren(h("p.hint", null, "فهرست هسته‌ها خوانده نشد: " + e.message)); });
  },
  update() {},
  destroy() { this.list = null; },
  async load() {
    const d = await api("GET", "cores"); if (!this.list) return;
    const run = (b, action, core, done) => act(b, async () => { await api("POST", "cores", { action, core }); await this.load(); }, done);
    const titles = ["هسته", "نسخه", "یکپارچگی", "مجوز و سورس", "تانل‌ها", "حافظه", ""];
    const cell = (i, kind, ...kids) => h("td" + kind, { "data-label": titles[i] }, h("span", null, kids));
    this.list.replaceChildren(h("div.scroll", null, h("table.cards", null, h("thead", null, h("tr", null, titles.map((x) => h("th", null, x)))),
      h("tbody", null, d.cores.map((c) => {
        const [name, license, src, use] = CORES[c.id], [cls, text] = INTEGRITY[c.integrity === "-" ? "none" : c.integrity] || INTEGRITY.none;
        const own = ["gost", "backhaul", "backpack", "xray", "udp2raw", "frp", "rathole", "hysteria"].includes(c.id);
        const btn = !can("admin") || c.id === "kernel" ? null : !c.installed || c.integrity === "mismatch" ? button("نصب", "small", (b) => run(b, "install", c.id, "نصب شد"))
          : own && !c.tunnels.length ? button("حذف", "small", () => confirmBox("حذف " + name, "فایل این هسته از این سرور پاک می‌شود؛ هر وقت لازم باشد دوباره نصب می‌شود.", "حذف", async () => { await api("POST", "cores", { action: "remove", core: c.id }); await this.load(); })) : null;
        return h("tr", null, h("td", null, h("b", null, ltr(name)), h("div.hint", null, use)),
          cell(1, ".n", c.installed ? ltr(c.version || "—") : h("span.hint", null, "نصب نیست")),
          cell(2, "", h("span" + (cls ? ".tag-" + cls : ""), null, text)),
          cell(3, "", ltr(license), " ", h("a", { href: src, target: "_blank", rel: "noreferrer noopener" }, "سورس")),
          cell(4, ".n", c.tunnels.length ? c.tunnels.map((id) => h("a", { href: "#/t/" + id }, "#" + id, " ")) : "—"),
          cell(5, ".n", c.rss ? ltr(bytes(c.rss)) : "—"),
          h("td.act", null, btn));
      })))));
  }
};
