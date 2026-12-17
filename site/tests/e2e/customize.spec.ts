import { expect, test, type Page } from '@playwright/test';
import { openPage } from './helpers';

// The Customize window: a Settings screenshot whose sidebar rows are hit areas laid over the
// picture (fine pointer, 700px and wider), and a segmented control for touch and narrow windows.
// Geometry does not depend on the colour scheme, so playwright.config.ts runs this file in the
// light desktop project of each browser only.

const PAGES = ['/atobar/', '/atobar/vi/'];
// `top` is the sidebar row's top edge in the 1x Settings captures (820x612) and the tab hit areas
// in Customize.astro use the same numbers. They are tied to the current captures: after a
// ./Scripts/render-shots.sh re-render that moves the sidebar, update them here and there.
const PANES = [
  { id: 'menubar', top: 84 },
  { id: 'appearance', top: 116 },
] as const;
const WINDOW_WIDTH = 820; // the 1x screenshot's width, in px
const ROW = { left: 10, width: 180, height: 32 };

interface Box {
  x: number;
  y: number;
  width: number;
  height: number;
}

/** The share of `row` that `hit` covers. */
function coverage(hit: Box, row: Box): number {
  const w = Math.min(hit.x + hit.width, row.x + row.width) - Math.max(hit.x, row.x);
  const h = Math.min(hit.y + hit.height, row.y + row.height) - Math.max(hit.y, row.y);
  return w > 0 && h > 0 ? (w * h) / (row.width * row.height) : 0;
}

async function prepare(page: Page, path: string) {
  await openPage(page, path);
  await page.locator('.cz-window').scrollIntoViewIfNeeded();
  // Load the panes' images so the window has its height
  await page.evaluate(() => {
    document.querySelectorAll<HTMLImageElement>('.cz-window img').forEach((img) => (img.loading = 'eager'));
  });
  await expect
    .poll(() => page.evaluate(() => document.querySelector<HTMLImageElement>('.cz-pane--appearance img')!.complete))
    .toBe(true);
}

/**
 * Where the selected sidebar row is drawn in the pane screenshot that is showing (1x px of the
 * 820px window): the highlighted run of rows down the column just inside the sidebar's right edge.
 */
function highlightedRow(page: Page, pane: string) {
  return page.evaluate(
    async ({ pane, x }) => {
      const img = document.querySelector<HTMLImageElement>(`.cz-pane--${pane} img`)!;
      const bitmap = await createImageBitmap(img);
      const canvas = document.createElement('canvas');
      canvas.width = bitmap.width;
      canvas.height = bitmap.height;
      const context = canvas.getContext('2d', { willReadFrequently: true })!;
      context.drawImage(bitmap, 0, 0);
      const scale = bitmap.width / 820;
      const column = context.getImageData(Math.round(x * scale), 0, 1, Math.min(bitmap.height, Math.round(320 * scale))).data;
      const at = (y: number) => [column[y * 4], column[y * 4 + 1], column[y * 4 + 2]];
      const baseline = at(Math.round(260 * scale));
      const differs = (y: number) => at(y).reduce((sum, v, i) => sum + Math.abs(v - baseline[i]), 0) > 20;
      const rows: Array<[number, number]> = [];
      let start = -1;
      for (let y = 0; y < column.length / 4; y++) {
        if (differs(y) && start < 0) start = y;
        if (!differs(y) && start >= 0) {
          rows.push([start / scale, y / scale]);
          start = -1;
        }
      }
      // The sidebar row is the run about 32px tall below the window's title bar (the toggle above it is taller)
      const run = rows.find(([a, b]) => a > 60 && b - a > 26 && b - a < 38);
      return run ? { top: run[0], height: run[1] - run[0] } : null;
    },
    { pane, x: ROW.left + ROW.width - 6 },
  );
}

