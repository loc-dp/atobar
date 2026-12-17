import { defineConfig } from 'astro/config';
import sitemap from '@astrojs/sitemap';

export default defineConfig({
  site: 'https://loc-dp.github.io',
  base: '/atobar',
  trailingSlash: 'always',
  i18n: {
    defaultLocale: 'en',
    locales: ['en', 'vi'],
    routing: { prefixDefaultLocale: false },
  },
  integrations: [
    sitemap({
      // The social card pages (src/pages/og/) are screenshot sources, not pages to index
      filter: (page) => !new URL(page).pathname.startsWith('/atobar/og/'),
      i18n: { defaultLocale: 'en', locales: { en: 'en', vi: 'vi' } },
    }),
  ],
});
