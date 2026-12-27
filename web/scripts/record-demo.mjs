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

const errors = [];
const browser = await chromium.launch();
const page = await browser.newPage({ viewport: { width: 1440, height: 900 }, deviceScaleFactor: 1 });
page.on('pageerror', (e) => errors.push(`page error: ${e.message}`));
page.on('console', (m) => m.type() === 'error' && errors.push(`console: ${m.text()}`));
await page.goto('http://localhost:4317/');
await page.waitForSelector('.card', { timeout: 30000 });
await page.waitForTimeout(600);

let n = 0;
const frames = []; // [file, seconds]
const report = [];
async function shot(name, hold = 1, gif = true) {
  const file = join(out, 'frames', `${String(n++).padStart(2, '0')}-${name}.png`);
  await page.screenshot({ path: file });
  if (gif) frames.push([file, hold]);
  report.push({
    name,
    steps: await page.textContent('#steps'),
    status: await page.textContent('#status'),
    estimates: await page.textContent('#estimates'),
    guided: (await page.textContent('#guided'))?.replace(/\s+/g, ' ').trim(),
  });
  console.log('captured', file);
}

async function settle() {
  await page.waitForTimeout(700);
}

await shot('bad-join-order-slow', 4);
await page.screenshot({ path: join(out, 'screenshot.png') });
await page.click('#schema-btn');
await page.waitForTimeout(300);
await shot('schema-stale', 2, false);
await page.keyboard.press('Escape');
await page.click('#mode [data-mode="fixed"]');
await settle();
await shot('bad-join-order-fixed', 4);
for (const name of ['hidden-index', 'duplicate-rows']) {
  await page.click('#next');
  await settle();
  await shot(`${name}-slow`, 4);
  await page.click('#mode [data-mode="fixed"]');
  await settle();
  await shot(`${name}-fixed`, 4);
}
await page.click('.card');
await page.waitForTimeout(300);
await shot('inspector', 3);
await page.click('#status');
await page.waitForTimeout(300);
await shot('results', 3);
await page.click('#drawer-close');
await page.click('#examples-btn');
await page.waitForTimeout(200);
await shot('examples-menu', 2, false);
await page.keyboard.press('Escape');
await page.click('#schema-btn');
await page.waitForTimeout(200);
await shot('schema', 2, false);
await page.keyboard.press('Escape');
await page.click('#db-btn');
await page.waitForTimeout(200);
await shot('database-menu', 2, false);
await page.keyboard.press('Escape');
await page.click('#examples-btn');
await page.click('[data-more="1"]');
await settle();
await shot('more-query', 2, false);
await page.fill('#editor textarea', 'SELECT nope FROM customers;');
await page.click('#run');
await settle();
await shot('error', 2, false);
await page.setViewportSize({ width: 820, height: 1100 });
await page.waitForTimeout(400);
await shot('narrow', 1, false);

await browser.close();
server.close();
await writeFile(join(out, 'report.json'), JSON.stringify({ errors, report }, null, 2));
if (errors.length) {
  console.error(errors.join('\n'));
  process.exitCode = 1;
}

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
