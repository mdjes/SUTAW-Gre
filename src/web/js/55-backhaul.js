// ---------------- Backhaul settings of one tunnel (the same string is applied to both ends)
const parseTune = (s) => Object.fromEntries((s || "").split(",").filter(Boolean).map((x) => x.split("=")));
function backhaulSettings(t) {
  const B = S.state.backhaul, via = P(t.type).via, cur = parseTune(t.tune);
  const why = (p) => p.mux && !via.endsWith("mux") ? "فقط برای ترنسپورت‌های Mux" : p.tcp_only && via === "udp" ? "برای UDP معنی ندارد" : "";
  const profile = h("select", null, B.profiles.map((x) => h("option", { value: x.id }, x.name)));
  profile.value = cur.profile || "balanced";
  const fit = h("small.hint"), preset = () => B.profiles.find((x) => x.id === profile.value);
  const fields = B.params.map((p) => {
    const no = why(p), input = p.bool
      ? h("select", { dir: "ltr" }, h("option", { value: "" }, "پروفایل"), h("option", { value: "1" }, "on"), h("option", { value: "0" }, "off"))
      : h("input", { dir: "ltr", inputmode: "numeric" });
    input.value = cur[p.key] == null ? "" : cur[p.key];
    input.disabled = !!no;
    return { p, no, input, node: h("label.field" + (no ? ".off" : ""), { title: p.help }, h("span", null, p.name), input, h("small.hint", null, no || p.help)) };
  });
  const sync = () => {
    fit.textContent = preset().fit;
    for (const f of fields) {
      const v = preset().set[f.p.key] == null ? f.p.def : preset().set[f.p.key];
      if (f.p.bool) f.input.options[0].textContent = "پروفایل (" + (v ? "on" : "off") + ")"; else f.input.placeholder = String(v);
    }
  };
  profile.addEventListener("change", sync); sync();
  const tune = () => {
    const out = profile.value === "balanced" ? [] : ["profile=" + profile.value];
    for (const f of fields) {
      const v = f.input.value.trim();
      if (f.no || v === "") continue;
      if (!/^\d+$/.test(v) || +v < f.p.min || +v > f.p.max) throw new Error(f.p.name + ": عددی بین " + f.p.min + " و " + f.p.max);
      out.push(f.p.key + "=" + v);
    }
    return out.join(",");
  };
  const apply = button("اعمال روی هر دو سرور", "primary", () => {
    let value;
    try { value = tune(); } catch (e) { return toast(e.message, "err"); }
    confirmBox("تنظیمات Backhaul", t.link.up ? "تانل‌ها چند ثانیه دوباره راه‌اندازی می‌شوند. اگر تانل جواب ندهد، تنظیمات قبلی برمی‌گردد."
      : "سرور مقابل به پنل وصل نیست؛ تنظیمات آن طرف عوض نمی‌شود و تانل ممکن است قطع شود.", "اعمال", async () => { await api("POST", "tunnels/" + t.id + "/tune", { tune: value }); });
  });
  if (t.busy || !can("operator")) apply.disabled = true;
  const preview = button("فایل کانفیگ این سرور", "", (b) => act(b, async () => {
    const c = (await api("GET", "tunnels/" + t.id + "/config")).config;
    openModal("کانفیگ Backhaul (توکن پنهان است)", h("pre.code", { dir: "ltr" }, c), h("div.actions", null, button("کپی", "", () => copyText(c)), button("دانلود", "", () => save("backhaul-" + t.id + ".toml", "text/plain", c))));
  }));
  return [h("div.card-head", null, h("h2", null, "تنظیمات Backhaul"), preview),
    h("label.field", null, h("span", null, "پروفایل"), profile, fit),
    h("details", null, h("summary", null, "تنظیمات پیشرفته"), h("p.hint", null, "خانه‌ی خالی یعنی مقدار پروفایل. فقط پارامترهایی که این ترنسپورت می‌خواند فعال‌اند."), h("div.grid-fields", null, fields.map((f) => f.node))),
    h("p.hint", null, "همه‌ی ترنسپورت‌های Backhaul روی TCP یا UDP خام هستند و پروفایل «مسیر پرتلفات» ندارند؛ روی مسیر پرتلفات WireGuard + KCP را تست کنید."),
    h("div.actions", null, apply)];
}
