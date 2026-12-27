// Records screenshots of the app with Playwright and stitches them into
// docs/demo.gif. Run after `npm run build`; it serves dist/ itself.
//   node scripts/record-demo.mjs [outDir]
import { chromium } from 'playwright';
import { createServer } from 'node:http';
import { readFile, writeFile, mkdir } from 'node:fs/promises';
import { extname, join, resolve } from 'node:path';
import gifenc from 'gifenc';
import { PNG } from 'pngjs';

const { GIFEncoder, quantize, applyPalette } = gifenc;

const dist = resolve(import.meta.dirname, '..', 'dist');
const out = resolve(process.argv[2] ?? join(import.meta.dirname, '..', '..', 'docs'));
await mkdir(join(out, 'frames'), { recursive: true });

const types = { '.html': 'text/html', '.js': 'text/javascript', '.css': 'text/css', '.wasm': 'application/wasm', '.svg': 'image/svg+xml' };
const server = createServer(async (req, res) => {
  let path = decodeURIComponent(new URL(req.url, 'http://x').pathname);
  if (path.endsWith('/')) path += 'index.html';
  try {
    const body = await readFile(join(dist, path));
    res.writeHead(200, { 'content-type': types[extname(path)] ?? 'application/octet-stream' });
    res.end(body);
  } catch {
    res.writeHead(404).end();
  }
}).listen(4317);

const browser = await chromium.launch();
const page = await browser.newPage({ viewport: { width: 1280, height: 930 }, deviceScaleFactor: 1 });
page.on('pageerror', (e) => console.error('page error:', e.message));
page.on('console', (m) => m.type() === 'error' && console.error('console:', m.text()));
await page.goto('http://localhost:4317/');
await page.waitForSelector('.card', { timeout: 30000 });
await page.waitForTimeout(600);

let n = 0;
const frames = []; // [file, seconds]
async function shot(name, hold = 1) {
  const file = join(out, 'frames', `${String(n++).padStart(2, '0')}-${name}.png`);
  await page.screenshot({ path: file });
  frames.push([file, hold]);
  console.log('captured', file);
}

await shot('start', 3);
for (const [id, label] of [['join-order', 'join'], ['correlation', 'corr'], ['non-sargable', 'func']]) {
  await page.click(`button[data-ch="${id}"][data-v="slow"]`);
  await page.waitForTimeout(900);
  await shot(`${label}-slow`, 4);
  await page.click(`button[data-ch="${id}"][data-v="fast"]`);
  await page.waitForTimeout(900);
  await shot(`${label}-fast`, 4);
}
await page.click('.card.sev-bad, .card.sev-warn, .card');
await page.waitForTimeout(300);
await shot('inspector', 3);
await page.click('button[data-tab="search"]');
await page.waitForTimeout(200);
await page.locator('.right > .panel').last().screenshot({ path: join(out, 'frames', 'search-tab.png') });
await page.screenshot({ path: join(out, 'screenshot.png') });

// The explainer section, for the README.
await page.locator('#explainer').screenshot({ path: join(out, 'frames', 'explainer.png') });

await browser.close();
server.close();

// Encode the GIF in plain JavaScript (no ffmpeg needed).
const gif = GIFEncoder();
for (const [file, seconds] of frames) {
  const png = PNG.sync.read(await readFile(file));
  const palette = quantize(png.data, 256);
  const index = applyPalette(png.data, palette);
  gif.writeFrame(index, png.width, png.height, { palette, delay: seconds * 1000 });
}
gif.finish();
await writeFile(join(out, 'demo.gif'), gif.bytes());
console.log('wrote', join(out, 'demo.gif'));
