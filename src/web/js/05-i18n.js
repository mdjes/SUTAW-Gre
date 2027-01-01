// ---------------- language. Persian is what the code says; English (EN, built from src/web/en.json) is put over it.
// Everything the page shows passes the observer below, including messages that come from the server.
const LANG = (() => { try { return localStorage.getItem("sutaw.lang") === "en" ? "en" : "fa"; } catch (e) { return "fa"; } })();
const LOCALE = LANG === "fa" ? "fa-IR" : "en-GB";
const FA_RE = /[\u0600-\u06FF]/;
const squeeze = (s) => s.replace(/\s+/g, " ").trim();
// Keys with {} are sentences with values in them; the longest fixed text is tried first.
const EN_PATTERNS = LANG === "fa" ? [] : Object.keys(EN).filter((k) => k.includes("{}"))
  .sort((a, b) => b.replace(/\{\}/g, "").length - a.replace(/\{\}/g, "").length)
  .map((k) => ({ re: new RegExp("^" + k.split("{}").map((p) => p.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")).join("([\\s\\S]*?)") + "$"), en: EN[k] }));
const translated = new Map();
function tr(s, depth = 0) {
  if (LANG === "fa" || typeof s !== "string" || !FA_RE.test(s)) return s;
  const core = squeeze(s);
  let out = translated.get(core);
  if (out === undefined) {
    out = EN[core];
    if (out === undefined && depth < 3) {
      for (const p of EN_PATTERNS) {
        const m = p.re.exec(core);
        if (!m) continue;
        let i = 0;
        out = p.en.replace(/\{\}/g, () => tr(m[++i] || "", depth + 1));
        break;
      }
    }
    // Several messages joined into one line.
    if (out === undefined && depth < 3) {
      const parts = core.split(/( · |، |(?<=\.) )/);
      if (parts.length > 1) out = parts.map((x, i) => (i % 2 ? (x === "، " ? ", " : x) : tr(x, depth + 1))).join("");
    }
    if (out === undefined) out = core;
    if (translated.size < 4000) translated.set(core, out);
  }
  return (/^\s/.test(s) ? " " : "") + out + (/\s$/.test(s) ? " " : "");
}
const ATTRS = ["placeholder", "title", "aria-label", "data-label"];
function translateNode(n) {
  if (n.nodeType === 3) { const t = tr(n.nodeValue); if (t !== n.nodeValue) n.nodeValue = t; return; }
  if (n.nodeType !== 1 || n.tagName === "SCRIPT" || n.tagName === "STYLE" || n.tagName === "TEXTAREA") return;
  for (const a of ATTRS) { const v = n.getAttribute(a); if (v && FA_RE.test(v)) n.setAttribute(a, tr(v)); }
  n.childNodes.forEach(translateNode);
}
if (LANG !== "fa") {
  document.documentElement.lang = "en";
  document.documentElement.dir = "ltr";
  new MutationObserver((list) => {
    for (const m of list) {
      if (m.type === "childList") m.addedNodes.forEach(translateNode);
      else if (m.type === "characterData") translateNode(m.target);
      else { const v = m.target.getAttribute(m.attributeName); if (v && FA_RE.test(v)) m.target.setAttribute(m.attributeName, tr(v)); }
    }
  }).observe(document.documentElement, { subtree: true, childList: true, characterData: true, attributes: true, attributeFilter: ATTRS });
  translateNode(document.documentElement);
}
function setLang(lang) {
  try { localStorage.setItem("sutaw.lang", lang); } catch (e) { return; }
  location.reload();
}
