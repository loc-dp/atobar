import en from './en.json';
import vi from './vi.json';

// Rule: every JSON leaf is a string. Lists are keyed objects (faq.q1.q, faq.q1.a), never arrays;
// scripts/check-i18n.mjs enforces this.
export type Locale = 'en' | 'vi';

export const locales: readonly Locale[] = ['en', 'vi'];
export const defaultLocale: Locale = 'en';

const dictionaries: Record<Locale, unknown> = { en, vi };

function lookup(locale: Locale, key: string): string | undefined {
  let node: unknown = dictionaries[locale];
  for (const part of key.split('.')) {
    if (node === null || typeof node !== 'object' || !(part in node)) return undefined;
    node = (node as Record<string, unknown>)[part];
  }
  return typeof node === 'string' ? node : undefined;
}

/** Looks up a string; `{name}` placeholders are filled from `vars`. Throws on a missing key. */
export function t(locale: Locale, key: string, vars?: Record<string, string | number>): string {
  const value = lookup(locale, key);
  if (value === undefined) throw new Error(`Missing i18n key "${key}" for locale "${locale}"`);
  if (!vars) return value;
  return value.replace(/\{(\w+)\}/g, (match, name: string) =>
    name in vars ? String(vars[name]) : match,
  );
}

/** Root-relative path to a locale's page, always under the site base (e.g. `/atobar/vi/#download`). */
export function localePath(locale: Locale, hash?: string): string {
  const base = import.meta.env.BASE_URL.replace(/\/+$/, '');
  const prefix = locale === defaultLocale ? '' : `${locale}/`;
  const fragment = hash ? `#${hash.replace(/^#/, '')}` : '';
  return `${base}/${prefix}${fragment}`;
}

export function altLocale(locale: Locale): Locale {
  return locale === 'en' ? 'vi' : 'en';
}

/**
 * Names machine translation must leave alone: the brand, the OS, other apps and the file names the
 * copy mentions, each as a whole name (not inside a longer word or file name). Longer names come
 * first, so `AtoBar.dmg` is one name, not `AtoBar` plus `.dmg`. A command in running text is
 * written in backticks in the JSON (`set`), because words like "set" are only commands there.
 */
const NAMES = [
  'AtoBar\\.dmg: OK',
  'AtoBar\\.dmg',
  'AtoBar\\.app',
  'SHA256SUMS\\.txt',
  'Localizable\\.strings',
  'SECURITY\\.md',
  'AtoBar',
  'macOS',
  'iStat Menus',
  'Stats',
  'Terminal',
];
const UNTRANSLATED = new RegExp(`\`([^\`]+)\`|(?<![\\w.-])(?:${NAMES.join('|')})(?![\\w-])`, 'g');

export interface Segment {
  text: string;
  /** Render with translate="no". */
  keep: boolean;
}

/** Splits a translated string into plain runs and names that carry translate="no" (see Text.astro). */
export function untranslatedSegments(text: string): Segment[] {
  const out: Segment[] = [];
  let last = 0;
  for (const match of text.matchAll(UNTRANSLATED)) {
    const at = match.index ?? 0;
    if (at > last) out.push({ text: text.slice(last, at), keep: false });
    out.push({ text: match[1] ?? match[0], keep: true });
    last = at + match[0].length;
  }
  if (last < text.length) out.push({ text: text.slice(last), keep: false });
  return out;
}
