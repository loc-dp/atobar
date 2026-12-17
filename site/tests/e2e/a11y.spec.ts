import AxeBuilder from '@axe-core/playwright';
import { expect, test } from '@playwright/test';
import { PAGES, openPage, scrollThrough } from './helpers';

// Zero serious or critical violations, in the project's colour scheme (light and dark projects)
for (const { path } of PAGES) {
  test(`${path} has no serious or critical accessibility violations`, async ({ page }, testInfo) => {
    await openPage(page, path);
    // Load every lazy image and let the entrance animations settle before axe measures contrast
    await scrollThrough(page);
    await page.evaluate(() => window.scrollTo(0, 0));
    await page.waitForLoadState('networkidle');
    // Entrance animations and transitions finish before axe measures contrast against them.
    // Endless loops (the live readings' pulse and the like) never finish, so they are not waited for.
    await page.waitForFunction(
      () =>
        document
          .getAnimations()
          .filter((a) => a.effect?.getComputedTiming().iterations !== Infinity)
          .every((a) => a.playState !== 'running' && a.playState !== 'pending'),
      undefined,
      { timeout: 10_000 },
    );

    const results = await new AxeBuilder({ page }).withTags(['wcag2a', 'wcag2aa', 'wcag21a', 'wcag21aa', 'wcag22aa', 'best-practice']).analyze();
    const blocking = results.violations.filter((v) => v.impact === 'serious' || v.impact === 'critical');
    const summary = blocking.map((v) => `${v.impact} ${v.id}: ${v.nodes.slice(0, 3).map((n) => n.target.join(' ')).join(' | ')}`);
    await testInfo.attach('axe-violations.json', { body: JSON.stringify(results.violations, null, 2), contentType: 'application/json' });
    expect(summary).toEqual([]);
  });
}
