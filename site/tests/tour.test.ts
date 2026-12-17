// @vitest-environment happy-dom
import { existsSync, readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { initTour } from '../src/components/desktop/tour';
import { TOUR_STEPS } from '../src/data/tour';

// The real server-rendered markup (run `ATOBAR_OFFLINE=1 npm run build` first).
const built = resolve(__dirname, '../dist/index.html');
const IDS = TOUR_STEPS.map((s) => s.id);

// ---- Browser stand-ins the tour relies on ----------------------------------------------------

const media = { wide: true, reduce: false };
const mediaListeners = new Set<() => void>();
function setMedia(next: Partial<typeof media>) {
  Object.assign(media, next);
  for (const listener of [...mediaListeners]) listener();
}

interface FakeObserver {
  callback: (entries: Array<Partial<IntersectionObserverEntry>>) => void;
  options?: IntersectionObserverInit;
  targets: Element[];
  connected: boolean;
}
let observers: FakeObserver[] = [];
const live = () => observers.filter((o) => o.connected);
/** The observer that watches the steps cross the middle of the viewport. */
const stepObservers = () => live().filter((o) => o.options?.rootMargin === '-50% 0px -50% 0px');

const list = () => root.querySelector<HTMLElement>('[data-tour-steps]')!;

/** Reports the steps coming near the screen. */
function approach() {
  const target = list();
  for (const o of live().filter((o) => o.targets.includes(target))) o.callback([{ target, isIntersecting: true }]);
}

/** Reports `index`'s step as crossing (or leaving) the middle of the viewport. */
function cross(index: number, isIntersecting = true) {
  const target = steps()[index];
  for (const o of stepObservers()) o.callback([{ target, isIntersecting }]);
}

function stubBrowser() {
  window.matchMedia = ((query: string) => ({
    get matches() {
      if (query.includes('reduced-motion')) return media.reduce;
      if (query.includes('min-width: 900px')) return media.wide;
      return false;
    },
    media: query,
    addEventListener: (_: string, fn: () => void) => mediaListeners.add(fn),
    removeEventListener: (_: string, fn: () => void) => mediaListeners.delete(fn),
  })) as unknown as typeof window.matchMedia;

  (window as unknown as { IntersectionObserver: unknown }).IntersectionObserver = class {
    private record: FakeObserver;
    constructor(callback: FakeObserver['callback'], options?: IntersectionObserverInit) {
      this.record = { callback, options, targets: [], connected: true };
      observers.push(this.record);
    }
    observe(target: Element) {
      this.record.targets.push(target);
    }
    unobserve() {}
    disconnect() {
      this.record.connected = false;
      this.record.targets = [];
    }
  };
}

// ---- Fixture ---------------------------------------------------------------------------------

let root: HTMLElement;
let cleanup: () => void;

const steps = () => [...root.querySelectorAll<HTMLElement>('[data-step]')];
const layer = (id: string) => root.querySelector<HTMLElement>(`[data-layer="${id}"]`)!;
const ticks = () => [...root.querySelectorAll<HTMLAnchorElement>('[data-tick]')];
const count = () => root.querySelector('[data-tour-count]')!.textContent;
const lit = () =>
  [...root.querySelectorAll<HTMLElement>('[data-item][data-on]')].map((el) => el.dataset.item).join(',');
const pinned = () => root.classList.contains('is-pinned');

/** Starts the tour and, unless told otherwise, brings it near the screen. */
function mount({ near = true } = {}) {
  root = document.querySelector<HTMLElement>('[data-tour]')!;
  cleanup = initTour(root);
  if (near) approach();
}

beforeEach(() => {
  expect(existsSync(built), 'dist/index.html (build first)').toBe(true);
  Object.assign(media, { wide: true, reduce: false });
  mediaListeners.clear();
  observers = [];
  stubBrowser();
  const html = readFileSync(built, 'utf8');
  // Our own build output, scripts removed: the test drives the tour itself.
  const body = html.slice(html.indexOf('<body>') + 6, html.lastIndexOf('</body>'));
  document.body.innerHTML = body.replace(/<script\b[\s\S]*?<\/script>/g, '');
});

afterEach(() => {
  cleanup?.();
  document.body.innerHTML = '';
});

// ---- Behaviour -------------------------------------------------------------------------------

describe('initTour: when to pin', () => {
  it('server-renders the stacked list: no pinned class, every step in the markup', () => {
    root = document.querySelector<HTMLElement>('[data-tour]')!;
    cleanup = () => {};
    expect(pinned()).toBe(false);
    expect(steps().map((s) => s.dataset.step)).toEqual(IDS);
  });

  it('waits until the tour comes near, keeping the desktop screenshots out of the first load', () => {
    mount({ near: false });
    expect(pinned()).toBe(false);
    expect(live()).toHaveLength(1);
    expect(live()[0].targets).toEqual([list()]);
    expect(live()[0].options?.rootMargin).toBe('25% 0px 25% 0px');
    // Armed meanwhile: the list's tiles (hidden by CSS) wait for the desktop
    expect(root.hasAttribute('data-armed')).toBe(true);
    approach();
    expect(pinned()).toBe(true);
  });

  it('does not arm where it will not pin, so the list keeps its tiles', () => {
    media.wide = false;
    mount({ near: false });
    expect(root.hasAttribute('data-armed')).toBe(false);
    setMedia({ wide: true });
    expect(root.hasAttribute('data-armed')).toBe(true);
    setMedia({ reduce: true });
    expect(root.hasAttribute('data-armed')).toBe(false);
  });

  it('pins at 900px and wider, with JS and no reduced motion', () => {
    mount();
    expect(pinned()).toBe(true);
    expect(live()).toHaveLength(1);
    expect(stepObservers()).toHaveLength(1);
    expect(stepObservers()[0].targets).toEqual(steps());
  });

  it('keeps the stacked list below 900px', () => {
    media.wide = false;
    mount();
    expect(pinned()).toBe(false);
    expect(stepObservers()).toHaveLength(0);
  });

  it('keeps the stacked list under reduced motion', () => {
    media.reduce = true;
    mount();
    expect(pinned()).toBe(false);
    expect(stepObservers()).toHaveLength(0);
  });

  it('unpins and stops observing when the window narrows or motion is reduced, and pins again', () => {
    mount();
    setMedia({ wide: false });
    expect(pinned()).toBe(false);
    expect(stepObservers()).toHaveLength(0);
    expect(root.querySelector('[data-layer][data-active]')).toBeNull();

    setMedia({ wide: true });
    expect(pinned()).toBe(true);
    expect(stepObservers()).toHaveLength(1);

    setMedia({ reduce: true });
    expect(pinned()).toBe(false);
    expect(stepObservers()).toHaveLength(0);
  });

  it('pins when the window widens after the tour came near on a narrow one', () => {
    media.wide = false;
    mount();
    expect(pinned()).toBe(false);
    setMedia({ wide: true });
    expect(pinned()).toBe(true);
  });
});

describe('initTour: the active step', () => {
  it('starts on the first step', () => {
    mount();
    expect(root.dataset.active).toBe('processes');
    expect(layer('processes').hasAttribute('data-active')).toBe(true);
    expect(ticks()[0].getAttribute('aria-current')).toBe('step');
    expect(count()).toBe('01 / 09');
    expect(lit()).toBe('cpu');
  });

  it('follows the step that crosses the middle of the viewport', () => {
    mount();
    cross(2);
    expect(root.dataset.active).toBe('history');
    expect(root.querySelectorAll('[data-layer][data-active]')).toHaveLength(1);
    expect(layer('history').hasAttribute('data-active')).toBe(true);
    expect(ticks().map((a) => a.getAttribute('aria-current'))).toEqual(
      IDS.map((_, i) => (i === 2 ? 'step' : null)),
    );
    expect(steps()[2].hasAttribute('data-current')).toBe(true);
    expect(count()).toBe('03 / 09');
    expect(lit()).toBe('cpu');

    cross(4);
    expect(root.dataset.active).toBe('power');
    expect(lit()).toBe('power');

    cross(5);
    expect(root.dataset.active).toBe('battery');
    expect(count()).toBe('06 / 09');
    expect(lit()).toBe('power');

    cross(6);
    expect(root.dataset.active).toBe('time');
    expect(lit()).toBe('weather,time');

    cross(7);
    expect(root.dataset.active).toBe('hud');
    expect(lit()).toBe('');
  });

  it('ignores a step leaving the middle', () => {
    mount();
    cross(3);
    cross(4, false);
    expect(root.dataset.active).toBe('sensors');
  });

  it('places anchored popovers and leaves explicitly placed ones alone', () => {
    mount();
    const anchored = layer('ports').querySelector<HTMLElement>('.tp')!;
    expect(anchored.style.getPropertyValue('--x')).toMatch(/^\d+px$/);
    const weather = [...layer('time').querySelectorAll<HTMLElement>('.tp')].find((el) =>
      el.hasAttribute('data-placed'),
    )!;
    expect(weather.style.getPropertyValue('--x')).toBe('');
  });
});

describe('initTour: cleanup', () => {
  it('unpins, disconnects and clears the active state', () => {
    mount();
    cross(4);
    cleanup();
    expect(pinned()).toBe(false);
    expect(live()).toHaveLength(0);
    expect(root.dataset.active).toBeUndefined();
    expect(root.querySelector('[data-active], [data-current], [aria-current], [data-on]')).toBeNull();
    expect(root.hasAttribute('data-armed')).toBe(false);
    expect(root.style.getPropertyValue('--k')).toBe('');
    cleanup = () => {};
  });

  it('removes popover positions and puts back the lazy loading it warmed', () => {
    mount();
    const anchored = layer('ports').querySelector<HTMLElement>('.tp')!;
    expect(anchored.style.getPropertyValue('--x')).not.toBe('');
    const ranged = [...root.querySelectorAll<HTMLImageElement>('[data-range] img')];
    expect(ranged.length).toBeGreaterThan(0);
    expect(ranged.every((img) => img.getAttribute('loading') === 'lazy')).toBe(true);
    root.querySelector('[data-range-control]')!.dispatchEvent(new Event('pointerenter'));
    expect(ranged.every((img) => img.getAttribute('loading') === 'eager')).toBe(true);
    cleanup();
    cleanup = () => {};
    expect(root.querySelector('[data-layer] .tp[style*="--x"]')).toBeNull();
    expect(anchored.style.getPropertyValue('--x')).toBe('');
    expect(ranged.every((img) => img.getAttribute('loading') === 'lazy')).toBe(true);
  });

  it('does not touch the DOM after cleanup', () => {
    mount();
    const callbacks = observers.map((o) => o.callback);
    cleanup();
    cleanup = () => {};
    const before = root.outerHTML;
    for (const callback of callbacks) callback([{ target: steps()[6], isIntersecting: true }]);
    setMedia({ wide: false });
    setMedia({ wide: true });
    window.dispatchEvent(new Event('resize'));
    expect(observers.filter((o) => o.connected)).toHaveLength(0);
    expect(root.outerHTML).toBe(before);
  });
});

describe('initTour: arriving mid-tour', () => {
  /** Lays the page out: `rects` gives each element's box, before and after the tour pins. */
  function layout(rects: Map<Element, [DOMRect, DOMRect]>) {
    Object.defineProperty(window, 'innerHeight', { configurable: true, value: 900 });
    for (const [el, [list, pinnedRect]] of rects) {
      el.getBoundingClientRect = () => (pinned() ? pinnedRect : list);
    }
  }
  const rect = (top: number, height: number) => new DOMRect(0, top, 800, height);

  it('keeps the heading of the step in the middle of the screen where it was when the tour pins', () => {
    mount({ near: false });
    const scrolled = vi.fn();
    window.scrollBy = scrolled as unknown as typeof window.scrollBy;
    // A reload restored a scroll position inside the stacked list, step 4 across the middle.
    layout(
      new Map<Element, [DOMRect, DOMRect]>([
        [root, [rect(-2400, 6000), rect(-2400, 7000)]],
        [steps()[3], [rect(300, 500), rect(1500, 700)]],
        [steps()[3].querySelector('h3')!, [rect(340, 60), rect(1580, 60)]],
      ]),
    );
    approach();
    expect(pinned()).toBe(true);
    // Step 4's heading goes back to where it was on screen (340, from 1580 after pinning).
    expect(scrolled).toHaveBeenCalledWith({ top: 1240, behavior: 'instant' });
  });

  it('keeps the end of the tour put when the tour is above the screen', () => {
    mount({ near: false });
    const scrolled = vi.fn();
    window.scrollBy = scrolled as unknown as typeof window.scrollBy;
    layout(new Map<Element, [DOMRect, DOMRect]>([[root, [rect(-6000, 5800), rect(-6000, 6800)]]]));
    approach();
    expect(scrolled).toHaveBeenCalledWith({ top: 1000, behavior: 'instant' });
  });

  it('does not scroll when the tour is still below the screen', () => {
    mount({ near: false });
    const scrolled = vi.fn();
    window.scrollBy = scrolled as unknown as typeof window.scrollBy;
    layout(new Map<Element, [DOMRect, DOMRect]>([[root, [rect(1200, 6000), rect(1200, 7000)]]]));
    approach();
    expect(pinned()).toBe(true);
    expect(scrolled).not.toHaveBeenCalled();
  });

  it('ignores a malformed hash instead of throwing', () => {
    location.hash = '#tour-%E0%A4%A';
    expect(() => mount()).not.toThrow();
    expect(pinned()).toBe(true);
    location.hash = '';
  });
});
