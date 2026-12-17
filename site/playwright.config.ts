import { defineConfig, devices } from '@playwright/test';

// --ignore-lock: another preview of this project may be running; this one must not touch its lock.
// The site is served by `astro preview` under its base path, as GitHub Pages serves it. Build
// first (`npm run build`): the preview serves dist. Port 4391 is not used by the dev (4321) or
// the other preview servers.
const PORT = 4391;
const ORIGIN = `http://127.0.0.1:${PORT}`;

const schemes = ['light', 'dark'] as const;

const desktop = { viewport: { width: 1440, height: 900 }, deviceScaleFactor: 1, hasTouch: false, isMobile: false };

// The Customize geometry sets its own viewports and pointers, so it runs once per browser (the
// light desktop projects) instead of once per project.
const geometry = /customize\.spec\.ts/;

/** One project per browser, size and colour scheme: `chromium-desktop-light`, `webkit-mobile-dark`... */
function projects() {
  const out = [];
  for (const scheme of schemes) {
    out.push(
      {
        name: `chromium-desktop-${scheme}`,
        use: { ...devices['Desktop Chrome'], ...desktop, colorScheme: scheme },
      },
      {
        name: `chromium-mobile-${scheme}`,
        use: { ...devices['Pixel 7'], viewport: { width: 390, height: 844 }, colorScheme: scheme },
      },
      {
        name: `webkit-desktop-${scheme}`,
        use: { ...devices['Desktop Safari'], ...desktop, colorScheme: scheme },
      },
      {
        name: `webkit-mobile-${scheme}`,
        use: { ...devices['iPhone 14'], viewport: { width: 390, height: 844 }, colorScheme: scheme },
      },
      {
        // Firefox has no mobile emulation (isMobile), so only the desktop size runs there.
        name: `firefox-desktop-${scheme}`,
        use: { ...devices['Desktop Firefox'], ...desktop, colorScheme: scheme },
      },
    );
  }
  return out.map((project) => (project.name.endsWith('-desktop-light') ? project : { ...project, testIgnore: geometry }));
}

export default defineConfig({
  testDir: './tests/e2e',
  fullyParallel: true,
  forbidOnly: !!process.env.CI,
  retries: 0,
  reporter: [['list']],
  use: {
    baseURL: ORIGIN,
    trace: 'retain-on-failure',
  },
  projects: projects(),
  webServer: {
    command: `npx astro preview --ignore-lock --host 127.0.0.1 --port ${PORT}`,
    url: `${ORIGIN}/atobar/`,
    reuseExistingServer: false,
    timeout: 60_000,
  },
});
