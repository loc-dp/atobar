import { describe, expect, it } from 'vitest';
import { MENUBAR_ITEMS } from '../src/components/desktop/menubar-items';
import { shotNames } from '../src/lib/shots';

// What src/assets/shots/<lang>/<scheme>/menubar-all.webp shows, left to right (same in en and vi).
const STRIP = {
  cpu: '23%',
  gpu: '18%',
  memory: '34%',
  disks: '52%',
  network: '2.4MB',
  sensors: '58°C',
  power: '85%',
  weather: '24°C',
  time: '09:41',
} as const;

describe('MENUBAR_ITEMS', () => {
  it('lists the nine modules in menu bar order', () => {
    expect(MENUBAR_ITEMS.map((i) => i.id)).toEqual(Object.keys(STRIP));
  });

  it('opens each module’s own popover shot', () => {
    for (const item of MENUBAR_ITEMS) {
      expect(shotNames).toContain(item.shot);
      expect(item.shot).toBe(`popover-${item.id}`);
    }
  });

  for (const locale of ['en', 'vi'] as const) {
    it(`formats each centre as the rendered strip shows it (${locale})`, () => {
      for (const item of MENUBAR_ITEMS) {
        expect(item.format(item.center, locale)).toBe(STRIP[item.id]);
      }
    });
  }

  it('keeps the walk small relative to the centre and never negative', () => {
    for (const item of MENUBAR_ITEMS) {
      expect(item.spread).toBeGreaterThanOrEqual(0);
      expect(item.spread).toBeLessThanOrEqual(Math.abs(item.center) * 0.3);
      expect(item.center - item.spread).toBeGreaterThanOrEqual(0);
    }
  });

  it('formats the upload line of the network item as the strip shows it', () => {
    const net = MENUBAR_ITEMS.find((i) => i.id === 'network');
    expect(net?.secondary && net.format(net.secondary.center, 'en')).toBe('180KB');
  });
});
