// Runs inside WebKit with the design's Component class loaded (see Sources/Bake/main.swift).
// For one style it draws every sprite the patch uses with the design's own code, packs them
// into a single atlas, renders the ground, and describes where everything is.
window.bakeStyle = function (styleName) {
  const c = new Component({ style: styleName, density: 100, size: 100 });
  const sk = c.styleKey(), si = c.styleInfo(sk);
  c.silCol = si.sil; c.pale = si.pale; c.silA = si.silA; c.shdA = si.shdA; c.winA = si.winA; c.sz = 1;

  const r = c.rand(7), rd = c.rand(11);
  const greens = ['#80b04e', '#8fbb5b', '#9bc364', '#88b554', '#a6ca70', '#7aab4c', '#94be5e'].map((h) => c.rgb(h));
  const dark = [30, 54, 20], pale = [214, 230, 160];
  const pick = (arr, rr) => arr[Math.floor(rr() * arr.length)];
  const leavesFor = (n, rr) => {
    const a0 = rr() * 360, out = [];
    for (let i = 0; i < n; i++) out.push({ a: a0 + (360 / n) * i + (rr() * 16 - 8), ls: 0.86 + rr() * 0.14, ws: 0.92 + rr() * 0.14, mark: 0.26 + rr() * 0.22 });
    return out.sort(() => rr() - 0.5);
  };
  const S = 160;
  const cells = [];
  const add = (cv) => { cells.push(cv); return cells.length - 1; };
  const blank = () => { const cv = document.createElement('canvas'); cv.width = cv.height = S; return cv; };

  // clovers: the same sets the patch builds (mid layer, top layer, the lucky one)
  const leafSpr = (lv, g, shade, rr) => sk === 'illus' ? c.sprite(S, lv, g, 'leaf') : c.styleSprite(S, lv, sk, rr, shade);
  const makeSet = (n, shade, lift) => {
    const set = [];
    for (let i = 0; i < n; i++) {
      const lv = leavesFor(3, r);
      const g = c.mixc(c.mixc(pick(greens, r), dark, shade), pale, lift);
      const spr = leafSpr(lv, g, shade, r);
      set.push([add(spr), add(c.underSprite(spr, lv)), add(c.sprite(S, lv, g, 'sil')), add(c.sprite(S, lv, g, 'shadow'))]);
    }
    return set;
  };
  const mid = makeSet(16, 0.2, 0);
  const top = makeSet(22, 0, 0.08);
  const luckyLv = leavesFor(4, r), luckyG = c.mixc(greens[2], pale, 0.1);
  const luckySpr = leafSpr(luckyLv, luckyG, 0, r);
  const lucky = [add(luckySpr), add(c.underSprite(luckySpr, luckyLv)), add(c.sprite(S, luckyLv, luckyG, 'sil')), add(c.sprite(S, luckyLv, luckyG, 'shadow'))];

  // flowers and their soft shadow
  const flowers = ['white', 'pink', 'daisy'].map((kind) => add(c.styledFlower(kind, sk, r)));
  const fshd = add(c.softShadow(S));

  // the bottom layer (undergrowth)
  const deep = [];
  for (let i = 0; i < 18; i++) {
    const lv = leavesFor(3, rd), g = c.mixc(pick(greens, rd), dark, 0.42 + rd() * 0.12);
    const spr = sk === 'illus' ? c.sprite(S, lv, g, 'leaf') : c.styleSprite(S, lv, sk, rd, sk === 'real' ? 0.2 : 0.3);
    deep.push([add(spr), add(c.underSprite(spr, lv)), add(c.sprite(S, lv, g, 'sil'))]);
  }

  // white shapes for particles, tinted when drawn
  const petal = blank(); { const x = petal.getContext('2d'); x.fillStyle = '#fff'; x.beginPath(); x.ellipse(80, 80, 79, 39.5, 0, 0, Math.PI * 2); x.fill(); }
  const leaflet = blank(); {
    // a heart-shaped clover leaflet; drawn with k = 64 so the cell spans 2.5k
    const x = leaflet.getContext('2d'), k = 64; x.translate(80, 80); x.fillStyle = '#fff';
    x.beginPath(); x.ellipse(-k * 0.34, -k * 0.1, k * 0.5, k * 0.62, -0.35, 0, Math.PI * 2); x.fill();
    x.beginPath(); x.ellipse(k * 0.34, -k * 0.1, k * 0.5, k * 0.62, 0.35, 0, Math.PI * 2); x.fill();
    x.strokeStyle = 'rgba(70,90,60,0.55)'; x.lineWidth = 3; x.beginPath(); x.moveTo(0, k * 0.55); x.lineTo(0, -k * 0.55); x.stroke();
  }
  const soft = blank(); { const x = soft.getContext('2d'); const g = x.createRadialGradient(80, 80, 0, 80, 80, 80); g.addColorStop(0, 'rgba(255,255,255,1)'); g.addColorStop(1, 'rgba(255,255,255,0)'); x.fillStyle = g; x.fillRect(0, 0, S, S); }
  const disc = blank(); { const x = disc.getContext('2d'); x.fillStyle = '#fff'; x.beginPath(); x.arc(80, 80, 78, 0, Math.PI * 2); x.fill(); }
  const particles = { petal: add(petal), leaflet: add(leaflet), soft: add(soft), disc: add(disc) };

  // pack
  const cols = Math.ceil(Math.sqrt(cells.length)), rows = Math.ceil(cells.length / cols);
  const atlas = document.createElement('canvas'); atlas.width = cols * S; atlas.height = rows * S;
  const ax = atlas.getContext('2d');
  cells.forEach((cv, i) => ax.drawImage(cv, (i % cols) * S, Math.floor(i / cols) * S, S, S));

  // ground, at twice the design size
  const ground = document.createElement('canvas'); ground.width = 2880; ground.height = 1800;
  const b = ground.getContext('2d'); b.scale(2, 2);
  const gr = c.rand(7);
  if (sk === 'illus') {
    b.fillStyle = '#3a5c27'; b.fillRect(0, 0, 1440, 900);
    for (let i = 0; i < 2600; i++) {
      b.fillStyle = gr() < 0.5 ? 'rgba(18,30,12,0.35)' : 'rgba(120,140,80,0.16)';
      b.fillRect(gr() * 1440, gr() * 900, 1 + gr() * 3, 1 + gr() * 3);
    }
  } else c.styleGround(b, sk, gr);
  c.groundTexture(b, sk, gr);

  return {
    atlas: atlas.toDataURL('image/png'),
    ground: ground.toDataURL('image/jpeg', 0.9),
    meta: { style: styleName, key: sk, cell: S, cols, rows, info: si, mid, top, lucky, flowers, fshd, deep, particles },
  };
};
