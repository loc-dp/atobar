import { existsSync, readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { describe, expect, it } from 'vitest';
import en from '../src/i18n/en.json';
import vi from '../src/i18n/vi.json';
import { t } from '../src/i18n';
import { shotKind, shotNames, shotSources } from '../src/lib/shots';

const shotsDir = resolve(__dirname, '../src/assets/shots');
const manifest = JSON.parse(readFileSync(resolve(shotsDir, 'manifest.json'), 'utf8')) as {
  langs: string[];
  shots: { name: string; width: number; height: number; kind: string }[];
};
const names = manifest.shots.map((s) => s.name);

describe('screenshot assets', () => {
  it('lists the shots from the manifest', () => {
    expect(manifest.langs).toEqual(['en', 'vi']);
    expect(names).toHaveLength(36);
    expect([...shotNames].sort()).toEqual([...names].sort());
  });

  it('has all eight files (en|vi x light|dark x @2x|@1x) for every manifest name', () => {
    const missing: string[] = [];
    for (const name of names) {
      for (const lang of manifest.langs) {
        for (const scheme of ['light', 'dark']) {
          for (const file of [`${name}.webp`, `${name}@1x.webp`]) {
            if (!existsSync(resolve(shotsDir, lang, scheme, file))) missing.push(`${lang}/${scheme}/${file}`);
          }
        }
      }
    }
    expect(missing).toEqual([]);
  });

  it('keeps @2x at the manifest size and @1x at exactly half, both lossless', () => {
    for (const { name, width, height } of manifest.shots) {
      for (const lang of manifest.langs) {
        for (const scheme of ['light', 'dark']) {
          const two = webpInfo(resolve(shotsDir, lang, scheme, `${name}.webp`));
          const one = webpInfo(resolve(shotsDir, lang, scheme, `${name}@1x.webp`));
          const id = `${lang}/${scheme}/${name}`;
          expect([two.width, two.height], `${id}.webp`).toEqual([width, height]);
          expect([one.width, one.height], `${id}@1x.webp`).toEqual([width / 2, height / 2]);
          expect(two.lossless && one.lossless, `${id} lossless`).toBe(true);
        }
      }
    }
  });
});

/** Size and encoding of a WebP file, from its RIFF chunks (VP8L = lossless, VP8 = lossy). */
function webpInfo(file: string): { width: number; height: number; lossless: boolean } {
  const b = readFileSync(file);
  expect(b.toString('ascii', 0, 4) + b.toString('ascii', 8, 12), file).toBe('RIFFWEBP');
  let lossy = false;
  let lossless = false;
  let size: [number, number] | undefined;
  for (let at = 12; at + 8 <= b.length; ) {
    const tag = b.toString('ascii', at, at + 4);
    const len = b.readUInt32LE(at + 4);
    const data = at + 8;
    if (tag === 'VP8L') {
      lossless = true;
      const bits = b.readUInt32LE(data + 1);
      size ??= [(bits & 0x3fff) + 1, ((bits >> 14) & 0x3fff) + 1];
    } else if (tag === 'VP8 ') {
      lossy = true;
    } else if (tag === 'VP8X') {
      size = [b.readUIntLE(data + 4, 3) + 1, b.readUIntLE(data + 7, 3) + 1];
    }
    at = data + len + (len & 1);
  }
  expect(size, file).toBeDefined();
  return { width: size![0], height: size![1], lossless: lossless && !lossy };
}

describe('screenshot alt text', () => {
  it('has an alt string for every shot in both languages', () => {
    for (const [lang, dict] of [['en', en], ['vi', vi]] as const) {
      const alt = (dict as unknown as { alt: Record<string, unknown> }).alt;
      expect(Object.keys(alt).sort(), lang).toEqual([...names].sort());
      for (const name of names) {
        const text = t(lang, `alt.${name}`);
        expect(text.trim(), `${lang} alt.${name}`).not.toBe('');
        expect(text.length, `${lang} alt.${name} length`).toBeLessThanOrEqual(125);
        expect(text, `${lang} alt.${name}`).not.toMatch(/^screenshot/i);
      }
    }
  });

  it('writes distinct alt text per shot', () => {
    for (const lang of ['en', 'vi'] as const) {
      const texts = names.map((n) => t(lang, `alt.${n}`));
      expect(new Set(texts).size, lang).toBe(texts.length);
    }
  });
});

describe('shotSources', () => {
  it('returns 1x dimensions (half the @2x manifest size)', () => {
    const popover = manifest.shots.find((s) => s.name === 'popover-cpu')!;
    const viSrc = shotSources('popover-cpu', 'vi');
    expect(viSrc.width).toBe(popover.width / 2);
    expect(viSrc.height).toBe(popover.height / 2);
  });

  it('returns the light and dark files, each as a 1x and a 2x image, for each locale', () => {
    for (const name of shotNames) {
      for (const locale of ['en', 'vi'] as const) {
        const { light, dark } = shotSources(name, locale);
        for (const [scheme, files] of [['light', light], ['dark', dark]] as const) {
          expect(files.x1, `${locale}/${scheme}/${name}@1x`).toBeTruthy();
          expect(files.x2, `${locale}/${scheme}/${name}`).toBeTruthy();
          expect(files.x1).not.toBe(files.x2);
        }
        expect(light.x1).not.toBe(dark.x1);
        expect(light.x2).not.toBe(dark.x2);
      }
    }
  });

  it('exposes the manifest kind', () => {
    expect(shotKind('menubar-all')).toBe('menubar');
    expect(shotKind('popover-gpu')).toBe('popover');
    expect(shotKind('hud-grid')).toBe('panel');
    expect(shotKind('settings-about')).toBe('window');
  });
});
