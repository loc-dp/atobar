import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { describe, expect, it } from 'vitest';
import comparison from '../src/data/comparison.json';
import performance from '../src/data/performance.json';
import { HOSTS } from '../src/data/hosts';
import en from '../src/i18n/en.json';
import vi from '../src/i18n/vi.json';

const dist = resolve(__dirname, '../dist');
const read = (rel: string) => readFileSync(resolve(dist, rel), 'utf8');

const tags = (html: string, name: string) => html.match(new RegExp(`<${name}\\b[^>]*>`, 'g')) ?? [];
const attr = (tag: string, name: string) => tag.match(new RegExp(`\\s${name}="([^"]*)"`))?.[1];
const has = (tag: string, name: string) => new RegExp(`\\s${name}(?=[\\s>=])`).test(tag);
/** Text with the tags removed (names in the copy are wrapped in translate="no" spans) and entities decoded. */
const plain = (html: string) =>
  html
    .replace(/<[^>]*>/g, '')
    .replace(/&#39;/g, "'")
    .replace(/&quot;/g, '"')
    .replace(/&lt;/g, '<')
    .replace(/&gt;/g, '>')
    .replace(/&amp;/g, '&');

/** One section's markup, from its opening tag to its closing </section>. */
function section(html: string, id: string): string {
  const open = html.search(new RegExp(`<section\\b[^>]*\\sid="${id}"`));
  expect(open, `#${id}`).toBeGreaterThan(-1);
  return html.slice(open, html.indexOf('</section>', open));
}

const pages = [
  { file: 'index.html', lang: 'en', dict: en },
  { file: 'vi/index.html', lang: 'vi', dict: vi },
];

/** The README's "Network and privacy" hosts, in its order (Apple's row is a service, not a host name). */
const README_HOSTS = ['api.open-meteo.com', 'geocoding-api.open-meteo.com', 'Apple', 'api.ipify.org', 'api.github.com', '1.1.1.1'];

const FAQ_IDS = [
  'faq-warning', 'faq-notarized', 'faq-safe', 'faq-macs', 'faq-performance',
  'faq-data', 'faq-fans', 'faq-charging', 'faq-update', 'faq-uninstall', 'faq-translate',
];

describe('remaining sections (run `ATOBAR_OFFLINE=1 npm run build` first)', () => {
  it('lists the README hosts in hosts.ts', () => {
    expect(HOSTS.map((h) => h.host)).toEqual(README_HOSTS);
  });

  it("matches the README's host table row for row", () => {
    const readme = readFileSync(resolve(__dirname, '../../README.md'), 'utf8');
    const section = readme.slice(readme.indexOf('## Network and privacy'), readme.indexOf('## Fan control'));
    const rows = section.split('\n').filter((l) => l.startsWith('| ') && !l.startsWith('| Host') && !l.startsWith('| ---'));
    const first = rows.map((l) => l.split('|')[1].trim());
    expect(first).toEqual([
      '`api.open-meteo.com`',
      '`geocoding-api.open-meteo.com`',
      'Apple (geocoding)',
      '`api.ipify.org`',
      '`api.github.com`',
      'Ping host (default `1.1.1.1`)',
    ]);
    expect(rows).toHaveLength(HOSTS.length);
    // English "when" and "what is sent" match the README word for word
    HOSTS.forEach((h, i) => {
      const [, , when, sent] = rows[i].split('|').map((c) => c.trim());
      const get = (key: string) => key.split('.').reduce<any>((n, k) => n[k], en) as string;
      expect(get(h.whenKey).replace(/[“”]/g, '"'), h.id).toBe(when);
      if (h.id !== 'ping') expect(get(h.sentKey), h.id).toBe(sent);
    });
  });

  for (const page of pages) {
    describe(page.file, () => {
      const html = () => read(page.file);

      it('renders every section once, in order, with the footer after main', () => {
        const h = html();
        const ids = ['features', 'customize', 'privacy', 'compare', 'install', 'first-launch', 'open-source', 'faq'];
        const at = ids.map((id) => {
          expect(h.match(new RegExp(`\\sid="${id}"`, 'g')), id).toHaveLength(1);
          return h.indexOf(`id="${id}"`);
        });
        expect([...at].sort((a, b) => a - b)).toEqual(at);
        expect(tags(h, 'footer')).toHaveLength(1);
        expect(h.indexOf('<footer')).toBeGreaterThan(h.indexOf('</main>'));
      });

      it('ships the FAQ as eleven native <details>, all closed, each with a summary', () => {
        const faq = section(html(), 'faq');
        const details = tags(faq, 'details');
        expect(details.map((t) => attr(t, 'id'))).toEqual(FAQ_IDS);
        for (const d of details) expect(has(d, 'open'), attr(d, 'id')).toBe(false);
        expect(tags(faq, 'summary')).toHaveLength(FAQ_IDS.length);
      });

      it('lists exactly the five README hosts in the privacy card', () => {
        const rows = tags(section(html(), 'privacy'), 'li').filter((t) => attr(t, 'class') === 'pv-row');
        expect(rows.map((t) => attr(t, 'data-host'))).toEqual(README_HOSTS);
      });

      it('renders one comparison row per data row, with the AtoBar column first', () => {
        const cmp = section(html(), 'compare');
        const rows = tags(cmp, 'tr').filter((t) => attr(t, 'class') === 'cmp-row');
        expect(rows.map((t) => attr(t, 'data-row'))).toEqual(comparison.rows.map((r) => r.key));
        expect(rows.length).toBeLessThanOrEqual(7);
        const cols = tags(cmp, 'th').filter((t) => /\bcmp-col\b/.test(attr(t, 'class') ?? ''));
        expect(cols.map((t) => /\bis-us\b/.test(attr(t, 'class')!))).toEqual([true, false, false, false]);
        expect(cmp).toContain(`datetime="${comparison.asOf}"`);
        // "Checked 11 Dec 2026": a real space between the label and the date
        expect(cmp).toMatch(new RegExp(`${page.dict.compare.asOf} <time\\b`));
        for (const row of comparison.rows) for (const url of row.sources) expect(cmp).toContain(`href="${url}"`);
      });

      it('shows no version, size, date, checksum or download count without a release', () => {
        const h = html();
        expect(h).not.toMatch(/data-release-(facts|sha)|foot__version/);
        expect(h).not.toMatch(/undefined|NaN|\bvnull\b/);
        const facts = tags(section(h, 'open-source'), 'div').filter((t) => attr(t, 'class') === 'oss-fact');
        expect(facts.map((t) => attr(t, 'data-fact'))).toEqual(['languages', 'license']);
        expect(section(h, 'install')).not.toMatch(/\b[0-9a-f]{64}\b/);
      });

      it('points the install download at the Releases page and offers no checksum link offline', () => {
        const install = section(html(), 'install');
        const links = tags(install, 'a').map((t) => attr(t, 'href'));
        expect(links).toContain('https://github.com/loc-dp/atobar/releases');
        expect(links.some((l) => l?.endsWith('SHA256SUMS.txt'))).toBe(false);
      });

      it('renders copy buttons hidden until the script finds a clipboard, each with its own name', () => {
        const buttons = tags(html(), 'button').filter((t) => has(t, 'data-copy'));
        expect(buttons.map((b) => attr(b, 'data-copy'))).toEqual([
          'shasum -a 256 -c SHA256SUMS.txt',
          'xattr -dr com.apple.quarantine /Applications/AtoBar.app',
          'sudo ./Scripts/install-fan-helper.sh --uninstall',
          '~/Library/Application Support/AtoBar',
          'defaults delete app.atolab.bar',
        ]);
        for (const b of buttons) expect(has(b, 'hidden'), attr(b, 'data-copy')).toBe(true);
        const names = buttons.map((b) => attr(b, 'aria-label'));
        expect(new Set(names).size).toBe(buttons.length);
        expect(names).toEqual(['checksum', 'xattr', 'helper', 'folder', 'defaults'].map((k) => (page.dict.copy as Record<string, string>)[k]));
      });

      it('puts each uninstall command right after the sentence that introduces it', () => {
        const item = section(html(), 'faq');
        const q9 = plain(item.slice(item.indexOf('id="faq-uninstall"'), item.indexOf('id="faq-translate"')));
        const order = [page.dict.faq.q9.helper, page.dict.faq.q9.a, '~/Library/Application Support/AtoBar', page.dict.faq.q9.folderNote, page.dict.faq.q9.defaults, 'defaults delete app.atolab.bar']
          .map((s) => q9.indexOf(s));
        expect(order.every((i) => i > -1), String(order)).toBe(true);
        expect([...order].sort((a, b) => a - b)).toEqual(order);
      });

      it('states the host count from hosts.ts in the FAQ', () => {
        const faq = plain(section(html(), 'faq'));
        expect(faq).toContain(page.dict.faq.q6.a.replace('{n}', String(HOSTS.length)));
      });

      it('reports only the idle CPU figure when the open popover was not measured', () => {
        const faq = plain(section(html(), 'faq'));
        if (performance && performance.openPopoverCpuPercent === null) {
          const idleLead = page.dict.faq.q5.aIdle.split('{')[0];
          expect(faq).toContain(idleLead);
          expect(faq).not.toContain(page.dict.faq.q5.a.split('{idle}')[1].split('{open}')[0]);
        }
      });

      it('makes the customise strip a tab stop only from script (when it scrolls), never in markup', () => {
        const bar = tags(section(html(), 'customize'), 'div').find((t) => has(t, 'data-cz-bar'));
        expect(bar).toBeDefined();
        expect(has(bar!, 'tabindex')).toBe(false);
      });

      it('works without JS: the customise and first launch switchers are native radios, one checked each', () => {
        const h = html();
        for (const name of [`cz-style-${page.lang}`, `cz-colour-${page.lang}`, `cz-pane-${page.lang}`, `fl-version-${page.lang}`]) {
          const radios = tags(h, 'input').filter((t) => attr(t, 'name') === name);
          expect(radios.length, name).toBeGreaterThan(1);
          expect(radios.filter((t) => has(t, 'checked')), name).toHaveLength(1);
        }
      });

      it('switches the Settings pane from a labelled segmented control, with sidebar hit areas that point at the same radios', () => {
        const cz = section(html(), 'customize');
        const radios = tags(cz, 'input').filter((t) => attr(t, 'name') === `cz-pane-${page.lang}`);
        const ids = radios.map((t) => attr(t, 'id'));
        expect(ids.every(Boolean)).toBe(true);
        // The segmented control names each pane in visible text (it is what touch screens use)
        const panes = cz.slice(cz.search(/<fieldset\b[^>]*class="[^"]*\bcz-panes\b/));
        const seg = plain(panes.slice(0, panes.indexOf('</fieldset>')));
        for (const pane of ['menubar', 'appearance'] as const) {
          expect(seg).toContain(page.dict.customize.pane[pane]);
        }
        // Each sidebar hit area is a label for one of those radios, placed in 1x window pixels
        const hits = tags(cz, 'label').filter((t) => /\bcz-tab\b/.test(attr(t, 'class') ?? ''));
        expect(hits.map((t) => attr(t, 'for'))).toEqual(ids);
        for (const hit of hits) expect(attr(hit, 'style')).toMatch(/^--top: \d+$/);
        // Pointer-neutral wording: the hint is read on touch screens too
        expect(page.dict.customize.paneHint).not.toMatch(/\bclick\b/i);
      });

      it('labels the demo readings in the customise section and the open source band', () => {
        for (const id of ['customize', 'open-source']) {
          expect(section(html(), id), id).toContain(page.dict.tour.demo);
        }
      });

      it('offers the Vietnamese suggestion only on the English page, hidden by default', () => {
        const bars = tags(html(), 'div').filter((t) => has(t, 'data-lang-suggest'));
        if (page.lang === 'en') {
          expect(bars).toHaveLength(1);
          expect(has(bars[0], 'hidden')).toBe(true);
          expect(attr(bars[0], 'lang')).toBe('vi');
        } else {
          expect(bars).toHaveLength(0);
        }
      });

      it('links to AtoDeck in the Ato Lab footer column', () => {
        const footer = html().slice(html().indexOf('<footer'));
        const link = tags(footer, 'a').find((t) => attr(t, 'href') === 'https://atodeck.com');
        expect(link).toBeDefined();
        expect(attr(link!, 'rel')).toContain('noopener');
      });
    });
  }
});
