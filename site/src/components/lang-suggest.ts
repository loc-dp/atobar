import type { Locale } from '../i18n';

/** localStorage key and value that remember the visitor closed (or followed) the suggestion. */
export const DISMISS_KEY = 'atobar.langSuggest';
export const DISMISS_VALUE = 'dismissed';

/**
 * Whether to offer the Vietnamese page: only on the English page, only when the browser's first
 * language is Vietnamese, and never again once dismissed. The page never redirects on its own.
 */
export function shouldSuggest(pageLocale: Locale, languages: readonly string[], dismissed: boolean): boolean {
  if (pageLocale !== 'en' || dismissed) return false;
  const first = languages[0]?.toLowerCase() ?? '';
  return first === 'vi' || first.startsWith('vi-');
}

// Storage can throw (blocked cookies, some private modes); the bar then just isn't remembered.
function readDismissed(): boolean {
  try {
    return window.localStorage.getItem(DISMISS_KEY) === DISMISS_VALUE;
  } catch {
    return false;
  }
}

function remember(): void {
  try {
    window.localStorage.setItem(DISMISS_KEY, DISMISS_VALUE);
  } catch {
    // Not remembered: the bar may show again on the next visit.
  }
}

/** Reveals the server-rendered (hidden) bar when it applies, and wires its close button and link. */
export function initLangSuggest(bar: HTMLElement): void {
  const locale = bar.dataset.pageLocale === 'vi' ? 'vi' : 'en';
  const languages = navigator.languages?.length ? navigator.languages : [navigator.language ?? ''];
  if (!shouldSuggest(locale, languages, readDismissed())) return;

  bar.hidden = false;

  bar.querySelector<HTMLButtonElement>('[data-lang-suggest-close]')?.addEventListener('click', () => {
    remember();
    bar.hidden = true;
    // Focus would otherwise drop to <body> from a now-hidden button; the main landmark takes it.
    document.getElementById('main')?.focus({ preventScroll: true });
    if (document.activeElement && bar.contains(document.activeElement)) (document.activeElement as HTMLElement).blur();
  });

  // Following the link is a choice too: back on the English page, the bar stays away.
  bar.querySelector<HTMLAnchorElement>('[data-lang-suggest-link]')?.addEventListener('click', remember);
}
