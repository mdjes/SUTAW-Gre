"""Every Persian text the panel can show has an English entry in src/web/en.json."""
import ast
import glob
import html.parser
import json
import os
import re
import unittest

SRC = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "src")
FA = re.compile("[\u0600-\u06ff]")


def squeeze(s):
    return re.sub(r"\s+", " ", s).strip()


def read(*path):
    with open(os.path.join(SRC, *path), encoding="utf-8") as f:
        return f.read()


EN = json.loads(read("web", "en.json"))


class Page(html.parser.HTMLParser):
    def __init__(self):
        super().__init__()
        self.found = []

    def handle_data(self, data):
        self.found.append(data)

    def handle_starttag(self, tag, attrs):
        self.found += [v for k, v in attrs if k in ("placeholder", "title", "aria-label") and v]


def python_strings():
    for path in glob.glob(os.path.join(SRC, "helper", "*.py")):
        with open(path, encoding="utf-8") as f:
            tree = ast.parse(f.read())
        skip = set()
        for n in ast.walk(tree):
            if isinstance(n, (ast.Module, ast.FunctionDef, ast.ClassDef)) and isinstance(n.body[0], ast.Expr):
                skip.add(id(n.body[0].value))
            if isinstance(n, ast.JoinedStr):
                skip.update(id(v) for v in n.values)
                yield "".join(v.value if isinstance(v, ast.Constant) else "{}" for v in n.values)
        for n in ast.walk(tree):
            if isinstance(n, ast.Constant) and isinstance(n.value, str) and id(n) not in skip:
                yield n.value


def data_strings():
    def walk(x):
        if isinstance(x, str):
            yield x
        elif isinstance(x, (dict, list)):
            for v in x.values() if isinstance(x, dict) else x:
                yield from walk(v)
    yield from walk(json.loads(read("protocols.json")))
    yield from walk(json.loads(read("backhaul.json")))
    page = Page()
    page.feed(read("web", "index.html"))
    yield from page.found


class English(unittest.TestCase):
    def missing(self, strings):
        return sorted({squeeze(s) for s in strings if FA.search(s)} - set(EN))

    def test_server_messages(self):
        self.assertEqual(self.missing(python_strings()), [])

    def test_page_and_protocol_texts(self):
        self.assertEqual(self.missing(data_strings()), [])

    def test_panel_code(self):
        keys = "\n".join(EN)
        missing = []
        for path in glob.glob(os.path.join(SRC, "web", "js", "*.js")):
            if os.path.basename(path) == "05-i18n.js":
                continue
            with open(path, encoding="utf-8") as f:
                code = re.sub(r"(?m)^\s*//.*$", "", f.read())
            # A literal is a whole entry or a piece of one that values are put into.
            for m in re.finditer(r'"((?:[^"\\\n]|\\.)*)"', code):
                s = squeeze(re.sub(r"\\u([0-9a-fA-F]{4})", lambda x: chr(int(x.group(1), 16)), m.group(1).replace('\\"', '"')))
                if FA.search(s) and s != "فارسی" and s != "فا" and s not in keys:
                    missing.append(s)
        self.assertEqual(missing, [])

    def test_entries(self):
        for k, v in EN.items():
            self.assertEqual(k.count("{}"), v.count("{}"), k)
            self.assertFalse(FA.search(v.replace("{}", "")), f"{k} -> {v}")


if __name__ == "__main__":
    unittest.main()
