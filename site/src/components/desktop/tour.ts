import { STAGE } from './stage';

const WIDE = '(min-width: 900px)';
const REDUCED = '(prefers-reduced-motion: reduce)';
/** Gap kept between a popover and the desktop's edges, as in the hero. */
const EDGE = 8;
/**
 * Pin once the steps come within a quarter of a viewport of the screen. Pinning shows the
 * desktop, whose lazy screenshots then load: doing it on approach keeps them out of the first
 * load, and the steps change layout while still off screen.
 */
const NEAR = '25% 0px 25% 0px';
/** Space the sticky stage leaves above (nav plus gap; tour.css `.tour__sticky` top) and below it. */
const ABOVE = 88;
const BELOW = 64;

const pad = (n: number) => String(n).padStart(2, '0');

/**
 * Wires the scroll tour. The server renders a stacked list (each step with its own screenshots);
 * at 900px and wider, without reduced motion, this pins a desktop beside the steps (once the
 * tour comes near) and shows the scene of whichever step crosses the middle of the viewport.
 * Narrower windows, reduced motion and no JS keep the list. Returns a cleanup that restores the
 * list and removes every listener.
 */
export function initTour(root: HTMLElement): () => void {
  const steps = [...root.querySelectorAll<HTMLElement>('[data-step]')];
  const layers = [...root.querySelectorAll<HTMLElement>('[data-layer]')];
  const ticks = [...root.querySelectorAll<HTMLAnchorElement>('[data-tick]')];
  const items = [...root.querySelectorAll<HTMLElement>('[data-item]')];
  const rail = root.querySelector<HTMLElement>('[data-tour-rail]');
  const counter = root.querySelector<HTMLElement>('[data-tour-count]');
  const box = root.querySelector<HTMLElement>('[data-tour-box]');
  const list = root.querySelector<HTMLElement>('[data-tour-steps]');
  if (steps.length === 0 || layers.length !== steps.length || !box || !list) return () => {};

  const cleanups: Array<() => void> = [];
  let disposed = false;
  const on = (target: EventTarget, type: string, handler: () => void, options?: AddEventListenerOptions) => {
    target.addEventListener(type, handler, options);
    cleanups.push(() => target.removeEventListener(type, handler, options));
  };
  const media = (query: string) => {
    const mq = window.matchMedia(query);
    const handler = () => sync();
    mq.addEventListener('change', handler);
    cleanups.push(() => mq.removeEventListener('change', handler));
    return mq;
  };

  // Menu bar items each scene opens from, so the bar highlights them while it shows.
  const anchors = layers.map((layer) =>
    [...layer.querySelectorAll<HTMLElement>('[data-anchor]')].map((el) => el.dataset.anchor!),
  );

  let active = -1;
  let observer: IntersectionObserver | undefined;
  let frame = 0;
  let near = false;
  let pinnedOnce = false;
  /** Each warmed image's own `loading` value, put back on cleanup. */
  const warmed = new Map<HTMLImageElement, string | null>();

  const scrollBy = (top: number) => {
    if (Math.abs(top) >= 1) window.scrollBy({ top, behavior: 'instant' });
  };

  /**
   * Runs a change that re-lays out the tour without moving what the visitor is looking at (for
   * example a reload that restored a scroll position inside the tour): the step crossing the
   * middle of the viewport stays there, or, with the tour above the screen, its end stays put.
   */
  function steady(change: () => void) {
    const view = window.innerHeight;
    const mid = view / 2;
    const before = root.getBoundingClientRect();
    if (before.top >= view) {
      change(); // below the screen: nothing in view moves
      return;
    }
    if (before.bottom <= mid) {
      change();
      scrollBy(root.getBoundingClientRect().bottom - before.bottom);
      return;
    }
    const step = steps.find((s) => {
      const r = s.getBoundingClientRect();
      return r.top <= mid && r.bottom > mid;
    });
    if (!step) {
      change(); // the middle is on the section's heading, which does not move
      return;
    }
    // The step's heading, what the visitor is reading, stays at the same height on screen.
    const heading = step.querySelector('h3') ?? step;
    const top = heading.getBoundingClientRect().top;
    change();
    scrollBy(heading.getBoundingClientRect().top - top);
  }

  function setActive(index: number) {
    if (index === active) return;
    active = index;
    root.dataset.active = steps[index].dataset.step;
    steps.forEach((step, i) => step.toggleAttribute('data-current', i === index));
    layers.forEach((layer, i) => layer.toggleAttribute('data-active', i === index));
    ticks.forEach((tick, i) => {
      if (i === index) tick.setAttribute('aria-current', 'step');
      else tick.removeAttribute('aria-current');
    });
    const lit = new Set(anchors[index]);
    items.forEach((item) => item.toggleAttribute('data-on', lit.has(item.dataset.item!)));
    rail?.style.setProperty('--active', String(index));
    if (counter) counter.textContent = `${pad(index + 1)} / ${pad(steps.length)}`;
  }

  /** Centres each anchored popover under its menu bar item, kept inside the desktop's edges. */
  function placePopovers() {
    for (const popover of root.querySelectorAll<HTMLElement>('[data-layer] .tp[data-anchor]')) {
      if (popover.hasAttribute('data-placed')) continue;
      const item = items.find((el) => el.dataset.item === popover.dataset.anchor);
      if (!item) continue;
      // Layout offsets, not client rects: the stage is scaled with a transform.
      const x = item.offsetLeft + item.offsetWidth / 2 - STAGE.popWidth / 2;
      const clamped = Math.min(STAGE.width - STAGE.popWidth - EDGE, Math.max(EDGE, x));
      popover.style.setProperty('--x', `${Math.round(clamped)}px`);
    }
  }

  /** Scales the fixed-size desktop to the column and the viewport height, never above 1:1. */
  function fit() {
    const width = box!.clientWidth;
    const height = window.innerHeight - ABOVE - BELOW;
    if (width <= 0) return;
    const k = Math.min(1, width / STAGE.width, Math.max(0.5, height / STAGE.height));
    root.style.setProperty('--k', k.toFixed(3));
  }

  const onResize = () => {
    cancelAnimationFrame(frame);
    frame = requestAnimationFrame(() => {
      if (!disposed && observer) fit();
    });
  };

  function pin() {
    root.classList.add('is-pinned');
    fit();
    placePopovers();
    setActive(Math.max(0, active));
    observer = new IntersectionObserver(
      (entries) => {
        if (disposed || !observer) return;
        for (const entry of entries) {
          if (!entry.isIntersecting) continue;
          const index = steps.indexOf(entry.target as HTMLElement);
          if (index >= 0) setActive(index);
        }
      },
      { rootMargin: '-50% 0px -50% 0px' },
    );
    for (const step of steps) observer.observe(step);

  }

  /** The element a `#tour-…` link in the address bar points at, if it is in the tour. */
  function hashTarget(): HTMLElement | null {
    if (!location.hash) return null;
    let id: string;
    try {
      id = decodeURIComponent(location.hash.slice(1));
    } catch {
      return null; // a malformed %-escape
    }
    const target = document.getElementById(id);
    return target && root.contains(target) ? target : null;
  }

  function unpin() {
    observer?.disconnect();
    observer = undefined;
    cancelAnimationFrame(frame);
    active = -1;
    root.classList.remove('is-pinned');
    root.style.removeProperty('--k');
    for (const popover of root.querySelectorAll<HTMLElement>('[data-layer] .tp')) popover.style.removeProperty('--x');
    delete root.dataset.active;
    steps.forEach((step) => step.removeAttribute('data-current'));
    layers.forEach((layer) => layer.removeAttribute('data-active'));
    ticks.forEach((tick) => tick.removeAttribute('aria-current'));
    items.forEach((item) => item.removeAttribute('data-on'));
    rail?.style.removeProperty('--active');
  }

  const wide = media(WIDE);
  const reduced = media(REDUCED);

  function sync() {
    if (disposed) return;
    const canPin = wide.matches && !reduced.matches;
    const shouldPin = near && canPin;
    const armChange = root.hasAttribute('data-armed') !== canPin;
    const pinChange = shouldPin !== Boolean(observer);
    if (!armChange && !pinChange) return;
    const firstPin = shouldPin && !pinnedOnce;
    const target = firstPin ? hashTarget() : null;
    const apply = () => {
      // Armed: the list's own tiles wait (unloaded) for the desktop that is about to replace them.
      root.toggleAttribute('data-armed', canPin);
      if (shouldPin && !observer) pin();
      else if (!shouldPin && observer) unpin();
    };
    if (firstPin) pinnedOnce = true;
    if (target) {
      // Arrived on a step's link (#tour-…): the list became the pinned layout, so go back to it.
      apply();
      target.scrollIntoView({ block: 'start', behavior: 'instant' });
    } else {
      steady(apply);
    }
  }

  on(window, 'resize', onResize, { passive: true });

  // Intent to switch the history range: fetch the other ranges so the swap is instant.
  for (const control of root.querySelectorAll<HTMLElement>('[data-range-control]')) {
    const warm = () => {
      for (const img of root.querySelectorAll<HTMLImageElement>('[data-range] img')) {
        if (!warmed.has(img)) warmed.set(img, img.getAttribute('loading'));
        img.loading = 'eager';
      }
    };
    on(control, 'pointerenter', warm);
    on(control, 'focusin', warm);
  }

  const approach = new IntersectionObserver(
    (entries) => {
      if (disposed || !entries.some((e) => e.isIntersecting)) return;
      near = true;
      approach.disconnect();
      sync();
    },
    { rootMargin: NEAR },
  );
  approach.observe(list);
  sync();

  return () => {
    if (disposed) return;
    approach.disconnect();
    unpin();
    root.removeAttribute('data-armed');
    for (const [img, loading] of warmed) {
      if (loading === null) img.removeAttribute('loading');
      else img.setAttribute('loading', loading);
    }
    warmed.clear();
    disposed = true;
    for (const cleanup of cleanups) cleanup();
  };
}
