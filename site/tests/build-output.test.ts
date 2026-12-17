import { existsSync, readdirSync, readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { describe, expect, it } from 'vitest';
import { TOUR_STEPS } from '../src/data/tour';
import en from '../src/i18n/en.json';
import vi from '../src/i18n/vi.json';

const dist = resolve(__dirname, '../dist');
const EN_URL = 'https://loc-dp.github.io/atobar/';
const VI_URL = 'https://loc-dp.github.io/atobar/vi/';

function read(rel: string): string {
  return readFileSync(resolve(dist, rel), 'utf8');
}

function tags(html: string, name: string): string[] {
  return html.match(new RegExp(`<${name}\\b[^>]*>`, 'g')) ?? [];
}

function attr(tag: string, name: string): string | undefined {
  return tag.match(new RegExp(`\\s${name}="([^"]*)"`))?.[1];
}

/** Width and height from a PNG's IHDR chunk. */
function pngSize(path: string): { width: number; height: number } {
  const png = readFileSync(path);
  expect(png.subarray(1, 4).toString('latin1')).toBe('PNG');
  return { width: png.readUInt32BE(16), height: png.readUInt32BE(20) };
}

const pages = [
  { file: 'index.html', lang: 'en', self: EN_URL, locale: 'en_US', altLocale: 'vi_VN', og: `${EN_URL}og-en.png` },
  { file: 'vi/index.html', lang: 'vi', self: VI_URL, locale: 'vi_VN', altLocale: 'en_US', og: `${EN_URL}og-vi.png` },
];

/** Root-relative URLs found in src/href/srcset/imagesrcset/content attributes (either quote style). */
function rootRelativeUrls(html: string): string[] {
  const urls: string[] = [];
  for (const m of html.matchAll(/\s(src|href|srcset|imagesrcset|content)=(?:"([^"]*)"|'([^']*)')/g)) {
    const value = m[2] ?? m[3] ?? '';
    const entries = m[1].endsWith('srcset') ? value.split(',').map((e) => e.trim().split(/\s+/)[0]) : [value];
    urls.push(...entries.filter((u) => u.startsWith('/')));
  }
  return urls;
}

function badRootRelative(html: string): string[] {
  return rootRelativeUrls(html).filter((u) => !(u === '/atobar' || u.startsWith('/atobar/')));
}

describe('rootRelativeUrls checker', () => {
  it('accepts urls under /atobar/', () => {
    expect(badRootRelative('<a href="/atobar/vi/"><img srcset="/atobar/a.webp 1x, /atobar/b.webp 2x">')).toEqual([]);
  });

  it('flags missing base, srcset entries, content, single quotes and protocol-relative urls', () => {
    expect(badRootRelative('<a href="/vi/">')).toEqual(['/vi/']);
    expect(badRootRelative('<img srcset="/atobar/a.webp 1x, /b.webp 2x">')).toEqual(['/b.webp']);
    expect(badRootRelative('<link imagesrcset="/x.webp 1x">')).toEqual(['/x.webp']);
    expect(badRootRelative('<meta content="/og.png">')).toEqual(['/og.png']);
    expect(badRootRelative("<script src='/s.js'>")).toEqual(['/s.js']);
    expect(badRootRelative('<img src="//cdn.example.com/a.png">')).toEqual(['//cdn.example.com/a.png']);
    expect(badRootRelative('<a href="/atobarx/">')).toEqual(['/atobarx/']);
  });
});

describe('built site (run `npm run build` first)', () => {
  it('has a dist folder', () => {
    expect(existsSync(dist)).toBe(true);
  });

  for (const page of pages) {
    describe(page.file, () => {
      const html = () => read(page.file);

      it(`sets <html lang="${page.lang}">`, () => {
        expect(html()).toContain(`<html lang="${page.lang}"`);
      });

      it('has a self canonical', () => {
        const canonical = tags(html(), 'link').filter((t) => attr(t, 'rel') === 'canonical');
        expect(canonical).toHaveLength(1);
        expect(attr(canonical[0], 'href')).toBe(page.self);
      });

      it('has exactly three reciprocal hreflang alternates', () => {
        const alts = tags(html(), 'link').filter((t) => attr(t, 'rel') === 'alternate');
        expect(alts).toHaveLength(3);
        const byLang = Object.fromEntries(alts.map((t) => [attr(t, 'hreflang'), attr(t, 'href')]));
        expect(byLang).toEqual({ en: EN_URL, vi: VI_URL, 'x-default': EN_URL });
      });

      it('has Open Graph locale and twitter card', () => {
        const metas = tags(html(), 'meta');
        const content = (key: string, value: string) =>
          metas.filter((t) => attr(t, key) === value).map((t) => attr(t, 'content'));
        expect(content('property', 'og:locale')).toEqual([page.locale]);
        expect(content('property', 'og:locale:alternate')).toEqual([page.altLocale]);
        expect(content('name', 'twitter:card')).toEqual(['summary_large_image']);
        expect(content('property', 'og:url')).toEqual([page.self]);
        expect(content('property', 'og:image')).toEqual([page.og]);
        expect(content('name', 'twitter:image')).toEqual([page.og]);
      });

      it('points og:image at a 1200x630 PNG that ships in dist', () => {
        const metas = tags(html(), 'meta');
        const content = (value: string) =>
          metas.filter((t) => attr(t, 'property') === value).map((t) => attr(t, 'content'));
        const [image] = content('og:image');
        expect(image).toMatch(/^https:\/\/loc-dp\.github\.io\/atobar\/og-(en|vi)\.png$/);
        expect(image.endsWith(`og-${page.lang}.png`)).toBe(true);
        expect(content('og:image:width')).toEqual(['1200']);
        expect(content('og:image:height')).toEqual(['630']);
        expect(pngSize(resolve(dist, `og-${page.lang}.png`))).toEqual({ width: 1200, height: 630 });
      });

      it('describes the app in one SoftwareApplication JSON-LD block, without ratings', () => {
        const blocks = [...html().matchAll(/<script type="application\/ld\+json">([\s\S]*?)<\/script>/g)];
        expect(blocks).toHaveLength(1);
        const raw = blocks[0][1];
        const data = JSON.parse(raw);
        expect(data).toEqual({
          '@context': 'https://schema.org',
          '@type': 'SoftwareApplication',
          name: 'AtoBar',
          description: phrase(page.lang, 'meta.description'),
          url: page.self,
          image: page.og,
          operatingSystem: 'macOS 13.5 or later',
          applicationCategory: 'UtilitiesApplication',
          offers: { '@type': 'Offer', price: '0', priceCurrency: 'USD' },
          downloadUrl: 'https://github.com/loc-dp/atobar/releases',
          license: 'https://www.gnu.org/licenses/gpl-3.0.html',
          inLanguage: page.lang,
        });
        expect(raw).not.toMatch(/aggregateRating|ratingValue|"review"|softwareVersion/);
      });

      it('links the sitemap index from the head', () => {
        const head = html().slice(0, html().indexOf('</head>'));
        const links = tags(head, 'link').filter((t) => attr(t, 'rel') === 'sitemap');
        expect(links).toHaveLength(1);
        expect(attr(links[0], 'type')).toBe('application/xml');
        expect(attr(links[0], 'href')).toBe('/atobar/sitemap-index.xml');
      });

      it('has a title and description', () => {
        const h = html();
        expect(h).toMatch(/<title>[^<]+<\/title>/);
        expect(tags(h, 'meta').some((t) => attr(t, 'name') === 'description' && !!attr(t, 'content'))).toBe(true);
      });

      it('keeps every root-relative src/href under /atobar/', () => {
        expect(badRootRelative(html())).toEqual([]);
      });
    });
  }

  it('serves the fonts under /atobar/ from emitted CSS and preload', () => {
    const cssDir = resolve(dist, '_astro');
    const css = readdirSync(cssDir)
      .filter((f) => f.endsWith('.css'))
      .map((f) => readFileSync(resolve(cssDir, f), 'utf8'))
      .join('\n');
    const urls = [...css.matchAll(/url\(([^)]+)\)/g)].map((m) => m[1].replace(/['"]/g, ''));
    expect(urls.filter((u) => u.endsWith('.woff2')).sort()).toEqual([
      '/atobar/fonts/BeVietnamPro-Bold.woff2',
      '/atobar/fonts/BeVietnamPro-SemiBold.woff2',
    ]);
    expect(urls.filter((u) => u.startsWith('/') && !u.startsWith('/atobar/'))).toEqual([]);
    for (const page of pages) {
      const preload = tags(read(page.file), 'link').filter((t) => attr(t, 'rel') === 'preload' && attr(t, 'as') === 'font');
      expect(preload.map((t) => attr(t, 'href'))).toEqual(['/atobar/fonts/BeVietnamPro-Bold.woff2']);
      expect(preload[0]).toContain('crossorigin');
    }
    expect(existsSync(resolve(dist, 'fonts/BeVietnamPro-Bold.woff2'))).toBe(true);
    expect(existsSync(resolve(dist, 'fonts/BeVietnamPro-SemiBold.woff2'))).toBe(true);
  });

  it('keeps the social card pages out of the sitemap', () => {
    const sitemap = read('sitemap-0.xml');
    expect(sitemap).not.toContain('/og/');
    expect([...sitemap.matchAll(/<loc>([^<]*)<\/loc>/g)].map((m) => m[1]).sort()).toEqual([EN_URL, VI_URL]);
  });

  it('serves a robots.txt that allows all and names the sitemap index', () => {
    const robots = read('robots.txt');
    expect(robots).toMatch(/^User-agent: \*$/m);
    expect(robots).toMatch(/^Allow: \/$/m);
    expect(robots).not.toMatch(/^Disallow:\s*\S/m);
    expect(robots).toMatch(/^Sitemap: https:\/\/loc-dp\.github\.io\/atobar\/sitemap-index\.xml$/m);
  });

  for (const locale of ['en', 'vi'] as const) {
    it(`renders the ${locale} social card page, marked noindex and labelled as demo readings`, () => {
      const html = read(`og/${locale}/index.html`);
      expect(html).toContain(`<html lang="${locale}"`);
      const robots = tags(html, 'meta').filter((t) => attr(t, 'name') === 'robots');
      expect(robots.map((t) => attr(t, 'content'))).toEqual(['noindex']);
      expect(decode(html)).toContain(phrase(locale, 'hero.title'));
      expect(decode(html)).toContain(phrase(locale, 'hero.demoLabel'));
      expect(tags(html, 'link').some((t) => attr(t, 'rel') === 'canonical')).toBe(false);
      expect(badRootRelative(html)).toEqual([]);
    });
  }

  it('emits a sitemap index and a sitemap with alternates for both URLs', () => {
    expect(existsSync(resolve(dist, 'sitemap-index.xml'))).toBe(true);
    const sitemap = read('sitemap-0.xml');
    expect(sitemap).toContain('xmlns:xhtml');
    for (const url of [EN_URL, VI_URL]) {
      expect(sitemap).toContain(`<loc>${url}</loc>`);
    }
    const links = sitemap.match(/<xhtml:link[^>]*>/g) ?? [];
    for (const lang of ['en', 'vi']) {
      const expected = lang === 'en' ? EN_URL : VI_URL;
      expect(links.some((l) => l.includes(`hreflang="${lang}"`) && l.includes(`href="${expected}"`))).toBe(true);
    }
  });
});

/** The live desktop's markup: from the tablist to the caption (the popover panels sit between). */
function desktopMarkup(html: string): string {
  const start = html.indexOf('data-desktop');
  const end = html.indexOf('data-desktop-caption');
  expect(start, 'desktop root').toBeGreaterThan(-1);
  expect(end, 'desktop caption').toBeGreaterThan(start);
  return html.slice(start, end);
}

/** Each tabpanel's opening tag plus its contents, keyed by data-panel. */
function panels(html: string): Map<string, { open: string; body: string }> {
  const out = new Map<string, { open: string; body: string }>();
  const parts = html.split(/(?=<div\b[^>]*role="tabpanel")/).slice(1);
  for (const part of parts) {
    const open = part.match(/^<div\b[^>]*>/)![0];
    out.set(attr(open, 'data-panel')!, { open, body: part });
  }
  return out;
}

/** The 2x URL from an <img>'s srcset. */
function twoX(img: string): string {
  const srcset = attr(img, 'srcset') ?? '';
  const entry = srcset.split(',').map((e) => e.trim()).find((e) => e.endsWith(' 2x'));
  return entry!.split(/\s+/)[0];
}

const shotFile = (lang: string, scheme: string, name: string) =>
  readFileSync(resolve(__dirname, `../src/assets/shots/${lang}/${scheme}/${name}.webp`));
const distFile = (url: string) => readFileSync(resolve(dist, url.replace(/^\/atobar\//, '')));

const ITEMS = ['cpu', 'gpu', 'memory', 'disks', 'network', 'sensors', 'power', 'weather', 'time'];

describe('hero and live desktop (run `ATOBAR_OFFLINE=1 npm run build` first)', () => {
  for (const page of pages) {
    describe(page.file, () => {
      const html = () => read(page.file);

      it('renders a tablist of the nine menu bar items with CPU selected', () => {
        const tabs = tags(desktopMarkup(html()), 'button').filter((t) => attr(t, 'role') === 'tab');
        expect(tabs.map((t) => attr(t, 'id'))).toEqual(ITEMS.map((i) => `hero-tab-${i}`));
        expect(tabs.map((t) => attr(t, 'aria-selected'))).toEqual(ITEMS.map((i) => String(i === 'cpu')));
        expect(tabs.map((t) => attr(t, 'tabindex'))).toEqual(ITEMS.map((i) => (i === 'cpu' ? '0' : '-1')));
        expect(tabs.map((t) => attr(t, 'aria-controls'))).toEqual(ITEMS.map((i) => `hero-panel-${i}`));
      });

      it('shows only the CPU panel', () => {
        const all = panels(desktopMarkup(html()));
        expect([...all.keys()]).toEqual(ITEMS);
        for (const [id, { open }] of all) {
          expect(/\shidden(?=[\s>=])/.test(open), id).toBe(id !== 'cpu');
          expect(attr(open, 'aria-labelledby')).toBe(`hero-tab-${id}`);
        }
      });

      it('pins each demo panel to one scheme: no prefers-color-scheme <source>', () => {
        const markup = desktopMarkup(html());
        expect(markup).not.toMatch(/<source\b/);
        for (const [id, { body }] of panels(markup)) {
          const pictures = tags(body, 'picture').map((t) => attr(t, 'class'));
          expect(pictures, id).toEqual(['ld-shot ld-shot--light', 'ld-shot ld-shot--dark']);
        }
      });

      it('uses the light popover file by default and the dark file for the dark picture', () => {
        const lang = page.lang;
        const cpu = panels(desktopMarkup(html())).get('cpu')!.body;
        const [light, dark] = tags(cpu, 'img');
        expect(distFile(twoX(light)).equals(shotFile(lang, 'light', 'popover-cpu'))).toBe(true);
        expect(distFile(twoX(light)).equals(shotFile(lang, 'dark', 'popover-cpu'))).toBe(false);
        expect(distFile(twoX(dark)).equals(shotFile(lang, 'dark', 'popover-cpu'))).toBe(true);
      });

      it('gives only the default light CPU popover a high fetch priority', () => {
        const imgs = tags(desktopMarkup(html()), 'img');
        const eager = imgs.filter((t) => attr(t, 'loading') === 'eager');
        expect(eager).toHaveLength(1);
        expect(attr(eager[0], 'fetchpriority')).toBe('high');
        expect(imgs.filter((t) => attr(t, 'fetchpriority') === 'high')).toHaveLength(1);
        expect(distFile(twoX(eager[0])).equals(shotFile(page.lang, 'light', 'popover-cpu'))).toBe(true);
        expect(imgs.filter((t) => attr(t, 'loading') === 'lazy')).toHaveLength(imgs.length - 1);
      });

      it('preloads the CPU popover of each colour scheme at high priority, matching the images', () => {
        const head = html().slice(0, html().indexOf('</head>'));
        const preloads = tags(head, 'link').filter((t) => attr(t, 'rel') === 'preload' && attr(t, 'as') === 'image');
        expect(preloads.map((t) => attr(t, 'media'))).toEqual([
          '(prefers-color-scheme: light)',
          '(prefers-color-scheme: dark)',
        ]);
        const [light, dark] = tags(panels(desktopMarkup(html())).get('cpu')!.body, 'img');
        [light, dark].forEach((img, i) => {
          expect(attr(preloads[i], 'fetchpriority')).toBe('high');
          // The same srcset the image uses, so the browser reuses the preloaded file
          expect(attr(preloads[i], 'imagesrcset')).toBe(attr(img, 'srcset'));
        });
        expect(distFile(twoX(preloads[1].replace('imagesrcset', 'srcset'))).equals(shotFile(page.lang, 'dark', 'popover-cpu'))).toBe(true);
      });

      it('server-renders the centre values the screenshots show', () => {
        const markup = desktopMarkup(html());
        const value = (key: string, id: string) =>
          markup.match(new RegExp(`${key}="${id}"[^>]*>([^<]*)<`))?.[1];
        expect(ITEMS.map((id) => value('data-value', id))).toEqual([
          '23%', '18%', '34%', '52%', '2.4MB', '58°C', '85%', '24°C', '09:41',
        ]);
        expect(value('data-value2', 'network')).toBe('180KB');
      });

      it('localises the fake menu titles', () => {
        const titles = [...desktopMarkup(html()).matchAll(/class="ld-menu"[^>]*>([^<]*)</g)].map((m) => m[1]);
        expect(titles).toEqual(
          page.lang === 'vi'
            ? ['Tệp', 'Sửa', 'Xem', 'Đi', 'Cửa sổ', 'Trợ giúp']
            : ['File', 'Edit', 'View', 'Go', 'Window', 'Help'],
        );
      });

      it('points both Download links at the Releases page when there is no release', () => {
        const links = tags(html(), 'a').filter((t) => attr(t, 'id') === 'hero-download' || /data-nav-download/.test(t));
        expect(links).toHaveLength(2);
        for (const link of links) expect(attr(link, 'href')).toBe('https://github.com/loc-dp/atobar/releases');
        expect(html()).not.toMatch(/undefined|\bvnull\b/);
        expect(html()).not.toContain('hero__release');
      });

      it('links to the other language in its own language', () => {
        const other = page.lang === 'en' ? { lang: 'vi', href: '/atobar/vi/', text: 'Tiếng Việt' } : { lang: 'en', href: '/atobar/', text: 'English' };
        const link = html().match(/<a\b[^>]*class="site-nav__lang[^"]*"[^>]*>[\s\S]*?<\/a>/)?.[0] ?? '';
        expect(attr(link, 'href')).toBe(other.href);
        expect(attr(link, 'hreflang')).toBe(other.lang);
        expect(attr(link, 'lang')).toBe(other.lang);
        expect(link.replace(/<[^>]+>/g, '').trim()).toBe(other.text);
      });

      it('links a favicon and touch icon under /atobar/ that exist in dist', () => {
        const links = tags(html(), 'link');
        const icon = links.find((t) => attr(t, 'rel') === 'icon');
        const touch = links.find((t) => attr(t, 'rel') === 'apple-touch-icon');
        expect(attr(icon!, 'href')).toBe('/atobar/favicon.png');
        expect(attr(touch!, 'href')).toBe('/atobar/apple-touch-icon.png');
        expect(existsSync(resolve(dist, 'favicon.png'))).toBe(true);
        expect(existsSync(resolve(dist, 'apple-touch-icon.png'))).toBe(true);
      });

      it('has one h1', () => {
        expect(tags(html(), 'h1')).toHaveLength(1);
      });

      it('keeps names and commands in the copy out of machine translation', () => {
        const h = html();
        const sub = h.slice(h.indexOf('class="hero__sub"'), h.indexOf('</p>', h.indexOf('class="hero__sub"')));
        expect(sub).toContain('<span translate="no">macOS</span>');
        const fans = h.slice(h.indexOf('id="faq-fans"'), h.indexOf('id="faq-update"'));
        for (const command of ['status', 'set', 'auto']) expect(fans).toContain(`<span translate="no">${command}</span>`);
        expect(fans).not.toContain('`');
      });
    });
  }
});


// ---- Scroll tour ---------------------------------------------------------------------------

const dictionaries = { en, vi } as Record<string, unknown>;
const phrase = (lang: string, key: string) =>
  key.split('.').reduce<unknown>((node, part) => (node as Record<string, unknown>)[part], dictionaries[lang]) as string;
const decode = (text: string) =>
  text.replace(/&#39;/g, "'").replace(/&quot;/g, '"').replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&amp;/g, '&');

/** The tour section's markup, and each step's <li> (from its opening tag to the next step). */
function tourMarkup(html: string) {
  const start = html.indexOf('<section class="tour"');
  expect(start, 'tour section').toBeGreaterThan(-1);
  const section = html.slice(start, html.indexOf('</section>', start));
  const list = section.slice(0, section.indexOf('class="tour__aside"'));
  const steps = new Map<string, string>();
  for (const part of list.split(/(?=<li\b[^>]*data-step=)/).slice(1)) {
    steps.set(attr(part.match(/^<li\b[^>]*>/)![0], 'data-step')!, part);
  }
  return { section, steps, stage: section.slice(section.indexOf('class="tour__aside"')) };
}

describe('scroll tour without JS (run `ATOBAR_OFFLINE=1 npm run build` first)', () => {
  for (const page of pages) {
    describe(page.file, () => {
      const lang = page.lang;
      const tour = () => tourMarkup(read(page.file));

      it('is the Features anchor and ships as the stacked list, not pinned', () => {
        const open = tour().section.match(/^<section\b[^>]*>/)![0];
        expect(attr(open, 'id')).toBe('features');
        expect(attr(open, 'class')).toBe('tour');
        expect(open).toContain('data-tour');
      });

      it('labels the readings as demo ones where every mode shows it and screen readers read it', () => {
        const { section } = tour();
        const head = section.slice(0, section.indexOf('data-tour-steps'));
        const open = tags(head, 'p').find((t) => t.includes('data-tour-demo'));
        expect(open, 'demo label in the heading').toBeDefined();
        expect(attr(open!, 'class')).toBe('tour__demo');
        expect(open).not.toMatch(/\s(hidden|aria-hidden|inert)(?=[\s>=])/);
        const label = head.slice(head.indexOf(open!), head.indexOf('</p>', head.indexOf(open!)));
        const text = decode(label.replace(/<[^>]*>/g, ''));
        expect(text).toContain(phrase(lang, 'tour.demo'));
        expect(text).toContain(phrase(lang, 'tour.demoNote'));
        // No stylesheet hides it, in any mode
        const css = readdirSync(resolve(dist, '_astro'))
          .filter((f) => f.endsWith('.css'))
          .map((f) => read(`_astro/${f}`))
          .join('\n');
        for (const rule of css.matchAll(/([^{}]*\.tour__demo[^{}]*)\{([^}]*)\}/g)) {
          const target = rule[1].split(',').filter((sel) => /\.tour__demo(?![\w-])(?![^,]*\s)/.test(sel.trim()));
          if (!target.length) continue;
          expect(rule[2], rule[1]).not.toMatch(/display:\s*none|visibility:\s*hidden|clip-path|clip:/);
        }
        // The pinned caption repeats it for sighted visitors only
        const caption = tags(tour().stage, 'p').find((t) => t.includes('tour-stage__caption'));
        expect(caption && attr(caption, 'aria-hidden')).toBe('true');
      });

      it('lists every step in order, none hidden', () => {
        const { steps } = tour();
        expect([...steps.keys()]).toEqual(TOUR_STEPS.map((s) => s.id));
        for (const [id, markup] of steps) {
          const open = markup.match(/^<li\b[^>]*>/)![0];
          expect(attr(open, 'id'), id).toBe(`tour-${id}`);
          expect(/\shidden(?=[\s>=])/.test(markup), id).toBe(false);
        }
      });

      it("gives every step its heading, text and facts", () => {
        const { steps } = tour();
        for (const step of TOUR_STEPS) {
          const markup = steps.get(step.id)!;
          // Names the page keeps untranslated (macOS, a link scheme) are wrapped in translate="no"
          const text = decode(markup.replace(/<span translate="no">([^<]*)<\/span>/g, '$1'));
          const h3 = markup.match(/<h3\b[^>]*>([^<]*)<\/h3>/)?.[1];
          expect(decode(h3 ?? ''), step.id).toBe(phrase(lang, step.titleKey));
          // A command in running text is written in backticks in the JSON; the page drops them
          expect(text, step.id).toContain(phrase(lang, step.bodyKey).replaceAll('`', ''));
          for (const key of step.factKeys) expect(text, key).toContain(phrase(lang, key));
        }
      });

      it("gives every step its own screenshots, with translated alt text and this language's files", () => {
        const { steps } = tour();
        for (const step of TOUR_STEPS) {
          const imgs = tags(steps.get(step.id)!, 'img');
          const shots = step.visuals.flatMap((v) => (v.ranges ? v.ranges.map((r) => r.shot) : [v.shot]));
          expect(shots[0] === step.shot || shots.includes(step.shot), step.id).toBe(true);
          for (const shot of shots) {
            const img = imgs.find((t) => decode(attr(t, 'alt') ?? '') === phrase(lang, `alt.${shot}`));
            expect(img, `${step.id}: ${shot}`).toBeDefined();
            expect(distFile(twoX(img!)).equals(shotFile(lang, 'light', shot)), shot).toBe(true);
            expect(attr(img!, 'loading'), shot).toBe('lazy');
          }
        }
      });

      it('offers the history ranges as radios that work without JS, 30 days chosen', () => {
        const markup = tour().steps.get('history')!;
        const radios = tags(markup, 'input').filter((t) => attr(t, 'type') === 'radio');
        expect(radios.map((t) => attr(t, 'value'))).toEqual(['1h', '24h', '7d', '30d']);
        expect(radios.filter((t) => /\schecked(?=[\s>=])/.test(t)).map((t) => attr(t, 'value'))).toEqual(['30d']);
      });

      it('marks fan control and battery control optional, linking to the README helper sections', () => {
        const { steps } = tour();
        const links: Record<string, [string, string]> = {
          sensors: ['https://github.com/loc-dp/atobar#fan-control-optional', 'tour.optionalLink'],
          battery: ['https://github.com/loc-dp/atobar#the-helper', 'tour.optionalLinkPartly'],
        };
        for (const [id, markup] of steps) {
          const badge = tags(markup, 'a').filter((t) => attr(t, 'class') === 'tour-badge');
          expect(badge.length, id).toBe(id in links ? 1 : 0);
          if (id in links) {
            expect(attr(badge[0], 'href'), id).toBe(links[id][0]);
            expect(decode(markup), id).toContain(phrase(lang, links[id][1]));
          }
        }
      });

      it('hides the pinned desktop from assistive tech and loads none of its images eagerly', () => {
        const { section, stage } = tour();
        expect(stage).toMatch(/<div class="ld tour-desk" aria-hidden="true">/);
        for (const img of tags(section, 'img')) {
          expect(attr(img, 'loading')).toBe('lazy');
          expect(attr(img, 'fetchpriority')).toBeUndefined();
        }
      });
    });
  }
});
