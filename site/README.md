# AtoBar website

The landing page, built with Astro. English is at `/atobar/`, Vietnamese at `/atobar/vi/`.

- Develop: `npm install`, then `npm run dev`.
- Screenshots come from `Scripts/render-shots.sh` (run from the repo root).
- Social cards (OG images) come from `node scripts/og.mjs`.
- Check: `npm test`. It builds the site offline first (the `pretest` script), because the tests read `dist` and assert the page as it looks with no release. That leaves an offline build in `dist`; run `npm run build` again for one with the release.
- End to end: `npm run build && npm run test:e2e` runs Playwright (Chromium, WebKit and Firefox, light and dark, desktop and phone) against `astro preview`; install the browsers once with `npx playwright install chromium webkit firefox`. `npm run budget` checks the page weight budgets on `dist`.

The build reads the latest GitHub release for the download link and version. With no release, or offline, Download points to the Releases page. Set `ATOBAR_OFFLINE=1` to skip the lookup.

The `Site` workflow deploys to GitHub Pages on pushes to `main` that touch `site/`, and when a release is published. On a pull request that touches `site/` it only builds and tests; it never uploads or deploys.

Publishing a release starts the `Site` workflow again on the default branch. Upload `AtoBar.dmg` and `SHA256SUMS.txt` before publishing the release, or run the Site workflow manually (Actions › Site › Run workflow) afterwards.

## First deploy

1. In the repository, set Settings › Pages › Source to "GitHub Actions" before the first push to `main`. Without it the deploy job has no Pages site to publish to.
2. Publish the first release with exactly two files, `AtoBar.dmg` and `SHA256SUMS.txt` (both come from `Scripts/build-app.sh`), before or alongside the first deploy. Until a release exists the page builds with Download pointing to the Releases page and no version or checksum.
3. Get `.github/workflows/site.yml` onto `main` before publishing that release: a release only starts the workflow again on the default branch, so the redispatch cannot work until the file is there.
