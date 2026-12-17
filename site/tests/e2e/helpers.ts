import type { Page } from '@playwright/test';

export const BASE = '/atobar/';
export const SITE_ORIGIN = 'https://loc-dp.github.io';

export const PAGES = [
  { path: '/atobar/', lang: 'en' },
  { path: '/atobar/vi/', lang: 'vi' },
] as const;

export const DOWNLOAD_URLS = [
  'https://github.com/loc-dp/atobar/releases/latest/download/AtoBar.dmg',
  'https://github.com/loc-dp/atobar/releases',
];

/** Opens a page and waits until the live desktop's script has wired it (or the page has loaded without JS). */
export async function openPage(page: Page, path: string, { script = true }: { script?: boolean } = {}) {
  await page.goto(path, { waitUntil: 'load' });
  if (script) await page.locator('[data-desktop][data-ready="true"]').first().waitFor({ state: 'attached' });
}

/** Scrolls down the page in viewport steps so every lazy image is asked for, then back to the top. */
export async function scrollThrough(page: Page) {
  await page.evaluate(async () => {
    const step = Math.max(200, window.innerHeight * 0.6);
    for (let y = 0; y < document.documentElement.scrollHeight; y += step) {
      window.scrollTo(0, y);
      await new Promise((r) => setTimeout(r, 120));
    }
    window.scrollTo(0, document.documentElement.scrollHeight);
    await new Promise((r) => setTimeout(r, 100));
  });
}
