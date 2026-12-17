// @vitest-environment happy-dom
import { existsSync, readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { initDesktop } from '../src/components/desktop/desktop';

// The real server-rendered markup (run `ATOBAR_OFFLINE=1 npm run build` first).
const built = resolve(__dirname, '../dist/index.html');
const CENTRES = '23%|18%|34%|52%|2.4MB|180KB|58°C|85%|24°C|09:41';

// ---- Browser stand-ins the island relies on --------------------------------------------------

const media = { reduce: false, dark: false, narrow: false };
const mediaListeners = new Set<() => void>();
function setMedia(next: Partial<typeof media>) {
  Object.assign(media, next);
  for (const listener of [...mediaListeners]) listener();
}

let observers: Array<(entries: Array<{ isIntersecting: boolean }>) => void> = [];
const setVisible = (isIntersecting: boolean) => observers.forEach((cb) => cb([{ isIntersecting }]));

/** Pending decode() per scheme, resolved by the test. */
let decodes: Record<string, Array<() => void>> = {};
const finishDecode = (scheme: string) => decodes[scheme]?.splice(0).forEach((done) => done());

function stubBrowser() {
  window.matchMedia = ((query: string) => ({
    get matches() {
      if (query.includes('reduced-motion')) return media.reduce;
      if (query.includes('color-scheme: dark')) return media.dark;
      if (query.includes('max-width')) return media.narrow;
      return false;
    },
    media: query,
    addEventListener: (_: string, fn: () => void) => mediaListeners.add(fn),
    removeEventListener: (_: string, fn: () => void) => mediaListeners.delete(fn),
  })) as unknown as typeof window.matchMedia;

  (window as unknown as { IntersectionObserver: unknown }).IntersectionObserver = class {
    constructor(cb: (entries: Array<{ isIntersecting: boolean }>) => void) {
      observers.push(cb);
    }
    observe() {}
    disconnect() {}
  };

  window.HTMLImageElement.prototype.decode = function decode(this: HTMLImageElement) {
    const scheme = this.closest('.ld-shot--dark') ? 'dark' : 'light';
    return new Promise<void>((done) => (decodes[scheme] ??= []).push(done));
  };
}

// ---- Fixture ---------------------------------------------------------------------------------

let root: HTMLElement;
let cleanup: () => void;

const $ = <T extends Element = HTMLElement>(sel: string) => root.querySelector<T>(sel)!;
const tab = (id: string) => $<HTMLButtonElement>(`#hero-tab-${id}`);
const panel = (id: string) => $(`#hero-panel-${id}`);
const radio = (value: string) => $<HTMLInputElement>(`[data-theme-switch] input[value="${value}"]`);
const values = () =>
  [...root.querySelectorAll('[data-value], [data-value2]')].map((e) => e.textContent).join('|');
const key = (el: Element, k: string) =>
  el.dispatchEvent(new KeyboardEvent('keydown', { key: k, bubbles: true, cancelable: true }));
const choose = (value: string) => {
  const input = radio(value);
  input.checked = true;
  input.dispatchEvent(new Event('change', { bubbles: true }));
};
const flush = async () => {
  for (let i = 0; i < 5; i++) await Promise.resolve();
};

beforeEach(() => {
  expect(existsSync(built), 'dist/index.html (build first)').toBe(true);
  vi.useFakeTimers({
    toFake: ['setTimeout', 'clearTimeout', 'requestAnimationFrame', 'cancelAnimationFrame'],
  });
  Object.assign(media, { reduce: false, dark: false, narrow: false });
  mediaListeners.clear();
  observers = [];
  decodes = {};
  stubBrowser();
  const html = readFileSync(built, 'utf8');
  // Our own build output, scripts removed: the test drives the island itself.
  const body = html.slice(html.indexOf('<body>') + 6, html.lastIndexOf('</body>'));
  document.body.innerHTML = body.replace(/<script\b[\s\S]*?<\/script>/g, '');
  root = document.querySelector<HTMLElement>('[data-desktop]')!;
  cleanup = initDesktop(root);
});

afterEach(() => {
  cleanup();
  vi.useRealTimers();
  document.body.innerHTML = '';
});

// ---- Behaviour -------------------------------------------------------------------------------

describe('initDesktop: menu bar items', () => {
  it('starts with CPU open and the switch shown', () => {
    expect(root.dataset.open).toBe('true');
    expect(tab('cpu').getAttribute('aria-selected')).toBe('true');
    expect(panel('cpu').hidden).toBe(false);
    expect($('[data-theme-switch]').hidden).toBe(false);
  });

  it('closes when the open item is clicked again and reopens on the next click', () => {
    tab('cpu').click();
    expect(root.dataset.open).toBe('false');
    expect(tab('cpu').getAttribute('aria-selected')).toBe('true');
    tab('cpu').click();
    expect(root.dataset.open).toBe('true');
  });

  it('swaps straight to another item while open', () => {
    tab('memory').click();
    expect(root.dataset.open).toBe('true');
    expect(panel('memory').hidden).toBe(false);
    expect(panel('cpu').hidden).toBe(true);
    expect(tab('cpu').tabIndex).toBe(-1);
    expect(tab('memory').tabIndex).toBe(0);
  });

  it('closes on Escape and returns focus to the selected item', () => {
    tab('gpu').click();
    key(panel('gpu'), 'Escape');
    expect(root.dataset.open).toBe('false');
    expect(document.activeElement).toBe(tab('gpu'));
  });

  it('moves focus and selection with the arrow keys, Home and End', () => {
    key(tab('cpu'), 'ArrowRight');
    expect(document.activeElement).toBe(tab('gpu'));
    expect(tab('gpu').getAttribute('aria-selected')).toBe('true');
    expect(panel('gpu').hidden).toBe(false);

    key(tab('gpu'), 'Home');
    expect(document.activeElement).toBe(tab('cpu'));

    key(tab('cpu'), 'ArrowLeft');
    expect(document.activeElement).toBe(tab('time'));
    expect(panel('time').hidden).toBe(false);

    key(tab('time'), 'End');
    expect(document.activeElement).toBe(tab('time'));
    key(tab('time'), 'ArrowRight');
    expect(document.activeElement).toBe(tab('cpu'));
  });

  it('reopens a closed popover when an arrow key picks an item', () => {
    tab('cpu').click();
    key(tab('cpu'), 'ArrowRight');
    expect(root.dataset.open).toBe('true');
  });
});

describe('initDesktop: demo theme switch', () => {
  it('follows the page scheme until the visitor chooses', () => {
    expect(root.dataset.theme).toBe('light');
    setMedia({ dark: true });
    expect(root.dataset.theme).toBe('dark');
  });

  it('swaps once the new screenshot has decoded', async () => {
    choose('dark');
    await flush();
    expect(root.dataset.theme).toBe('light');
    finishDecode('dark');
    await flush();
    expect(root.dataset.theme).toBe('dark');
    expect(radio('dark').checked).toBe(true);
  });

  it('ends on the last choice when a slow Dark resolves after a quick Light', async () => {
    choose('dark');
    choose('light');
    finishDecode('light');
    await flush();
    finishDecode('dark');
    await flush();
    expect(root.dataset.theme).toBe('light');
    expect(radio('light').checked).toBe(true);
    expect(radio('dark').checked).toBe(false);
  });

  it('ignores a decode timeout that fires after a newer choice', async () => {
    choose('dark');
    choose('light');
    finishDecode('light');
    await flush();
    vi.advanceTimersByTime(700); // Dark's 600 ms fallback fires
    await flush();
    expect(root.dataset.theme).toBe('light');
  });

  it('does not touch the desktop after cleanup', async () => {
    choose('dark');
    cleanup();
    vi.advanceTimersByTime(700);
    finishDecode('dark');
    await flush();
    expect(root.dataset.theme).toBe('light');
    cleanup = () => {};
  });
});

describe('initDesktop: live numbers', () => {
  it('starts at the screenshot centres and walks once visible', () => {
    expect(values()).toBe(CENTRES);
    setVisible(true);
    expect(root.dataset.live).toBe('true');
    vi.advanceTimersByTime(3_100);
    expect(values()).not.toBe(CENTRES);
  });

  it('pauses off-screen', () => {
    setVisible(true);
    vi.advanceTimersByTime(2_100);
    setVisible(false);
    expect(root.dataset.live).toBeUndefined();
    const paused = values();
    vi.advanceTimersByTime(3_000);
    expect(values()).toBe(paused);
  });

  it('returns to the centres when reduced motion turns on while running', () => {
    setVisible(true);
    vi.advanceTimersByTime(3_100);
    setMedia({ reduce: true });
    expect(values()).toBe(CENTRES);
    vi.advanceTimersByTime(3_000);
    expect(values()).toBe(CENTRES);
  });

  it('returns to the centres when reduced motion turns on while paused off-screen', () => {
    setVisible(true);
    vi.advanceTimersByTime(3_100);
    setVisible(false);
    expect(values()).not.toBe(CENTRES);
    setMedia({ reduce: true });
    expect(values()).toBe(CENTRES);
  });

  it('never starts under reduced motion', () => {
    setMedia({ reduce: true });
    setVisible(true);
    vi.advanceTimersByTime(3_000);
    expect(root.dataset.live).toBeUndefined();
    expect(values()).toBe(CENTRES);
  });
});
