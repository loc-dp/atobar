// Page weight budgets, measured on the built site (dist) in a real browser.
//
//   npm run build && node scripts/budget.mjs
//
// Serves dist with `astro preview` on a free port, loads each page the way a visitor's browser
// does and adds up the bytes. Text (HTML, CSS, JS, SVG, JSON) counts at its gzip size, which is
// what GitHub Pages sends; fonts and images are already compressed and count as they are.
//
//   first viewport  <= 250 KB  what a visitor needs to see the first screen: the document, its
//                              CSS, fonts and scripts, and the images that are in the viewport.
//                              Images below the fold do not count, even when Chrome fetches them
//                              early (Ruling R28); the raw total up to the load event is
//                              reported next to it for information.
//   island JS       <=  25 KB  every script of the page, gzipped (module files and inline code)
//   full page       <= 2.5 MB  everything the page holds after scrolling it end to end and loading every
//                              image it defers (an upper bound: nobody opens every popover)
//
// Measured for each language and colour scheme, on a 1440x900 desktop and a 390x844 phone, at
// device pixel ratio 2 and 1 (1x screens load the lossless @1x files).
// Exits 1 when a budget is breached.
import { spawn } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { createServer } from 'node:net';
import { dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { gzipSync } from 'node:zlib';
import { chromium } from '@playwright/test';

const root = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const KB = 1000;
const LIMITS = { firstViewport: 250 * KB, js: 25 * KB, fullPage: 2500 * KB };

const pages = [
  { name: 'en', path: '/atobar/' },
  { name: 'vi', path: '/atobar/vi/' },
];
const schemes = ['light', 'dark'];
const viewports = [
  { name: 'desktop', width: 1440, height: 900, isMobile: false, hasTouch: false },
  { name: 'phone', width: 390, height: 844, isMobile: true, hasTouch: true },
];
const ratios = [2, 1];

const TEXT = /^(text\/|application\/(javascript|json|xml)|image\/svg\+xml)/;

/** What a response costs on the wire: gzip for text, the bytes themselves for compressed formats. */
async function wireBytes(response) {
  let body;
  try {
    body = await response.body();
  } catch (error) {
    // An unreadable body would silently count as 0 bytes and flatter the budget
    throw new Error(`could not read ${response.url()}: ${error.message}`);
  }
  const type = response.headers()['content-type'] ?? '';
  return TEXT.test(type) ? gzipSync(body, { level: 9 }).length : body.length;
}

function freePort() {
  return new Promise((resolvePort, reject) => {
    const server = createServer();
    server.once('error', reject);
    server.listen(0, '127.0.0.1', () => {
      const { port } = server.address();
      server.close(() => resolvePort(port));
    });
  });
}

async function startPreview() {
  const port = await freePort();
  const child = spawn('npx', ['astro', 'preview', '--ignore-lock', '--host', '127.0.0.1', '--port', String(port)], {
    cwd: root,
    stdio: 'ignore',
  });
  const origin = `http://127.0.0.1:${port}`;
  for (let i = 0; i < 100; i++) {
    try {
      if ((await fetch(`${origin}/atobar/`)).ok) return { origin, stop: () => child.kill('SIGTERM') };
    } catch {
      // not up yet
    }
    await new Promise((r) => setTimeout(r, 200));
  }
  child.kill('SIGTERM');
  throw new Error('astro preview did not start');
}

/** Loads one page and returns the byte counts for it. */
async function measure(browser, origin, page, scheme, viewport, ratio) {
  const context = await browser.newContext({
    viewport: { width: viewport.width, height: viewport.height },
    deviceScaleFactor: ratio,
    isMobile: viewport.isMobile,
    hasTouch: viewport.hasTouch,
    colorScheme: scheme,
    reducedMotion: 'no-preference',
    locale: page.name === 'vi' ? 'vi-VN' : 'en-US',
  });
  const tab = await context.newPage();
  const entries = []; // { url, type, bytes, beforeLoad }
  const pending = [];
  let loaded = false;
  tab.on('load', () => {
    loaded = true;
  });
  tab.on('response', (response) => {
    const beforeLoad = !loaded;
    const type = response.request().resourceType();
    pending.push(
      wireBytes(response).then((bytes) => entries.push({ url: response.url(), type, bytes, beforeLoad })),
    );
  });

  await tab.goto(origin + page.path, { waitUntil: 'load' });
  await tab.waitForLoadState('networkidle');
  await tab.waitForTimeout(500);
  await Promise.all(pending);

  // Which image files are drawn inside the first viewport
  const above = await tab.evaluate(() => {
    const seen = new Set();
    for (const img of document.querySelectorAll('img')) {
      if (!img.currentSrc) continue;
      const rect = img.getBoundingClientRect();
      const style = getComputedStyle(img);
      const drawn = rect.width > 0 && rect.height > 0 && style.visibility !== 'hidden' && style.display !== 'none';
      if (drawn && rect.bottom > 0 && rect.top < window.innerHeight && rect.right > 0 && rect.left < window.innerWidth) {
        seen.add(img.currentSrc);
      }
    }
    return [...seen];
  });
  const inline = await tab.evaluate(() =>
    [...document.querySelectorAll('script:not([src])')]
      .filter((s) => s.type !== 'application/ld+json')
      .map((s) => s.textContent ?? ''),
  );

  const sum = (list) => list.reduce((n, e) => n + e.bytes, 0);
  const firstViewport = entries.filter((e) => e.type !== 'image' || above.includes(e.url) || e.url.endsWith('/favicon.png'));
  // Sanity floor: a first viewport without the font or the hero picture means the measurement
  // missed something (a failed load, a changed selector), not that the page got light
  const sanity = [];
  if (!firstViewport.some((e) => e.type === 'font' && e.bytes > 0)) sanity.push('no font in the first viewport');
  if (!firstViewport.some((e) => e.type === 'image' && above.includes(e.url) && e.bytes > 1000)) sanity.push('no hero image in the first viewport');
  const scripts = entries.filter((e) => e.type === 'script');
  const jsBytes = sum(scripts) + inline.reduce((n, code) => n + gzipSync(Buffer.from(code), { level: 9 }).length, 0);
  const rawAtLoad = sum(entries.filter((e) => e.beforeLoad));

  // Scroll end to end, as a visitor reading the page would
  await tab.evaluate(async () => {
    const step = Math.max(200, window.innerHeight * 0.6);
    for (let y = 0; y < document.documentElement.scrollHeight; y += step) {
      window.scrollTo(0, y);
      await new Promise((r) => setTimeout(r, 120));
    }
    window.scrollTo(0, document.documentElement.scrollHeight);
  });
  await tab.waitForLoadState('networkidle');
  await tab.waitForTimeout(500);
  await Promise.all(pending);
  const scrolled = sum(entries);
  // Worst case: also every image the page holds back until it is used (the other popovers of the
  // hero, the tour's hidden range views), as if the visitor had opened them all
  await tab.evaluate(() => document.querySelectorAll('img').forEach((img) => (img.loading = 'eager')));
  await tab.waitForLoadState('networkidle');
  await tab.waitForTimeout(500);
  await Promise.all(pending);
  const fullPage = sum(entries);

  const byType = {};
  for (const e of firstViewport) byType[e.type] = (byType[e.type] ?? 0) + e.bytes;
  await context.close();
  return { sanity, firstViewport: sum(firstViewport), byType, rawAtLoad, js: jsBytes, scrolled, fullPage };
}

const kb = (n) => `${(n / KB).toFixed(1)} KB`;
const mb = (n) => `${(n / 1e6).toFixed(2)} MB`;

const preview = await startPreview();
const browser = await chromium.launch();
const failures = [];
const rows = [];
try {
  readFileSync(resolve(root, 'dist/index.html'));
  for (const page of pages) {
    for (const scheme of schemes) {
      for (const viewport of viewports) {
        for (const ratio of ratios) {
          const r = await measure(browser, preview.origin, page, scheme, viewport, ratio);
          const label = `${page.name} ${scheme} ${viewport.name} @${ratio}x`;
          rows.push({ label, ...r });
          for (const problem of r.sanity) failures.push(`${label}: ${problem}`);
          if (r.firstViewport > LIMITS.firstViewport) failures.push(`${label}: first viewport ${kb(r.firstViewport)} > ${kb(LIMITS.firstViewport)}`);
          if (r.js > LIMITS.js) failures.push(`${label}: island JS ${kb(r.js)} > ${kb(LIMITS.js)}`);
          if (r.fullPage > LIMITS.fullPage) failures.push(`${label}: full page ${mb(r.fullPage)} > ${mb(LIMITS.fullPage)}`);
        }
      }
    }
  }
} finally {
  await browser.close();
  preview.stop();
}

const pad = (s, n) => String(s).padEnd(n);
console.log(`${pad('page', 28)}${pad('first viewport', 16)}${pad('(raw @load)', 14)}${pad('JS gz', 11)}${pad('scrolled', 11)}${pad('all images', 12)}first viewport by type`);
for (const r of rows) {
  const types = Object.entries(r.byType)
    .sort((a, b) => b[1] - a[1])
    .map(([t, b]) => `${t} ${(b / KB).toFixed(0)}`)
    .join(', ');
  console.log(`${pad(r.label, 28)}${pad(kb(r.firstViewport), 16)}${pad(kb(r.rawAtLoad), 14)}${pad(kb(r.js), 11)}${pad(mb(r.scrolled), 11)}${pad(mb(r.fullPage), 12)}${types}`);
}
const max = (key) => Math.max(...rows.map((r) => r[key]));
console.log(
  `\nWorst case: first viewport ${kb(max('firstViewport'))} (limit ${kb(LIMITS.firstViewport)}), raw load-event total ${kb(max('rawAtLoad'))} (information only), ` +
    `island JS ${kb(max('js'))} (limit ${kb(LIMITS.js)}), full page ${mb(max('fullPage'))} (limit ${mb(LIMITS.fullPage)})`,
);
if (failures.length > 0) {
  console.error(`\nBudget breached:\n${failures.map((f) => `  ${f}`).join('\n')}`);
  process.exit(1);
}
console.log('All budgets met.');
