// Draws the four-dot mark as SVG and PNG app icons with no external tools:
// a tiny rasteriser (4x4 supersampling) and a PNG encoder on node:zlib.
//   node scripts/make-icons.mjs
import { deflateSync } from "node:zlib";
import { writeFileSync } from "node:fs";

const OUT = new URL("../public/", import.meta.url);
const BG = [0x1a, 0x18, 0x14];
const DOT = [0xf5, 0xb0, 0x4c];

// Geometry on a 0..1 square. Four dots in a row, the brand's tittles.
const DOTS = [0.2, 0.4, 0.6, 0.8].map((x) => ({ x, y: 0.5, r: 0.075 }));

function svg() {
  const dots = DOTS.map((d) => `<circle cx="${d.x * 512}" cy="${d.y * 512}" r="${d.r * 512}" fill="#F5B04C"/>`).join("");
  return `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 512 512"><rect width="512" height="512" rx="112" fill="#1A1814"/>${dots}</svg>\n`;
}

function insideRoundRect(x, y, radius) {
  const cx = Math.min(Math.max(x, radius), 1 - radius);
  const cy = Math.min(Math.max(y, radius), 1 - radius);
  return (x - cx) ** 2 + (y - cy) ** 2 <= radius ** 2;
}

function raster(size, { rounded, scale }) {
  const px = Buffer.alloc(size * size * 4);
  const S = 4;
  for (let j = 0; j < size; j++) {
    for (let i = 0; i < size; i++) {
      let bg = 0;
      let dot = 0;
      for (let sy = 0; sy < S; sy++) {
        for (let sx = 0; sx < S; sx++) {
          const x = (i + (sx + 0.5) / S) / size;
          const y = (j + (sy + 0.5) / S) / size;
          if (rounded && !insideRoundRect(x, y, 0.22)) continue;
          bg++;
          const ux = 0.5 + (x - 0.5) / scale;
          const uy = 0.5 + (y - 0.5) / scale;
          if (DOTS.some((d) => (ux - d.x) ** 2 + (uy - d.y) ** 2 <= d.r ** 2)) dot++;
        }
      }
      const a = bg / (S * S);
      const t = bg ? dot / bg : 0;
      const o = (j * size + i) * 4;
      for (let c = 0; c < 3; c++) px[o + c] = Math.round(BG[c] * (1 - t) + DOT[c] * t);
      px[o + 3] = Math.round(a * 255);
    }
  }
  return px;
}

const CRC = new Uint32Array(256).map((_, n) => {
  let c = n;
  for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
  return c >>> 0;
});
function crc32(buf) {
  let c = 0xffffffff;
  for (const b of buf) c = CRC[(c ^ b) & 0xff] ^ (c >>> 8);
  return (c ^ 0xffffffff) >>> 0;
}
function chunk(type, data) {
  const len = Buffer.alloc(4);
  len.writeUInt32BE(data.length);
  const td = Buffer.concat([Buffer.from(type), data]);
  const crc = Buffer.alloc(4);
  crc.writeUInt32BE(crc32(td));
  return Buffer.concat([len, td, crc]);
}
function png(size, rgba) {
  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(size, 0);
  ihdr.writeUInt32BE(size, 4);
  ihdr[8] = 8;
  ihdr[9] = 6;
  const rows = Buffer.alloc((size * 4 + 1) * size);
  for (let y = 0; y < size; y++) rgba.copy(rows, y * (size * 4 + 1) + 1, y * size * 4, (y + 1) * size * 4);
  return Buffer.concat([Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]), chunk("IHDR", ihdr), chunk("IDAT", deflateSync(rows, { level: 9 })), chunk("IEND", Buffer.alloc(0))]);
}

writeFileSync(new URL("icon.svg", OUT), svg());
writeFileSync(new URL("icon-192.png", OUT), png(192, raster(192, { rounded: true, scale: 1 })));
writeFileSync(new URL("icon-512.png", OUT), png(512, raster(512, { rounded: true, scale: 1 })));
// Maskable: full bleed, mark inside the 80% safe zone.
writeFileSync(new URL("icon-maskable-512.png", OUT), png(512, raster(512, { rounded: false, scale: 0.8 })));
// Apple draws its own rounded corners.
writeFileSync(new URL("apple-touch-icon.png", OUT), png(180, raster(180, { rounded: false, scale: 0.9 })));
console.log("icons written to public/");
