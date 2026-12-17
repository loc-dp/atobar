import { execFileSync } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import en from '../src/i18n/en.json';
import vi from '../src/i18n/vi.json';

/**
 * Builds the site once with a release present: tests/fixtures/release.json stands in for GitHub's
 * reply (ATOBAR_RELEASE_FIXTURE), so nothing touches the network. The offline build is covered by
 * build-output.test.ts and sections.test.ts.
 */
const site = resolve(__dirname, '..');
const fixture = resolve(__dirname, 'fixtures/release.json');
const SHA = '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';
const DMG = 'https://github.com/loc-dp/atobar/releases/latest/download/AtoBar.dmg';
const SUMS = 'https://github.com/loc-dp/atobar/releases/latest/download/SHA256SUMS.txt';

let out = '';

beforeAll(() => {
  out = mkdtempSync(join(tmpdir(), 'atobar-release-build-'));
  const env: NodeJS.ProcessEnv = { ...process.env, ATOBAR_RELEASE_FIXTURE: fixture };
  delete env.ATOBAR_OFFLINE;
  delete env.GITHUB_TOKEN;
  delete env.GITHUB_ACTIONS; // release.ts ignores the fixture in CI; this build is local and offline
  execFileSync('npx', ['astro', 'build', '--outDir', out], { cwd: site, env, stdio: 'pipe' });
}, 120_000);

afterAll(() => {
  if (out) rmSync(out, { recursive: true, force: true });
});

const tags = (html: string, name: string) => html.match(new RegExp(`<${name}\\b[^>]*>`, 'g')) ?? [];
const attr = (tag: string, name: string) => tag.match(new RegExp(`\\s${name}="([^"]*)"`))?.[1];
const textOf = (html: string, marker: string, close: string) => {
  const at = html.indexOf(marker);
  expect(at, marker).toBeGreaterThan(-1);
  const start = html.indexOf('>', at) + 1;
  return html.slice(start, html.indexOf(close, start)).replace(/<[^>]*>/g, '').replace(/\s+/g, ' ').trim();
};

const pages = [
  { file: 'index.html', dict: en, count: '12,345', size: '4.3 MB' },
  { file: 'vi/index.html', dict: vi, count: '12.345', size: '4,3 MB' },
];

describe('built with a release (fixture, no network)', () => {
  for (const page of pages) {
    describe(page.file, () => {
      const html = () => readFileSync(join(out, page.file), 'utf8');

      it('points every Download at the DMG', () => {
        const links = tags(html(), 'a').filter((t) => attr(t, 'href') === DMG);
        expect(links.length).toBeGreaterThanOrEqual(4); // nav, hero, install, open source, footer
      });

      it('names the file, its size and version in Install, and links the checksum file', () => {
        const h = html();
        expect(textOf(h, 'data-release-facts', '</p>')).toBe(`AtoBar.dmg · ${page.size} · v9.8.7`);
        const install = h.slice(h.indexOf('id="install"'), h.indexOf('id="first-launch"'));
        // The button names the file in a translate="no" span: compare the text without tags
        expect(install.replace(/<[^>]*>/g, '')).toContain(page.dict.install.step1.download);
        expect(tags(install, 'a').map((t) => attr(t, 'href'))).toContain(SUMS);
        expect(textOf(h, 'data-release-sha', '</p>')).toContain(SHA);
        // The hash is baked in at build time, so the label names the version it belongs to
        expect(textOf(h, 'data-release-sha', '</p>')).toContain(page.dict.install.step2.expected.replace('{version}', '9.8.7'));
      });

      it('lists version, date and download count in the open source band', () => {
        const h = html();
        const facts = [...h.matchAll(/data-fact="([a-z]+)"[^>]*><dt[^>]*>[^<]*<\/dt><dd[^>]*>([^<]*)<\/dd>/g)].map((m) => [m[1], m[2]]);
        expect(facts.map(([k]) => k)).toEqual(['version', 'date', 'downloads', 'languages', 'license']);
        expect(Object.fromEntries(facts)).toMatchObject({ version: 'v9.8.7', downloads: page.count });
      });

      it('shows the version in the footer and the hero', () => {
        const h = html();
        expect(textOf(h, 'class="mono foot__version"', '</p>')).toBe('v9.8.7');
        expect(textOf(h, 'hero__release', '</p>')).toContain('v9.8.7');
      });

      it('names the version and the DMG in the JSON-LD', () => {
        const raw = html().match(/<script type="application\/ld\+json">([\s\S]*?)<\/script>/)?.[1] ?? '';
        const data = JSON.parse(raw);
        expect(data.softwareVersion).toBe('9.8.7');
        expect(data.downloadUrl).toBe(DMG);
        expect(raw).not.toMatch(/aggregateRating|ratingValue/);
      });

      it('renders no placeholder values', () => {
        expect(html()).not.toMatch(/undefined|NaN|\bvnull\b|Invalid Date/);
      });
    });
  }
});
