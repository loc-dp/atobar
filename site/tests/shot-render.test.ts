// @vitest-environment happy-dom
//
// How the built page draws the screenshots: which file each density gets, and what each
// transparent capture sits on. Run `ATOBAR_OFFLINE=1 npm run build` first.
import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { describe, expect, it } from 'vitest';
import { shotKind, shotNames, type ShotName } from '../src/lib/shots';

const dist = resolve(__dirname, '../dist');
const shotsDir = resolve(__dirname, '../src/assets/shots');
const sha = (bytes: Buffer) => createHash('sha256').update(bytes).digest('hex');
const distFile = (url: string) => readFileSync(resolve(dist, url.replace(/^\/atobar\//, '')));
const source = (lang: string, scheme: string, file: string) => sha(readFileSync(resolve(shotsDir, lang, scheme, file)));

function parse(file: string): Document {
  // happy-dom prints a stack trace for every <link rel="stylesheet"> it cannot fetch. These
  // assertions read markup only, so leave the stylesheet links out.
  const html = readFileSync(resolve(dist, file), 'utf8').replace(/<link\b[^>]*\brel="stylesheet"[^>]*>/g, '');
  const doc = new DOMParser().parseFromString(html, 'text/html');
  return doc as unknown as Document;
}

/** "a.webp 1x, b.webp 2x" -> { '1x': 'a.webp', '2x': 'b.webp' } */
function candidates(srcset: string | null): Record<string, string> {
  const out: Record<string, string> = {};
  for (const entry of (srcset ?? '').split(',')) {
    const [url, density] = entry.trim().split(/\s+/);
    if (url) out[density] = url;
  }
  return out;
}

const pages = [
  { file: 'index.html', lang: 'en' },
  { file: 'vi/index.html', lang: 'vi' },
];

for (const page of pages) {
  describe(`screenshots in ${page.file}`, () => {
    const doc = parse(page.file);
    const pictures = [...doc.querySelectorAll<HTMLElement>('picture[data-shot]')];

    it('marks every picture with its shot name and the manifest kind', () => {
      expect(pictures.length).toBeGreaterThan(30);
      for (const picture of pictures) {
        const name = picture.dataset.shot as ShotName;
        expect(shotNames, name).toContain(name);
        expect(picture.dataset.kind, name).toBe(shotKind(name));
      }
    });

    it('serves the lossless @1x render as the 1x candidate and the @2x render as the 2x one, unchanged', () => {
      for (const picture of pictures) {
        const name = picture.dataset.shot!;
        const img = picture.querySelector('img')!;
        const { '1x': one, '2x': two } = candidates(img.getAttribute('srcset'));
        expect(img.getAttribute('src'), name).toBe(one);
        // The <img> carries the light file unless the picture is pinned to dark (no <source>).
        const pinnedDark = sha(distFile(two)) === source(page.lang, 'dark', `${name}.webp`);
        const scheme = pinnedDark ? 'dark' : 'light';
        expect(sha(distFile(two)), `${name} 2x`).toBe(source(page.lang, scheme, `${name}.webp`));
        expect(sha(distFile(one)), `${name} 1x`).toBe(source(page.lang, scheme, `${name}@1x.webp`));
        for (const el of picture.querySelectorAll('source')) {
          expect(el.getAttribute('media'), name).toBe('(prefers-color-scheme: dark)');
          const dark = candidates(el.getAttribute('srcset'));
          expect(sha(distFile(dark['1x'])), `${name} dark 1x`).toBe(source(page.lang, 'dark', `${name}@1x.webp`));
          expect(sha(distFile(dark['2x'])), `${name} dark 2x`).toBe(source(page.lang, 'dark', `${name}.webp`));
        }
      }
    });

    it('puts every popover and the fan curve editor on the popover material', () => {
      const onMaterial = pictures.filter((p) => p.dataset.kind === 'popover' || p.dataset.shot === 'fan-curve-editor');
      expect(onMaterial.length).toBeGreaterThan(20);
      for (const picture of onMaterial) {
        expect(picture.closest('.mac-material'), picture.dataset.shot).not.toBeNull();
      }
    });

    it('puts every menu bar strip on the menu bar material', () => {
      const strips = pictures.filter((p) => p.dataset.kind === 'menubar');
      // Each style strip is drawn twice: in the stage's menu bar and in the preview under its control
      expect(strips.map((p) => p.dataset.shot).sort()).toEqual([
        'menubar-all',
        'menubar-all',
        'menubar-compact',
        'menubar-compact',
        'menubar-themes',
        'menubar-variants',
        'menubar-variants',
      ]);
      for (const picture of strips) {
        expect(picture.closest('.mac-bar'), picture.dataset.shot).not.toBeNull();
      }
    });

    it('draws the hero popover and menu bar on the materials too', () => {
      expect(doc.querySelector('.ld-popover')?.classList.contains('mac-material')).toBe(true);
      expect(doc.querySelector('.ld-menubar')?.classList.contains('mac-bar')).toBe(true);
    });

    it('leaves windows and the HUD off the material (they carry their own)', () => {
      for (const picture of pictures) {
        if (picture.dataset.kind === 'window' || picture.dataset.shot?.startsWith('hud-')) {
          expect(picture.closest('.mac-material'), picture.dataset.shot).toBeNull();
        }
      }
    });
  });
}
