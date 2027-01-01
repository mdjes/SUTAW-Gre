#!/usr/bin/env python3
"""Build the single-file installer sutaw-gre.sh from src/.

Servers install and update from that one file, so it is committed.
Usage: tools/build.py           write sutaw-gre.sh
       tools/build.py --check   fail if sutaw-gre.sh does not match src/
"""
import base64
import json
import pathlib
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
SRC = ROOT / "src"
OUT = ROOT / "sutaw-gre.sh"


def join(folder, pattern):
    return "\n".join(p.read_text(encoding="utf-8").rstrip("\n") + "\n" for p in sorted((SRC / folder).glob(pattern)))


def literal(text):
    if '"""' in text or text.endswith(("\\", '"')) or "SUTAW_PY_EOF" in text:
        raise SystemExit("web asset cannot be embedded as a raw Python string")
    return f'r"""{text}"""'


def assets():
    html = (SRC / "web/index.html").read_text(encoding="utf-8")
    css = join("web/css", "*.css")
    english = json.dumps(json.loads((SRC / "web/en.json").read_text(encoding="utf-8")), ensure_ascii=False, separators=(",", ":"))
    js = '(function () {\n"use strict";\nconst EN = ' + english + ";\n" + join("web/js", "*.js") + "})();\n"
    lines = ["# ------------------------------------------------------------------ web assets (src/web)", "ASSETS = {",
             f'    "index.html": ("text/html; charset=utf-8", {literal(html)}.encode()),',
             f'    "app.css": ("text/css; charset=utf-8", {literal(css)}.encode()),',
             f'    "app.js": ("application/javascript; charset=utf-8", {literal(js)}.encode()),']
    for name, ctype in (("manifest.webmanifest", "application/manifest+json"), ("sw.js", "application/javascript; charset=utf-8")):
        lines.append(f'    "{name}": ("{ctype}", {literal((SRC / "web" / name).read_text(encoding="utf-8"))}.encode()),')
    for icon in sorted((SRC / "web/icons").glob("*.png")):
        lines.append(f'    "{icon.name}": ("image/png", base64.b64decode("""\n{base64.encodebytes(icon.read_bytes()).decode()}""")),')
    for font in sorted((SRC / "web/fonts").glob("*.woff2")):
        lines.append(f'    "{font.name}": ("font/woff2", base64.b64decode("""\n{base64.encodebytes(font.read_bytes()).decode()}""")),')
    return "\n".join(lines + ["}"]) + "\n"


def protocols():
    return json.loads((SRC / "protocols.json").read_text(encoding="utf-8"))


def protocol_tables():
    """src/protocols.json as bash arrays, so shell and Python share one list."""
    ps = protocols()
    lines = ["# Generated from src/protocols.json", f'TYPES="{" ".join(p["id"] for p in ps)}"']
    for var, key in (("NAME", "name"), ("KIND", "kind"), ("DEV", "dev"), ("NET", "net"), ("OVERHEAD", "overhead"), ("ENCAP", "encap"),
                     ("PROTO", "proto"), ("VIA", "via"), ("DIAL", "dial"), ("DEPS", "deps")):
        lines.append(f"declare -A P_{var}=(" + " ".join(f"[{p['id']}]='{p.get(key, '')}'" for p in ps) + ")")
    return "\n".join(lines) + "\n"


def backhaul():
    return json.loads((SRC / "backhaul.json").read_text(encoding="utf-8"))


def backhaul_tables():
    """src/backhaul.json (tuning parameters and profiles of the bh-* types) as bash arrays."""
    b = backhaul()
    keys = " ".join(p["key"] for p in b["params"])
    lines = ["# Generated from src/backhaul.json", f'BH_KEYS="{keys}"']
    for var, key in (("TOML", "toml"), ("SIDE", "side"), ("MIN", "min"), ("MAX", "max"), ("DEF", "def")):
        lines.append(f"declare -A BH_{var}=(" + " ".join(f"[{p['key']}]='{p[key]}'" for p in b["params"]) + ")")
    for var, key in (("BOOL", "bool"), ("MUX", "mux"), ("TCPONLY", "tcp_only")):
        lines.append(f"declare -A BH_{var}=(" + " ".join(f"[{p['key']}]='{1 if p.get(key) else ''}'" for p in b["params"]) + ")")
    lines.append("declare -A BH_PROFILE=(" + " ".join(
        f"[{p['id']}]='" + " ".join(f"{k}={v}" for k, v in p["set"].items()) + "'" for p in b["profiles"]) + ")")
    return "\n".join(lines) + "\n"


def protocol_dict():
    return ('PROTOCOLS = {p["id"]: p for p in json.loads(r"""' + json.dumps(protocols(), ensure_ascii=False) + '""")}\nTYPES = tuple(PROTOCOLS)\n'
            'BACKHAUL = json.loads(r"""' + json.dumps(backhaul(), ensure_ascii=False) + '""")\n')


def helper():
    parts = sorted((SRC / "helper").glob("*.py"))
    body = [p.read_text(encoding="utf-8").rstrip("\n") + "\n" for p in parts]
    return "\n\n".join(body[:1] + [protocol_dict()] + body[1:-1] + [assets(), body[-1]])


def build():
    parts = sorted((SRC / "cli").glob("*.sh"))
    body = [p.read_text(encoding="utf-8").rstrip("\n") + "\n" for p in parts]
    heredoc = "emit_helper() {\ncat <<'SUTAW_PY_EOF'\n" + helper() + "SUTAW_PY_EOF\n}\n"
    return "\n".join(body[:1] + [protocol_tables(), backhaul_tables()] + body[1:-1] + [heredoc, body[-1]])


if __name__ == "__main__":
    text = build()
    if "--check" in sys.argv:
        if not OUT.exists() or OUT.read_text(encoding="utf-8") != text:
            raise SystemExit("sutaw-gre.sh is out of date: run tools/build.py")
        print("sutaw-gre.sh is up to date")
    else:
        OUT.write_text(text, encoding="utf-8")
        OUT.chmod(0o755)
        print(f"wrote {OUT.name}: {len(text) // 1024} KB")