for (const width of [768, 1024, 1440]) {
  test.describe(`fine pointer, ${width}px`, () => {
    test.use({ viewport: { width, height: 1000 }, hasTouch: false, isMobile: false });

    for (const path of PAGES) {
      test(`${path}: each sidebar hit area covers its own row and shows its pane`, async ({ page }) => {
        await prepare(page, path);
        expect(await page.evaluate(() => matchMedia('(hover: hover) and (pointer: fine)').matches)).toBe(true);

        for (const pane of PANES) {
          const tab = page.locator(`.cz-tab[data-pane="${pane.id}"]`);
          // Click the hit area itself: the pane radio behind it is checked, the pane is shown
          await tab.click();
          await expect(page.locator(`input[data-cz-pane="${pane.id}"]`)).toBeChecked();
          const other = PANES.find((p) => p.id !== pane.id)!;
          await expect(page.locator(`.cz-pane--${pane.id}`)).toBeVisible();
          await expect(page.locator(`.cz-pane--${other.id}`)).toBeHidden();

          const win = (await page.locator('.cz-window').boundingBox())!;
          const hit = (await tab.boundingBox())!;
          const scale = win.width / WINDOW_WIDTH;
          // The row as the screenshot draws it: the highlighted row of the pane that is showing
          const drawn = await highlightedRow(page, pane.id);
          expect(drawn, `${pane.id} highlighted row found in the screenshot`).not.toBeNull();
          expect(Math.abs(drawn!.top - pane.top), `${pane.id} row top in the screenshot`).toBeLessThanOrEqual(2);
          const row: Box = {
            x: win.x + ROW.left * scale,
            y: win.y + drawn!.top * scale,
            width: ROW.width * scale,
            height: drawn!.height * scale,
          };
          const share = coverage(hit, row);
          expect(share, `${pane.id} hit area over its row at ${width}px`).toBeGreaterThan(0.9);
          // ...and not over the other row
          const otherRow: Box = { ...row, y: win.y + other.top * scale, height: ROW.height * scale };
          expect(coverage(hit, otherRow)).toBeLessThan(0.1);
        }
      });
    }
  });
}

test.describe('coarse pointer, 390px', () => {
  test.skip(({ browserName }) => browserName === 'firefox', 'Firefox has no mobile emulation');
  test.use({ viewport: { width: 390, height: 844 }, hasTouch: true, isMobile: true, deviceScaleFactor: 2 });

  for (const path of PAGES) {
    test(`${path}: the segmented pane control has 44px options and switches panes`, async ({ page }) => {
      await prepare(page, path);
      expect(await page.evaluate(() => matchMedia('(pointer: coarse)').matches)).toBe(true);
      // The sidebar overlay is not offered to a finger
      await expect(page.locator('.cz-tabs')).toBeHidden();

      const options = page.locator('.cz-panes .cz-seg__option');
      await expect(options).toHaveCount(2);
      for (const option of await options.all()) {
        await expect(option).toBeVisible();
        expect((await option.boundingBox())!.height).toBeGreaterThanOrEqual(44);
      }
      await options.nth(0).tap();
      await expect(page.locator('.cz-pane--menubar')).toBeVisible();
      await expect(page.locator('.cz-pane--appearance')).toBeHidden();
      await options.nth(1).tap();
      await expect(page.locator('.cz-pane--appearance')).toBeVisible();
      await expect(page.locator('.cz-pane--menubar')).toBeHidden();
    });
  }
});

for (const width of [360, 390, 699]) {
  test(`the Settings window has a width below 700px (${width}px)`, async ({ browser }, testInfo) => {
    const context = await browser.newContext({ ...testInfo.project.use, viewport: { width, height: 800 } });
    const page = await context.newPage();
    for (const path of PAGES) {
      await prepare(page, path);
      const box = (await page.locator('.cz-window').boundingBox())!;
      expect(box.width, `${path} window at ${width}px`).toBeGreaterThan(0);
      expect(box.height).toBeGreaterThan(0);
      expect(box.x).toBeGreaterThanOrEqual(0);
      expect(box.x + box.width).toBeLessThanOrEqual(width);
    }
    await context.close();
  });
}
