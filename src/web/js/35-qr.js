// ---------------- QR code (ISO 18004, byte mode, level L, versions 1-10) for the two-step login secret, drawn locally
function qrMatrix(text) {
  const data = [...new TextEncoder().encode(text)], EC = [7, 10, 15, 20, 26, 18, 20, 24, 30, 18], BL = [1, 1, 1, 1, 1, 2, 2, 2, 2, 4], ALL = [26, 44, 70, 100, 134, 172, 196, 242, 292, 346];
  const v = ALL.findIndex((n, i) => n - EC[i] * BL[i] >= data.length + (i > 8 ? 3 : 2)) + 1;
  if (!v) throw new Error("too long");
  const ec = EC[v - 1], nb = BL[v - 1], room = ALL[v - 1] - ec * nb, size = 17 + 4 * v;
  let bits = "0100" + data.length.toString(2).padStart(v > 9 ? 16 : 8, "0") + data.map((b) => b.toString(2).padStart(8, "0")).join("");
  bits += "0".repeat(Math.min(4, room * 8 - bits.length)); bits += "0".repeat((8 - bits.length % 8) % 8);
  const words = bits.match(/.{8}/g).map((b) => parseInt(b, 2)); for (let i = 0; words.length < room; i++) words.push(i % 2 ? 17 : 236);
  // Reed-Solomon over GF(256)
  const exp = [], log = []; for (let i = 0, x = 1; i < 255; i++) { exp[i] = x; log[x] = i; x = x << 1 ^ (x > 127 ? 0x11d : 0); }
  const mul = (a, b) => a && b ? exp[(log[a] + log[b]) % 255] : 0;
  let gen = [1]; for (let i = 0; i < ec; i++) { const g = [...gen, 0]; gen.forEach((c, j) => { g[j + 1] ^= mul(c, exp[i]); }); gen = g; }
  const blocks = [], short = Math.floor(room / nb), long = room % nb;
  for (let i = 0, at = 0; i < nb; i++) {
    const d = words.slice(at, at += short + (i >= nb - long ? 1 : 0)), rem = [...d, ...Array(ec).fill(0)];
    for (let j = 0; j < d.length; j++) { const f = rem[j]; if (f) gen.forEach((c, k) => { rem[j + k] ^= mul(c, f); }); }
    blocks.push([d, rem.slice(d.length)]);
  }
  const out = []; for (let i = 0; i <= short; i++) for (const b of blocks) if (i < b[0].length) out.push(b[0][i]);
  for (let i = 0; i < ec; i++) for (const b of blocks) out.push(b[1][i]);
  const m = Array.from({ length: size }, () => Array(size).fill(null)), put = (y, x, on) => { if (y >= 0 && x >= 0 && y < size && x < size) m[y][x] = on ? 1 : 0; };
  for (const [cy, cx] of [[3, 3], [3, size - 4], [size - 4, 3]]) for (let y = -4; y < 5; y++) for (let x = -4; x < 5; x++) { const r = Math.max(Math.abs(y), Math.abs(x)); put(cy + y, cx + x, r !== 2 && r !== 4); }
  const al = v < 2 ? [] : v < 7 ? [6, 10 + 4 * v] : [6, 8 + 2 * v, 10 + 4 * v];
  for (const cy of al) for (const cx of al) if (m[cy][cx] === null) for (let y = -2; y < 3; y++) for (let x = -2; x < 3; x++) put(cy + y, cx + x, Math.max(Math.abs(y), Math.abs(x)) !== 1);
  for (let i = 8; i < size - 8; i++) { m[6][i] = m[i][6] = (i + 1) % 2; }
  const bch = (d, poly, n) => { let r = d << n; const top = poly.toString(2).length; while (r.toString(2).length >= top) r ^= poly << r.toString(2).length - top; return d << n | r; };
  const fmt = bch(8, 0x537, 10) ^ 0x5412;  // level L, mask 0
  for (let i = 0; i < 15; i++) {
    const b = fmt >> i & 1;
    put(i < 6 ? i : i < 8 ? i + 1 : size - 15 + i, 8, b); put(8, i < 8 ? size - 1 - i : i < 9 ? 7 : 14 - i, b);
  }
  m[size - 8][8] = 1;
  if (v > 6) { const ver = bch(v, 0x1f25, 12); for (let i = 0; i < 18; i++) { const a = Math.floor(i / 3), b = size - 11 + i % 3; m[a][b] = m[b][a] = ver >> i & 1; } }
  const stream = out.map((b) => b.toString(2).padStart(8, "0")).join(""); let at = 0;
  for (let x = size - 1, up = true; x > 0; x -= 2, up = !up) { if (x === 6) x--; for (let i = 0; i < size; i++) { const y = up ? size - 1 - i : i; for (const c of [x, x - 1]) if (m[y][c] === null) m[y][c] = +(stream[at++] || 0) ^ ((y + c) % 2 ? 0 : 1); } }
  return m;
}
function qrSvg(text) {
  const m = qrMatrix(text), n = m.length + 8;
  return svg("svg", { class: "qr", viewBox: `0 0 ${n} ${n}`, role: "img", "aria-label": "کد QR" }, svg("rect", { width: n, height: n, fill: "#fff" }), svg("path", { fill: "#000", d: m.flatMap((r, y) => r.map((on, x) => on ? `M${x + 4} ${y + 4}h1v1h-1z` : "")).join("") }));
}
