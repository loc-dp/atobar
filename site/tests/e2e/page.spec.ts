import { expect, test, type Page } from '@playwright/test';
import { TOUR_STEPS } from '../../src/data/tour';
import { BASE, DOWNLOAD_URLS, PAGES, SITE_ORIGIN, openPage, scrollThrough } from './helpers';

const PUBLIC_BASE = `${SITE_ORIGIN}${BASE}`;

for (const { path, lang } of PAGES) {
  test.describe(`${path}`, () => {
    test('has no console errors, page errors or failed requests', async ({ page }) => {
      const problems: string[] = [];
      page.on('console', (m) => {
        if (m.type() === 'error') problems.push(`console error: ${m.text()}`);
      });
      page.on('pageerror', (e) => problems.push(`pageerror: ${e.message}`));
      page.on('requestfailed', (r) => problems.push(`request failed: ${r.url()} ${r.failure()?.errorText}`));
      page.on('response', (r) => {
        if (r.status() >= 400) problems.push(`HTTP ${r.status()}: ${r.url()}`);
      });
      await openPage(page, path);
      await scrollThrough(page);
      await page.waitForLoadState('networkidle');
      expect(problems).toEqual([]);
    });

    test('has no horizontal overflow', async ({ page }) => {
      await openPage(page, path);
      const { scrollWidth, innerWidth } = await page.evaluate(() => ({
        scrollWidth: document.documentElement.scrollWidth,
        innerWidth: window.innerWidth,
      }));
      expect(scrollWidth).toBeLessThanOrEqual(innerWidth);
    });

    test('every same-origin link and image answers 200, and every in-page link has a target', async ({ page }) => {
      await openPage(page, path);
      await scrollThrough(page);
      const { urls, fragments, ids } = await page.evaluate(() => {
        const urls = new Set<string>();
        const add = (value: string | null | undefined) => {
          if (!value) return;
          try {
            const url = new URL(value, location.href);
            url.hash = '';
            urls.add(url.href);
          } catch {
            // not a URL
          }
        };
        const fromSrcset = (srcset: string | null) => {
          for (const entry of (srcset ?? '').split(',')) add(entry.trim().split(/\s+/)[0]);
        };
        document.querySelectorAll('a[href]').forEach((a) => add(a.getAttribute('href')));
        document.querySelectorAll('img').forEach((img) => {
          add(img.getAttribute('src'));
          fromSrcset(img.getAttribute('srcset'));
        });
        document.querySelectorAll('source').forEach((s) => fromSrcset(s.getAttribute('srcset')));
        document.querySelectorAll('link[href]').forEach((l) => add(l.getAttribute('href')));
        document.querySelectorAll('script[src]').forEach((s) => add(s.getAttribute('src')));
        const fragments = [...document.querySelectorAll('a[href^="#"]')]
          .map((a) => a.getAttribute('href')!.slice(1))
          .filter(Boolean);
        const ids = [...document.querySelectorAll('[id]')].map((e) => e.id);
        return { urls: [...urls], fragments, ids };
      });
      const sameOrigin = urls.filter((u) => new URL(u).origin === new URL(page.url()).origin);
      expect(sameOrigin.length).toBeGreaterThan(40);
      const bad: string[] = [];
      for (let i = 0; i < sameOrigin.length; i += 16) {
        const chunk = sameOrigin.slice(i, i + 16);
        const responses = await Promise.all(chunk.map((u) => page.request.get(u)));
        responses.forEach((r, j) => {
          if (r.status() !== 200) bad.push(`${r.status()} ${chunk[j]}`);
        });
      }
      expect(bad).toEqual([]);
      expect(fragments.filter((f) => !ids.includes(decodeURIComponent(f)))).toEqual([]);
      // Every picture that is on the page has loaded (lazy ones too, after the scroll). The pinned
      // tour hides its list tiles (1px, for screen readers) and draws the same files on its stage.
      // Polled: 'networkidle' was already reached before the scroll, so it does not wait for them.
      const broken = () => page.evaluate(() =>
        [...document.querySelectorAll('img')]
          .filter((img) => img.offsetParent !== null && img.getBoundingClientRect().width > 0)
          .filter((img) => !img.closest('.is-pinned .tour-figure'))
          .filter((img) => !(img.complete && img.naturalWidth > 0))
          .map((img) => img.currentSrc || img.src),
      );
      await expect.poll(broken).toEqual([]);
    });

    test('puts every asset, font, image URL and the sitemap link under /atobar/', async ({ page }) => {
      const requested: string[] = [];
      page.on('request', (r) => {
        const url = new URL(r.url());
        if (url.origin === new URL(page.url() || r.url()).origin || url.hostname === '127.0.0.1') requested.push(url.pathname);
      });
      await openPage(page, path);
      await scrollThrough(page);
      await page.waitForLoadState('networkidle');
      expect(requested.length).toBeGreaterThan(20);
      expect(requested.filter((p) => !p.startsWith(BASE))).toEqual([]);
      expect(requested.some((p) => p.startsWith(`${BASE}fonts/`) && p.endsWith('.woff2'))).toBe(true);

      const head = await page.evaluate(() => {
        const attr = (selector: string, name: string) =>
          [...document.querySelectorAll(selector)].map((e) => e.getAttribute(name) ?? '');
        return {
          icon: attr('link[rel~="icon"]', 'href'),
          touch: attr('link[rel="apple-touch-icon"]', 'href'),
          sitemap: attr('link[rel="sitemap"]', 'href'),
          stylesheet: attr('link[rel="stylesheet"]', 'href'),
          preload: attr('link[rel="preload"]', 'href'),
          canonical: attr('link[rel="canonical"]', 'href'),
          alternate: attr('link[rel="alternate"][hreflang]', 'href'),
          ogImage: attr('meta[property="og:image"]', 'content'),
          ogUrl: attr('meta[property="og:url"]', 'content'),
          twitterImage: attr('meta[name="twitter:image"]', 'content'),
          jsonLd: [...document.querySelectorAll('script[type="application/ld+json"]')].map((s) => s.textContent ?? ''),
          // Every root-relative URL in the document body and head
          rooted: [
            ...document.querySelectorAll('[href], [src], [srcset]'),
          ].flatMap((e) => {
            const values = [e.getAttribute('href'), e.getAttribute('src')];
            for (const entry of (e.getAttribute('srcset') ?? '').split(',')) values.push(entry.trim().split(/\s+/)[0]);
            return values.filter((v): v is string => !!v && v.startsWith('/') && !v.startsWith('//'));
          }),
        };
      });
      for (const group of ['icon', 'touch', 'sitemap', 'stylesheet', 'preload'] as const) {
        for (const href of head[group]) expect(href, group).toMatch(/^\/atobar\//);
      }
      expect(head.icon.length).toBeGreaterThan(0);
      expect(head.touch.length).toBe(1);
      expect(head.sitemap).toEqual(['/atobar/sitemap-index.xml']);
      for (const group of ['canonical', 'alternate', 'ogImage', 'ogUrl', 'twitterImage'] as const) {
        expect(head[group].length, group).toBeGreaterThan(0);
        for (const url of head[group]) expect(url, group).toMatch(new RegExp(`^${PUBLIC_BASE}`));
      }
      expect(head.rooted.filter((u) => !u.startsWith(BASE))).toEqual([]);
      const urls = head.jsonLd.join(' ').match(/https?:\/\/[^"\s\\]+/g) ?? [];
      for (const url of urls.filter((u) => u.startsWith(SITE_ORIGIN))) expect(url).toMatch(new RegExp(`^${PUBLIC_BASE}`));
      // The two pages link to each other under the base too
      expect(head.alternate.some((u) => u.endsWith(`${BASE}vi/`))).toBe(true);
      expect(head.alternate.some((u) => u === PUBLIC_BASE)).toBe(true);
    });

    test('Download points at the DMG or the Releases page', async ({ page }) => {
      await openPage(page, path);
      const hrefs = await page.evaluate(() =>
        [...document.querySelectorAll<HTMLAnchorElement>('[data-nav-download], #hero-download, a[href$="AtoBar.dmg"]')].map(
          (a) => a.href,
        ),
      );
      expect(hrefs.length).toBeGreaterThanOrEqual(2);
      for (const href of hrefs) expect(DOWNLOAD_URLS).toContain(href);
    });

    test('the menu bar works from the keyboard', async ({ page }) => {
      await openPage(page, path);
      const inBar = () =>
        page.evaluate(() => document.activeElement?.closest('[role="tablist"]') !== null && document.activeElement?.getAttribute('role') === 'tab');
      let reached = false;
      for (let i = 0; i < 40 && !reached; i++) {
        await page.keyboard.press('Tab');
        reached = await inBar();
      }
      expect(reached, 'Tab reaches the menu bar').toBe(true);
      const cpu = page.locator('#hero-tab-cpu');
      const gpu = page.locator('#hero-tab-gpu');
      await expect(cpu).toBeFocused();
      await expect(cpu).toHaveAttribute('aria-selected', 'true');

      await page.keyboard.press('ArrowRight');
      await expect(gpu).toBeFocused();
      await expect(gpu).toHaveAttribute('aria-selected', 'true');
      await expect(page.locator('#hero-panel-gpu')).toBeVisible();
      await expect(page.locator('#hero-panel-cpu')).toBeHidden();
      // The panel's screenshot is the one drawn, and it loads
      const shot = page.locator('#hero-panel-gpu img:visible').first();
      await expect(shot).toBeVisible();
      await expect.poll(() => shot.evaluate((i: HTMLImageElement) => i.naturalWidth)).toBeGreaterThan(0);

      await page.keyboard.press('Home');
      await expect(cpu).toBeFocused();
      await expect(cpu).toHaveAttribute('aria-selected', 'true');
      await expect(page.locator('#hero-panel-cpu')).toBeVisible();
      await expect(page.locator('#hero-panel-gpu')).toBeHidden();
    });

    test('menu bar numbers: still under reduced motion, moving otherwise', async ({ browser }, testInfo) => {
      const use = testInfo.project.use;
      const readValues = (page: Page) =>
        page.evaluate(() =>
          [...document.querySelectorAll('[data-desktop] [data-value], [data-desktop] [data-value2]')].map((e) => e.textContent ?? ''),
        );
      const context = await browser.newContext({ ...use, reducedMotion: 'reduce' });
      const still = await context.newPage();
      await openPage(still, path);
      await still.locator('[data-desktop][data-ready="true"]').first().scrollIntoViewIfNeeded();
      const before = await readValues(still);
      expect(before.length).toBeGreaterThan(5);
      await still.waitForTimeout(3000);
      expect(await readValues(still)).toEqual(before);
      await expect(still.locator('[data-desktop]').first()).not.toHaveAttribute('data-live', 'true');
      await context.close();

      const live = await browser.newContext({ ...use, reducedMotion: 'no-preference' });
      const moving = await live.newPage();
      await openPage(moving, path);
      const start = await readValues(moving);
      await expect.poll(async () => JSON.stringify(await readValues(moving)), { timeout: 6000 }).not.toBe(JSON.stringify(start));
      await live.close();
    });

    test("preloads the hero popover of the visitor's own colour scheme, at high priority", async ({ page, browserName }) => {
      // Chromium reports the priority a request was made with; the other engines only get the markup check
      const priorities = new Map<string, string>();
      if (browserName === 'chromium') {
        const cdp = await page.context().newCDPSession(page);
        await cdp.send('Network.enable');
        cdp.on('Network.requestWillBeSent', (e) => {
          if (e.request.url.includes('/popover-cpu')) priorities.set(e.request.url, e.request.initialPriority);
        });
      }
      await openPage(page, path);
      const hero = await page.evaluate(() => {
        const scheme = matchMedia('(prefers-color-scheme: dark)').matches ? 'dark' : 'light';
        const links = [...document.querySelectorAll<HTMLLinkElement>('link[rel="preload"][as="image"][data-hero-preload]')];
        // The links that apply to this visitor: only the one for their scheme
        const applying = links.filter((l) => matchMedia(l.media).matches).map((l) => l.dataset.heroPreload);
        const link = links.find((l) => l.dataset.heroPreload === scheme);
        const img = [...document.querySelectorAll<HTMLImageElement>('#hero-panel-cpu img')].find((i) => i.offsetParent !== null);
        return {
          scheme,
          applying,
          shown: img?.currentSrc ?? '',
          preloaded: (link?.getAttribute('imagesrcset') ?? '').split(',').map((e) => new URL(e.trim().split(/\s+/)[0], location.href).href),
          fetchpriority: link?.getAttribute('fetchpriority'),
        };
      });
      expect(hero.applying).toEqual([hero.scheme]);
      expect(hero.fetchpriority).toBe('high');
      expect(hero.shown).not.toBe('');
      expect(hero.preloaded).toContain(hero.shown);
      if (browserName === 'chromium') expect(priorities.get(hero.shown), [...priorities].join('\n')).toBe('High');
    });

    test('does not show the language suggestion to an English browser', async ({ page }) => {
      await openPage(page, path);
      await expect(page.locator('[data-lang-suggest]')).toBeHidden();
    });
  });
}

test.describe('JavaScript off', () => {
  test.use({ javaScriptEnabled: false });

  for (const { path } of PAGES) {
    test(`${path} shows the stacked tour with every shot`, async ({ page }) => {
      await page.goto(path, { waitUntil: 'load' });
      const steps = page.locator('.tour__steps > li.tour-step');
      await expect(steps).toHaveCount(TOUR_STEPS.length);
      await expect(page.locator('[data-tour]')).not.toHaveClass(/is-pinned/);
      for (const step of TOUR_STEPS) {
        const li = page.locator(`#tour-${step.id}`);
        await li.scrollIntoViewIfNeeded();
        await expect(li.locator('h3')).toBeVisible();
        for (const visual of step.visuals) {
          const shot = visual.ranges ? visual.ranges[visual.ranges.length - 1].shot : visual.shot;
          // The figure draws the default range (the last one listed is the longest, 30d) or the shot itself
          const img = li.locator(`.tour-figure picture[data-shot="${visual.ranges ? 'history-cpu-30d' : shot}"] img`).first();
          await expect(img, `${step.id} ${shot}`).toBeVisible();
          await img.scrollIntoViewIfNeeded();
          await expect.poll(() => img.evaluate((i: HTMLImageElement) => i.complete && i.naturalWidth > 0), { timeout: 5000 }).toBe(true);
        }
      }
      // Hero: the CPU popover shows without script
      await expect(page.locator('#hero-panel-cpu')).toBeVisible();
    });
  }
});

test.describe('language suggestion', () => {
  test.use({ locale: 'vi-VN' });

  test('appears on the English page, stays dismissed after a reload, never redirects', async ({ page }) => {
    const navigations: string[] = [];
    page.on('framenavigated', (frame) => {
      if (frame === page.mainFrame()) navigations.push(new URL(frame.url()).pathname);
    });
    await openPage(page, '/atobar/');
    const bar = page.locator('[data-lang-suggest]');
    await expect(bar).toBeVisible();
    expect(new URL(page.url()).pathname).toBe('/atobar/');

    await bar.locator('[data-lang-suggest-close]').click();
    await expect(bar).toBeHidden();
    expect(await page.evaluate(() => localStorage.getItem('atobar.langSuggest'))).toBe('dismissed');

    await page.reload({ waitUntil: 'load' });
    await page.locator('[data-desktop][data-ready="true"]').first().waitFor({ state: 'attached' });
    // The suggestion script marks the bar once it has decided; only then is "hidden" meaningful
    await expect(bar).toHaveAttribute('data-checked', '');
    await expect(bar).toBeHidden();
    expect(new URL(page.url()).pathname).toBe('/atobar/');
    expect(navigations.every((p) => p === '/atobar/')).toBe(true);
  });

  test('is absent from the Vietnamese page', async ({ page }) => {
    await openPage(page, '/atobar/vi/');
    // The page's own island has started (openPage waits for it); the suggestion bar is not even
    // in the markup, so there is nothing for its script to decide
    await expect(page.locator('[data-lang-suggest]')).toHaveCount(0);
    expect(new URL(page.url()).pathname).toBe('/atobar/vi/');
  });
});

test.describe('Vietnamese diacritics', () => {
  test('headings and buttons on /vi/ do not clip and keep a roomy line height', async ({ page }) => {
    await openPage(page, '/atobar/vi/');
    await scrollThrough(page);
    const found = await page.evaluate(() =>
      [...document.querySelectorAll<HTMLElement>('h1, h2, h3, .btn')].map((el) => {
        const style = getComputedStyle(el);
        const fontSize = parseFloat(style.fontSize);
        const lineHeight = style.lineHeight === 'normal' ? NaN : parseFloat(style.lineHeight);
        return {
          label: `${el.tagName.toLowerCase()}${el.className ? '.' + String(el.className).split(' ').join('.') : ''} "${(el.textContent ?? '').trim().slice(0, 40)}"`,
          heading: /^H[1-3]$/.test(el.tagName),
          clipped: el.scrollHeight > el.clientHeight + 1,
          ratio: lineHeight / fontSize,
        };
      }),
    );
    expect(found.length).toBeGreaterThan(20);
    expect(found.filter((f) => f.clipped).map((f) => f.label)).toEqual([]);
    // 1.2 within the rounding of a computed pixel value (WebKit reports 1.19999 for a 1.2 line height)
    expect(found.filter((f) => f.heading && !(f.ratio >= 1.2 - 0.001)).map((f) => `${f.label} ${f.ratio}`)).toEqual([]);
  });
});
