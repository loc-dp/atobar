import { afterAll, beforeAll, describe, expect, it, vi } from 'vitest';
import { altLocale, localePath, t, untranslatedSegments } from '../src/i18n';

describe('i18n helpers', () => {
  // Vitest's default BASE_URL is '/'; use the real site base from astro.config.mjs.
  beforeAll(() => vi.stubEnv('BASE_URL', '/atobar'));
  afterAll(() => vi.unstubAllEnvs());

  it('returns a translated string per locale', () => {
    expect(t('en', 'hero.download')).toBe('Download for Mac');
    expect(t('vi', 'hero.download')).toBe('Tải về cho Mac');
    expect(t('vi', 'hero.subhead')).not.toBe(t('en', 'hero.subhead'));
  });

  it('throws on a missing key', () => {
    expect(() => t('en', 'nope.missing')).toThrow(/nope\.missing/);
    expect(() => t('vi', 'hero')).toThrow(/hero/);
  });

  it('builds locale paths under the site base', () => {
    expect(localePath('en')).toBe('/atobar/');
    expect(localePath('vi')).toBe('/atobar/vi/');
    expect(localePath('vi', 'download')).toBe('/atobar/vi/#download');
    expect(localePath('en', '#download')).toBe('/atobar/#download');
  });

  it('swaps locales', () => {
    expect(altLocale('en')).toBe('vi');
    expect(altLocale('vi')).toBe('en');
  });

  it('splits out brand, OS and file names so they can carry translate="no"', () => {
    expect(untranslatedSegments('Get AtoBar.dmg and SHA256SUMS.txt for macOS. AtoBar is free.')).toEqual([
      { text: 'Get ', keep: false },
      { text: 'AtoBar.dmg', keep: true },
      { text: ' and ', keep: false },
      { text: 'SHA256SUMS.txt', keep: true },
      { text: ' for ', keep: false },
      { text: 'macOS', keep: true },
      { text: '. ', keep: false },
      { text: 'AtoBar', keep: true },
      { text: ' is free.', keep: false },
    ]);
    expect(untranslatedSegments('It should print AtoBar.dmg: OK.')).toEqual([
      { text: 'It should print ', keep: false },
      { text: 'AtoBar.dmg: OK', keep: true },
      { text: '.', keep: false },
    ]);
    expect(untranslatedSegments('Localizable.strings, SECURITY.md')).toEqual([
      { text: 'Localizable.strings', keep: true },
      { text: ', ', keep: false },
      { text: 'SECURITY.md', keep: true },
    ]);
    expect(untranslatedSegments('Tải về cho Mac')).toEqual([{ text: 'Tải về cho Mac', keep: false }]);
  });

  it('keeps other app names, Terminal and backticked commands, and nothing that only looks like a name', () => {
    expect(untranslatedSegments('Activity Monitor, Stats and iStat Menus')).toEqual([
      { text: 'Activity Monitor, ', keep: false },
      { text: 'Stats', keep: true },
      { text: ' and ', keep: false },
      { text: 'iStat Menus', keep: true },
    ]);
    expect(untranslatedSegments('Run this in Terminal.')).toEqual([
      { text: 'Run this in ', keep: false },
      { text: 'Terminal', keep: true },
      { text: '.', keep: false },
    ]);
    // Backticks mark a command in running text; they are dropped from the output
    expect(untranslatedSegments('only `status`, `set` and `auto`')).toEqual([
      { text: 'only ', keep: false },
      { text: 'status', keep: true },
      { text: ', ', keep: false },
      { text: 'set', keep: true },
      { text: ' and ', keep: false },
      { text: 'auto', keep: true },
    ]);
    expect(untranslatedSegments('set the fan speeds')).toEqual([{ text: 'set the fan speeds', keep: false }]);
    // Whole names only
    expect(untranslatedSegments('AtoBars')).toEqual([{ text: 'AtoBars', keep: false }]);
    expect(untranslatedSegments('XSECURITY.md')).toEqual([{ text: 'XSECURITY.md', keep: false }]);
    expect(untranslatedSegments('https://github.com/loc-dp/atobar')).toEqual([
      { text: 'https://github.com/loc-dp/atobar', keep: false },
    ]);
    expect(untranslatedSegments('Delete AtoBar.app.')).toEqual([
      { text: 'Delete ', keep: false },
      { text: 'AtoBar.app', keep: true },
      { text: '.', keep: false },
    ]);
  });
});
