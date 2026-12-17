#!/usr/bin/env node
/**
 * Renders the social cards: builds the site, serves dist/ under /atobar/ on a free port, screenshots
 * /atobar/og/en/ and /atobar/og/vi/ at 1200x630 with Playwright's Chromium, and writes
 * public/og-en.png and public/og-vi.png. Run from anywhere: `node site/scripts/og.mjs`.
 * Re-run after changing the card, the hero copy or the screenshots, then build again so dist/ carries
 * the new PNGs. The server is this script's own and stops when it finishes, whatever happens.
 */
import { execFileSync } from 'node:child_process';
import { createReadStream, existsSync, statSync } from 'node:fs';
import { createServer } from 'node:http';
import { extname, join, normalize, resolve, sep } from 'node:path';
import { fileURLToPath } from 'node:url';
import { chromium } from '@playwright/test';

const site = resolve(fileURLToPath(new URL('..', import.meta.url)));
const dist = join(site, 'dist');
const BASE = '/atobar/';
const LOCALES = ['en', 'vi'];
const SIZE = { width: 1200, height: 630 };
const TYPES = {
  '.html': 'text/html; charset=utf-8',
  '.css': 'text/css; charset=utf-8',
  '.js': 'text/javascript; charset=utf-8',
  '.json': 'application/json',
  '.png': 'image/png',
  '.webp': 'image/webp',
  '.svg': 'image/svg+xml',
  '.woff2': 'font/woff2',
  '.xml': 'application/xml',
  '.txt': 'text/plain; charset=utf-8',
};

/** dist/ as GitHub Pages serves it: under the base path, folders answer with their index.html. */
function serveDist() {
  const server = createServer((req, res) => {
    const path = decodeURIComponent(new URL(req.url ?? '/', 'http://localhost').pathname);
    if (!path.startsWith(BASE)) {
      res.writeHead(404).end();
      return;
    }
    let file = normalize(join(dist, path.slice(BASE.length)));
    if (file !== dist && !file.startsWith(dist + sep)) {
      res.writeHead(403).end();
      return;
    }
    if (existsSync(file) && statSync(file).isDirectory()) file = join(file, 'index.html');
    if (!existsSync(file)) {
      res.writeHead(404).end();
      return;
    }
    res.writeHead(200, { 'content-type': TYPES[extname(file)] ?? 'application/octet-stream' });
    createReadStream(file).pipe(res);
  });
  // Port 0: the system picks a free port, so this never collides with a running preview server
  return new Promise((done, fail) => {
    server.once('error', fail);
    server.listen(0, '127.0.0.1', () => done(server));
  });
}

execFileSync('npm', ['run', 'build'], { cwd: site, stdio: 'inherit' });

const server = await serveDist();
const { port } = server.address();
let browser;
try {
  browser = await chromium.launch();
  const page = await browser.newPage({ viewport: SIZE, deviceScaleFactor: 1, colorScheme: 'light' });
  for (const locale of LOCALES) {
    const url = `http://127.0.0.1:${port}${BASE}og/${locale}/`;
    const res = await page.goto(url, { waitUntil: 'networkidle' });
    if (!res?.ok()) throw new Error(`${url} answered ${res?.status()}`);
    await page.evaluate(async () => {
      await document.fonts.ready;
      await Promise.all([...document.images].map((img) => img.decode()));
    });
    const out = join(site, 'public', `og-${locale}.png`);
    await page.screenshot({ path: out, clip: { x: 0, y: 0, ...SIZE } });
    console.log(`wrote ${out}`);
  }
} finally {
  await browser?.close();
  await new Promise((done) => server.close(done));
}
