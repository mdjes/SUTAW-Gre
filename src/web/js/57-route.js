// ---------------- how the packets reach the other server: straight, or through relay servers
const IPV4_RE = /^(\d{1,3}\.){3}\d{1,3}$/;
function routeCard(t) {
  const hops = t.hops || [], inp = h("input", { dir: "ltr", value: hops.join(" "), placeholder: "203.0.113.10", autocomplete: "off" }), out = h("div.stack");
  const read = () => {
    const l = inp.value.trim().split(/[\s,]+/).filter(Boolean);
    if (l.length > 3 || !l.every((x) => IPV4_RE.test(x))) throw new Error("آی‌پی رله را بنویسید؛ حداکثر سه رله با فاصله از هم");
    return l;
  };
  const apply = async (list) => {
    const r = await api("POST", "tunnels/" + t.id + "/via", { hops: list });
    if (r.command) setTimeout(() => openModal("روی سرور خارج اجرا کنید", h("p", null, "سرور خارج به پنل وصل نیست، پس مسیر آن را خودتان تنظیم کنید:"), cmdBox(r.command)), 50);
  };
  const commands = button("۱) دستور رله‌ها", "", (b) => act(b, async () => {
    const l = read();
    if (!l.length) throw new Error("اول آی‌پی رله را بنویسید");
    const r = await api("POST", "tunnels/" + t.id + "/via", { hops: l, preview: true });
    out.replaceChildren(...r.commands.map((c) => h("div.stack", null, h("p", null, "روی رله‌ی ", mono(c.server), " اجرا کنید:"), cmdBox(c.command))));
  }));
  const ok = button("۲) اعمال مسیر", "primary", () => {
    let l;
    try { l = read(); } catch (e) { return toast(e.message, "err"); }
    confirmBox(l.length ? "عبور از رله" : "مسیر مستقیم", t.link.up ? "هر دو سرور مسیر را عوض می‌کنند. اگر تانل جواب ندهد، خودکار به مسیر قبلی برمی‌گردد." : "سرور خارج به پنل وصل نیست؛ بعد از این باید یک دستور هم روی آن اجرا کنید.",
      "اعمال", () => apply(l));
  });
  const direct = hops.length ? button("برگشت به مسیر مستقیم", "", () => confirmBox("مسیر مستقیم", "تانل دیگر از رله عبور نمی‌کند.", "اعمال", () => apply([]))) : null;
  if (t.busy || !can("operator")) { ok.disabled = true; if (direct) direct.disabled = true; }
  return [h("h2", null, "مسیر اتصال"),
    h("p", null, hops.length ? ["ایران ← ", hops.map((x) => [mono(x), " ← "]), "خارج"] : "مستقیم، بدون رله"),
    h("p.hint", null, "اگر مسیر ایران به خارج بسته است ولی هر دو به یک سرور سوم وصل می‌شوند، تانل را از آن رد کنید. رله چیزی را باز نمی‌کند و ذخیره نمی‌کند."),
    h("label.field", null, h("span", null, "آی‌پی سرور رله"), inp), out, h("div.actions", null, commands, ok, direct)];
}
