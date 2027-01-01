// ---------------- sharing the ports of a tunnel with other servers
const LB_MODES = { rr: ["نوبتی", "هر اتصال تازه به سرور بعدی می‌رود."], source: ["بر اساس آی‌پی کاربر", "هر کاربر همیشه به همان سرور می‌رود."], standby: ["پشتیبان", "همه به این سرور می‌روند؛ فقط وقتی جواب ندهد به بقیه."] };
function shareCard(t) {
  const others = S.state.tunnels.filter((x) => x.id !== t.id && !isForward(x.type));
  const chosen = Object.fromEntries((t.share || "").split(" ").filter(Boolean).map((m) => { const [id, w] = m.split(":"); return [id, +w || 1]; }));
  const weight = (id) => { const i = h("input", { type: "number", min: "1", max: "10", dir: "ltr", value: String(chosen[id] || 1), "aria-label": "سهم" }); i.className = "short"; return i; };
  const own = weight(t.id), rows = others.map((x) => ({ x, box: h("input", { type: "checkbox", checked: !!chosen[x.id] }), w: weight(x.id) }));
  const mode = h("select", null, Object.entries(LB_MODES).map(([v, l]) => h("option", { value: v }, l[0]))), about = h("small.hint");
  mode.value = t.lb;
  const sync = () => { about.textContent = LB_MODES[mode.value][1]; };
  mode.addEventListener("change", sync); sync();
  const save = (members, m) => api("POST", "tunnels/" + t.id + "/share", { members, mode: m });
  const apply = button("ذخیره", "primary", () => {
    const members = rows.filter((r) => r.box.checked).map((r) => ({ id: r.x.id, weight: +r.w.value || 1 }));
    if (!members.length) return toast("حداقل یک تانل دیگر را انتخاب کنید", "err");
    members.unshift({ id: t.id, weight: +own.value || 1 });
    confirmBox("توزیع بار", "پورت‌های این تانل بین سرورهای انتخاب‌شده پخش می‌شوند. سرویس شما باید روی همه‌ی آن‌ها روی همین پورت‌ها اجرا شود. تانل‌ها چند ثانیه دوباره راه‌اندازی می‌شوند.", "ذخیره", () => save(members, mode.value));
  });
  const off = t.share ? button("خاموش کردن", "", () => confirmBox("خاموش کردن توزیع بار", "پورت‌ها دوباره فقط به همین سرور می‌روند.", "خاموش کن", () => save([], mode.value))) : null;
  if (!can("admin")) apply.disabled = true;
  const names = (ids) => ids.map((id) => (S.state.tunnels.find((x) => x.id === id) || { name: "#" + id }).name).join("، ");
  return [h("h2", null, "توزیع بار و سرور پشتیبان"),
    t.share ? h("p", null, "اتصال‌های تازه الان به: ", h("b", null, names(t.share_active) || "—")) : h("p.hint", null, "پورت‌های این تانل را بین چند سرور خارج پخش کنید، یا یک سرور را پشتیبان بگذارید."),
    !others.length ? h("p.hint", null, "برای این کار یک تانل دیگر به سرور خارج دوم بسازید.") : h("div.stack", null,
      h("label.field", null, h("span", null, "روش"), mode, about),
      h("div.share-list", null, h("div.share-row", null, h("span", null, t.name, h("small.hint", null, " (همین تانل)")), own),
        rows.map((r) => h("div.share-row", null, h("label.check", null, r.box, h("span", null, r.x.name, " ", mono(r.x.peer))), r.w))),
      h("p.hint", null, "عدد کنار هر سرور سهم آن است. سروری که جواب ندهد تا برگشتنش کنار گذاشته می‌شود؛ اتصال‌های باز روی همان سرور قبلی می‌مانند."),
      h("div.actions", null, apply, off))];
}
