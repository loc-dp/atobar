// @vitest-environment happy-dom
import { afterEach, beforeEach, describe, expect, it } from 'vitest';
import { DISMISS_KEY, DISMISS_VALUE, initLangSuggest, shouldSuggest } from '../src/components/lang-suggest';

describe('shouldSuggest', () => {
  it('suggests Vietnamese on the English page when the first language is Vietnamese', () => {
    expect(shouldSuggest('en', ['vi-VN', 'en'], false)).toBe(true);
    expect(shouldSuggest('en', ['vi'], false)).toBe(true);
    expect(shouldSuggest('en', ['VI-vn'], false)).toBe(true);
  });

  it('does not suggest when Vietnamese is not the first language', () => {
    expect(shouldSuggest('en', ['en-US', 'vi'], false)).toBe(false);
    expect(shouldSuggest('en', [], false)).toBe(false);
  });

  it('never suggests on the Vietnamese page', () => {
    expect(shouldSuggest('vi', ['vi'], false)).toBe(false);
  });

  it('does not suggest once dismissed', () => {
    expect(shouldSuggest('en', ['vi'], true)).toBe(false);
  });
});

// ---- Behaviour against the component's markup ------------------------------------------------

const MARKUP = `
  <div class="lang-suggest" data-lang-suggest data-page-locale="en" hidden>
    <p lang="vi"><a href="/atobar/vi/" hreflang="vi" data-lang-suggest-link>Xem bằng tiếng Việt</a></p>
    <button type="button" data-lang-suggest-close aria-label="Đóng">×</button>
  </div>`;

function setLanguages(languages: string[]) {
  Object.defineProperty(window.navigator, 'languages', { configurable: true, get: () => languages });
}

let bar: HTMLElement;
const startHref = () => window.location.href;

beforeEach(() => {
  window.localStorage.clear();
  document.body.innerHTML = MARKUP;
  bar = document.querySelector<HTMLElement>('[data-lang-suggest]')!;
});

afterEach(() => {
  document.body.innerHTML = '';
});

describe('initLangSuggest', () => {
  it('reveals the bar for a Vietnamese-first browser on the English page', () => {
    setLanguages(['vi-VN', 'en']);
    initLangSuggest(bar);
    expect(bar.hidden).toBe(false);
  });

  it('keeps the bar hidden for other browsers', () => {
    setLanguages(['en-US', 'vi']);
    initLangSuggest(bar);
    expect(bar.hidden).toBe(true);
  });

  it('keeps the bar hidden on the Vietnamese page', () => {
    setLanguages(['vi']);
    bar.dataset.pageLocale = 'vi';
    initLangSuggest(bar);
    expect(bar.hidden).toBe(true);
  });

  it('remembers a dismissal in localStorage and stays hidden on the next load', () => {
    setLanguages(['vi']);
    initLangSuggest(bar);
    bar.querySelector<HTMLButtonElement>('[data-lang-suggest-close]')!.click();
    expect(bar.hidden).toBe(true);
    expect(window.localStorage.getItem(DISMISS_KEY)).toBe(DISMISS_VALUE);

    // "Reload": fresh markup, same storage
    document.body.innerHTML = MARKUP;
    const again = document.querySelector<HTMLElement>('[data-lang-suggest]')!;
    initLangSuggest(again);
    expect(again.hidden).toBe(true);
  });

  it('counts following the link as a choice, so the bar does not come back', () => {
    setLanguages(['vi']);
    initLangSuggest(bar);
    const link = bar.querySelector<HTMLAnchorElement>('[data-lang-suggest-link]')!;
    link.addEventListener('click', (e) => e.preventDefault()); // keep happy-dom on this page
    link.click();
    expect(window.localStorage.getItem(DISMISS_KEY)).toBe(DISMISS_VALUE);
  });

  it('never redirects', () => {
    const before = startHref();
    setLanguages(['vi']);
    initLangSuggest(bar);
    expect(window.location.href).toBe(before);
  });

  it('still works when storage throws (private mode)', () => {
    setLanguages(['vi']);
    const original = Object.getOwnPropertyDescriptor(window, 'localStorage');
    Object.defineProperty(window, 'localStorage', {
      configurable: true,
      get() {
        throw new Error('denied');
      },
    });
    try {
      initLangSuggest(bar);
      expect(bar.hidden).toBe(false);
      bar.querySelector<HTMLButtonElement>('[data-lang-suggest-close]')!.click();
      expect(bar.hidden).toBe(true);
    } finally {
      if (original) Object.defineProperty(window, 'localStorage', original);
    }
  });

  it('moves focus back to the page when the bar closes from its own button', () => {
    setLanguages(['vi']);
    initLangSuggest(bar);
    const close = bar.querySelector<HTMLButtonElement>('[data-lang-suggest-close]')!;
    close.focus();
    close.click();
    expect(document.activeElement).not.toBe(close);
  });
});
