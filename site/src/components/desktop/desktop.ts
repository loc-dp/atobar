import type { Locale } from '../../i18n';
import { CPU_CORES, GPU_SPARK, MENUBAR_ITEMS, seedFor } from './menubar-items';
import { nextIndex, type TabKey } from './tabs';
import { createWalk, sparkline, walkHistory } from './walk';

const TICK_MS = 1000;
const NARROW = '(max-width: 899.98px)';
const REDUCED = '(prefers-reduced-motion: reduce)';
const DARK = '(prefers-color-scheme: dark)';
const KEYS = new Set<string>(['ArrowLeft', 'ArrowRight', 'Home', 'End']);

type Scheme = 'light' | 'dark';

/**
 * Wires one server-rendered live desktop: the tablist of menu bar items, the popover, the demo
 * theme switch and the live numbers. Returns a cleanup that removes every listener and timer.
 */
export function initDesktop(root: HTMLElement): () => void {
  const locale = (root.dataset.locale === 'vi' ? 'vi' : 'en') as Locale;
  const screen = root.querySelector<HTMLElement>('[data-screen]');
  const strip = root.querySelector<HTMLElement>('[data-extras]');
  const popover = root.querySelector<HTMLElement>('[data-popover]');
  const tabs = [...root.querySelectorAll<HTMLButtonElement>('[role="tab"]')];
  const panels = tabs.map((tab) => document.getElementById(tab.getAttribute('aria-controls') ?? ''));
  if (!screen || !strip || !popover || tabs.length === 0) return () => {};

  const cleanups: Array<() => void> = [];
  let disposed = false;
  const timeouts = new Set<ReturnType<typeof setTimeout>>();
  cleanups.push(() => timeouts.forEach(clearTimeout));
  const on = (target: EventTarget, type: string, handler: (e: Event) => void, options?: AddEventListenerOptions) => {
    target.addEventListener(type, handler, options);
    cleanups.push(() => target.removeEventListener(type, handler, options));
  };
  const media = (query: string, handler: () => void) => {
    const mq = window.matchMedia(query);
    mq.addEventListener('change', handler);
    cleanups.push(() => mq.removeEventListener('change', handler));
    return mq;
  };

  root.dataset.ready = 'true';

  // ---- Popover placement ---------------------------------------------------------------------

  let selected = Math.max(
    0,
    tabs.findIndex((t) => t.getAttribute('aria-selected') === 'true'),
  );
  const narrow = media(NARROW, () => place());

  /** Centres the popover under the selected item, kept 8px inside the screen (desktop only). */
  function place() {
    const tab = tabs[selected];
    if (narrow.matches) {
      popover!.style.removeProperty('--pop-x');
      // Keep the chosen item in view in the scrolling strip, without scrolling the page.
      const left = tab.offsetLeft - strip!.offsetLeft;
      if (left < strip!.scrollLeft || left + tab.offsetWidth > strip!.scrollLeft + strip!.clientWidth) {
        strip!.scrollTo({ left: Math.max(0, left - 16), behavior: 'auto' });
      }
      return;
    }
    // Layout offsets, not client rects: the load animation shifts items with a transform.
    // Tabs and the popover share the menu bar's coordinate space (the bar spans the screen).
    const width = popover!.offsetWidth;
    const x = tab.offsetLeft + tab.offsetWidth / 2 - width / 2;
    const clamped = Math.min(screen!.clientWidth - width - 8, Math.max(8, x));
    popover!.style.setProperty('--pop-x', `${Math.round(clamped)}px`);
  }

  // ---- Tabs ----------------------------------------------------------------------------------

  function setOpen(open: boolean) {
    root.dataset.open = String(open);
  }

  function select(index: number, focus: boolean) {
    selected = index;
    tabs.forEach((tab, i) => {
      const active = i === index;
      tab.setAttribute('aria-selected', String(active));
      tab.tabIndex = active ? 0 : -1;
      const panel = panels[i];
      if (panel) panel.hidden = !active;
    });
    // Instant swap once a popover is open, as real menu extras behave; only a closed one animates in.
    setOpen(true);
    place();
    if (focus) tabs[index].focus();
  }

  tabs.forEach((tab, i) => {
    // Enter and Space reach here too (native button). Like a menu extra, the open item toggles closed.
    on(tab, 'click', () => {
      if (i === selected && root.dataset.open !== 'false') setOpen(false);
      else select(i, false);
    });
    on(tab, 'keydown', (e) => {
      const event = e as KeyboardEvent;
      if (KEYS.has(event.key)) {
        event.preventDefault();
        select(nextIndex(i, event.key as TabKey, tabs.length), true);
      }
    });
  });

  on(root, 'keydown', (e) => {
    if ((e as KeyboardEvent).key === 'Escape' && root.dataset.open !== 'false') {
      setOpen(false);
      tabs[selected].focus();
    }
  });

  // A click on the wallpaper closes the popover, as clicking the desktop does.
  on(screen, 'click', (e) => {
    const target = e.target as Element;
    if (!target.closest('[data-menubar], [data-popover]')) setOpen(false);
  });

  on(window, 'resize', () => place(), { passive: true });

  // ---- Theme switch --------------------------------------------------------------------------

  const switcher = root.querySelector<HTMLElement>('[data-theme-switch]');
  const radios = [...root.querySelectorAll<HTMLInputElement>('[data-theme-switch] input[type="radio"]')];
  let chosen = false;
  const prefersDark = media(DARK, () => {
    if (!chosen) applyTheme(prefersDark.matches ? 'dark' : 'light');
  });

  function applyTheme(scheme: Scheme) {
    root.dataset.theme = scheme;
    for (const radio of radios) radio.checked = radio.value === scheme;
  }

  /** Starts loading the selected panel's image for `scheme` and resolves once it can paint. */
  function ready(scheme: Scheme): Promise<void> {
    const img = panels[selected]?.querySelector<HTMLImageElement>(`.ld-shot--${scheme} img`);
    if (!img) return Promise.resolve();
    img.loading = 'eager';
    const timeout = new Promise<void>((resolve) => {
      const id = setTimeout(() => {
        timeouts.delete(id);
        resolve();
      }, 600);
      timeouts.add(id);
    });
    return Promise.race([img.decode().catch(() => undefined), timeout]);
  }

  // Intent to explore: load the other popovers of the shown scheme so switching items is instant.
  const warmed = new Set<string>();
  const warm = () => {
    const scheme = root.dataset.theme ?? (prefersDark.matches ? 'dark' : 'light');
    if (warmed.has(scheme)) return;
    warmed.add(scheme);
    for (const panel of panels) {
      const img = panel?.querySelector<HTMLImageElement>(`.ld-shot--${scheme} img`);
      if (img) img.loading = 'eager';
    }
  };
  on(strip, 'pointerenter', warm);
  on(strip, 'focusin', warm);

  // Each choice gets a ticket; a slower, older choice that resolves late is dropped.
  let themeTicket = 0;

  if (switcher) {
    switcher.hidden = false;
    applyTheme(prefersDark.matches ? 'dark' : 'light');
    for (const radio of radios) {
      on(radio, 'change', () => {
        if (!radio.checked) return;
        chosen = true;
        const scheme = radio.value === 'dark' ? 'dark' : 'light';
        const ticket = ++themeTicket;
        // Swap once the new screenshot is decoded, so the popover never flashes empty.
        void ready(scheme).then(() => {
          if (disposed || ticket !== themeTicket) return;
          applyTheme(scheme);
          if (warmed.size > 0) warm();
        });
      });
    }
  }

  // ---- Live numbers --------------------------------------------------------------------------

  const valueEls = new Map<string, HTMLElement>();
  const secondEls = new Map<string, HTMLElement>();
  root.querySelectorAll<HTMLElement>('[data-value]').forEach((el) => valueEls.set(el.dataset.value!, el));
  root.querySelectorAll<HTMLElement>('[data-value2]').forEach((el) => secondEls.set(el.dataset.value2!, el));
  const bars = [...root.querySelectorAll<HTMLElement>('[data-core]')];
  const rings = new Map<string, SVGElement>();
  root.querySelectorAll<SVGElement>('[data-ring]').forEach((el) => rings.set(el.dataset.ring!, el));
  const sparkLine = root.querySelector<SVGPathElement>('[data-spark="line"]');
  const sparkArea = root.querySelector<SVGPathElement>('[data-spark="area"]');

  const gpuIndex = MENUBAR_ITEMS.findIndex((i) => i.id === 'gpu');
  const gpu = MENUBAR_ITEMS[gpuIndex];
  const coreWalks = CPU_CORES.map((_, i) => createWalk({ center: 1, spread: 0.25, seed: 900 + i }));

  let walks: Array<{ main: () => number; second?: () => number }> = [];
  let gpuSeries: number[] = [];

  function resetWalks() {
    const gpuStart = walkHistory(
      { center: gpu.center, spread: gpu.spread, seed: GPU_SPARK.seed },
      GPU_SPARK.points,
    );
    gpuSeries = gpuStart.values;
    walks = MENUBAR_ITEMS.map((item, i) => ({
      main: i === gpuIndex ? gpuStart.next : createWalk({ center: item.center, spread: item.spread, seed: seedFor(i) }),
      second: item.secondary
        ? createWalk({ ...item.secondary, seed: seedFor(i) + 100 })
        : undefined,
    }));
  }

  const write = (el: HTMLElement | undefined, text: string) => {
    if (el && el.textContent !== text) el.textContent = text;
  };

  /** Draws one frame: `live` walks every value; otherwise the centres the screenshots show. */
  function render(live: boolean) {
    let cpu = 0;
    MENUBAR_ITEMS.forEach((item, i) => {
      const value = live && item.spread > 0 ? walks[i].main() : item.center;
      if (item.id === 'cpu') cpu = value;
      if (item.id === 'gpu' && live) {
        gpuSeries = [...gpuSeries.slice(1), value];
        const { line, area } = sparkline(gpuSeries, GPU_SPARK.width, GPU_SPARK.height, GPU_SPARK.max);
        sparkLine?.setAttribute('d', line);
        sparkArea?.setAttribute('d', area);
      }
      write(valueEls.get(item.id), item.format(value, locale));
      if (item.secondary) {
        const second = live ? walks[i].second!() : item.secondary.center;
        write(secondEls.get(item.id), item.format(second, locale));
      }
      rings.get(item.id)?.setAttribute('stroke-dasharray', `${value.toFixed(1)} 100`);
    });
    const scale = cpu / MENUBAR_ITEMS[0].center;
    bars.forEach((bar, i) => {
      const load = live ? CPU_CORES[i] * scale * coreWalks[i]() : CPU_CORES[i];
      bar.style.transform = `scaleY(${(Math.min(100, Math.max(4, load)) / 100).toFixed(3)})`;
    });
  }

  const reduced = media(REDUCED, () => sync());
  let visible = false;
  let timer: ReturnType<typeof setTimeout> | undefined;
  let frame = 0;
  let running = false;

  function loop() {
    timer = setTimeout(() => {
      frame = requestAnimationFrame(() => {
        render(true);
        loop();
      });
    }, TICK_MS);
  }

  function stop() {
    clearTimeout(timer);
    cancelAnimationFrame(frame);
    running = false;
    delete root.dataset.live;
  }

  /** Runs the numbers only while the desktop is on screen, the tab is visible and motion is allowed. */
  function sync() {
    if (reduced.matches) {
      // Static values at the screenshots' centres, whether it was running, paused or never started.
      if (running) stop();
      resetWalks();
      render(false);
      return;
    }
    const shouldRun = visible && document.visibilityState === 'visible';
    if (shouldRun && !running) {
      running = true;
      root.dataset.live = 'true';
      loop();
    } else if (!shouldRun && running) {
      stop();
    }
  }

  resetWalks();
  const observer = new IntersectionObserver((entries) => {
    visible = entries.some((e) => e.isIntersecting);
    sync();
  });
  observer.observe(root);
  on(document, 'visibilitychange', sync);

  place();

  return () => {
    disposed = true;
    stop();
    observer.disconnect();
    for (const cleanup of cleanups) cleanup();
    delete root.dataset.ready;
  };
}
