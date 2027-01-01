// ---------------- who may use the forwarded ports
function aclCard(t) {
  const area = (value, label, hint) => { const a = h("textarea", { rows: "3", dir: "ltr", placeholder: "5.6.7.0/24", spellcheck: "false" }); a.value = (value || "").split(" ").join("\n"); return [a, h("label.field", null, h("span", null, label), a, h("small.hint", null, hint))]; };
  const [allow, allowField] = area(t.allow, "فقط این آدرس‌ها", "خالی یعنی همه. در هر خط یک آی‌پی یا بازه.");
  const [block, blockField] = area(t.block, "مسدود", "این آدرس‌ها هیچ‌وقت وصل نمی‌شوند.");
  const out = h("pre.output.hidden", { dir: "ltr" });
  const lists = () => ({ allow: allow.value.split(/[\s,]+/).filter(Boolean), block: block.value.split(/[\s,]+/).filter(Boolean) });
  const preview = button("پیش‌نمایش قوانین", "", (b) => act(b, async () => {
    const r = await api("POST", "tunnels/" + t.id + "/acl", Object.assign(lists(), { preview: true }));
    out.textContent = r.rules.join("\n") || "# no rules"; out.classList.remove("hidden");
  }));
  const save = button("ذخیره", "primary", (b) => {
    const send = () => api("POST", "tunnels/" + t.id + "/acl", lists());
    if (lists().allow.length) confirmBox("محدود کردن پورت‌ها", "فقط آدرس‌های فهرست می‌توانند اتصال تازه به پورت‌های این تانل باز کنند. SSH و پنل تغییری نمی‌کنند.", "ذخیره", send);
    else act(b, send, "ذخیره شد");
  });
  if (!can("admin")) save.disabled = preview.disabled = true;
  return [h("h2", null, "محدودیت آی‌پی"), h("p.hint", null, "فقط روی اتصال‌های تازه به پورت‌های همین تانل اثر دارد؛ اتصال‌های باز، SSH و پنل دست نمی‌خورند."),
    h("div.form-row", null, allowField, blockField), h("div.actions", null, save, preview), out];
}
