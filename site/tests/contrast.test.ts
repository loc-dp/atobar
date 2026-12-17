import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { describe, expect, it } from 'vitest';

const css = readFileSync(resolve(__dirname, '../src/styles/tokens.css'), 'utf8');

/** Custom properties with a plain hex value declared in a block of CSS. */
function hexTokens(block: string): Record<string, string> {
  const out: Record<string, string> = {};
  for (const m of block.matchAll(/(--[\w-]+):\s*(#[0-9a-fA-F]{6})\s*;/g)) out[m[1]] = m[2].toLowerCase();
  return out;
}

/** Resolves `--focus-ring: var(--x)` to the hex of `--x` within the given tokens. */
function withFocusRing(block: string, tokens: Record<string, string>): Record<string, string> {
  const ref = block.match(/--focus-ring:\s*var\((--[\w-]+)\)/)?.[1];
  return ref ? { ...tokens, '--focus-ring': tokens[ref] } : tokens;
}

const darkStart = css.indexOf('@media (prefers-color-scheme: dark)');
const lightBlock = css.slice(0, darkStart);
const darkBlock = css.slice(darkStart);
const lightTokens = withFocusRing(lightBlock, hexTokens(lightBlock));
const darkTokens = withFocusRing(darkBlock, { ...hexTokens(lightBlock), ...hexTokens(darkBlock) });

function luminance(hex: string): number {
  const [r, g, b] = [1, 3, 5]
    .map((i) => parseInt(hex.slice(i, i + 2), 16) / 255)
    .map((c) => (c <= 0.03928 ? c / 12.92 : ((c + 0.055) / 1.055) ** 2.4));
  return 0.2126 * r + 0.7152 * g + 0.0722 * b;
}

function ratio(fg: string, bg: string): number {
  const [hi, lo] = [luminance(fg), luminance(bg)].sort((a, b) => b - a);
  return (hi + 0.05) / (lo + 0.05);
}

/** Text tokens that must reach 4.5:1 on both the ground and the surface. */
const textTokens = ['--ink', '--ink-2', '--accent-text', '--ok', '--warn', '--bad'];

const schemes = { light: lightTokens, dark: darkTokens } as const;

describe('spec 5.5 token values', () => {
  it('matches the spec palette', () => {
    expect(lightTokens).toMatchObject({
      '--ground': '#f5f5f3',
      '--surface': '#ffffff',
      '--ink': '#1b1b1a',
      '--ink-2': '#5b5b57',
      '--line': '#e2e1dc',
      '--accent': '#ff5500',
      '--accent-ink': '#151515',
      '--accent-text': '#c73e00',
      '--warn': '#9a5a10',
      '--ok': '#1b7a4b',
      '--bad': '#c23b2b',
      '--focus-ring': '#c73e00',
    });
    expect(darkTokens).toMatchObject({
      '--ground': '#151515',
      '--surface': '#1e1e1e',
      '--ink': '#f2f2f0',
      '--ink-2': '#a3a39e',
      '--line': '#2e2e2c',
      '--accent': '#ff5500',
      '--accent-ink': '#151515',
      '--accent-text': '#ff6a1f',
      '--ok': '#3fbf7f',
      '--warn': '#e8a33d',
      '--bad': '#ef6b5a',
      '--focus-ring': '#ff5500',
    });
  });
});

for (const [scheme, tokens] of Object.entries(schemes)) {
  describe(`contrast, ${scheme} scheme`, () => {
    for (const token of textTokens) {
      for (const bg of ['--ground', '--surface']) {
        it(`${token} on ${bg} is at least 4.5:1`, () => {
          expect(ratio(tokens[token], tokens[bg])).toBeGreaterThanOrEqual(4.5);
        });
      }
    }

    it('--accent-ink on --accent is at least 4.5:1', () => {
      expect(ratio(tokens['--accent-ink'], tokens['--accent'])).toBeGreaterThanOrEqual(4.5);
    });

    it('--accent on --surface reaches 3:1 as a UI colour (fills)', () => {
      expect(ratio(tokens['--accent'], tokens['--surface'])).toBeGreaterThanOrEqual(3);
    });

    for (const bg of ['--ground', '--surface']) {
      it(`--focus-ring on ${bg} is at least 3:1`, () => {
        expect(ratio(tokens['--focus-ring'], tokens[bg])).toBeGreaterThanOrEqual(3);
      });
    }

    it('skip-link ring (--ink) is at least 3:1 on --ground', () => {
      expect(ratio(tokens['--ink'], tokens['--ground'])).toBeGreaterThanOrEqual(3);
    });
  });
}

describe('scheme-pinned palette copies (live desktop demo, open source band)', () => {
  it('equal the light and dark scheme tokens', () => {
    const pins = hexTokens(lightBlock);
    expect(pins['--light-ink']).toBe(lightTokens['--ink']);
    expect(pins['--light-ground']).toBe(lightTokens['--ground']);
    expect(pins['--light-accent-text']).toBe(lightTokens['--accent-text']);
    expect(pins['--light-ok']).toBe(lightTokens['--ok']);
    expect(pins['--dark-ink']).toBe(darkTokens['--ink']);
    expect(pins['--dark-surface']).toBe(darkTokens['--surface']);
    expect(pins['--dark-ok']).toBe(darkTokens['--ok']);
    expect(pins['--dark-ground']).toBe(darkTokens['--ground']);
    expect(pins['--dark-ink-2']).toBe(darkTokens['--ink-2']);
    expect(pins['--dark-line']).toBe(darkTokens['--line']);
  });
});
