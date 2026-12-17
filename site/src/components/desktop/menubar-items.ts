import type { Locale } from '../../i18n';
import type { ShotName } from '../../lib/shots';

export type MenubarItemId =
  | 'cpu'
  | 'gpu'
  | 'memory'
  | 'disks'
  | 'network'
  | 'sensors'
  | 'power'
  | 'weather'
  | 'time';

export interface MenubarItem {
  id: MenubarItemId;
  shot: ShotName;
  /** The value the item's demo popover shows, so the bar and the open popover agree. */
  center: number;
  /** How far the live walk may stray from `center`; 0 keeps the value still. */
  spread: number;
  /** Formats a value as the app's menu bar does (the strip renders identically in en and vi). */
  format: (v: number, locale: Locale) => string;
  /** A second walked value drawn under the first (network upload). */
  secondary?: { center: number; spread: number };
}

const percent = (v: number) => `${Math.round(v)}%`;
const celsius = (v: number) => `${Math.round(v)}°C`;

/** The app's compact rate format: decimal units, one decimal place for MB, none for KB. */
export function formatRate(bytesPerSecond: number): string {
  if (bytesPerSecond >= 1e6) return `${(bytesPerSecond / 1e6).toFixed(1)}MB`;
  return `${Math.round(bytesPerSecond / 1e3)}KB`;
}

/**
 * The demo clock: a fixed time, formatted per language with a 24-hour cycle so it matches the
 * screenshots (Rulings R18, R20). `v` is minutes after midnight on the demo day, 2026-12-10.
 */
export function formatClock(minutes: number, locale: Locale): string {
  const date = new Date(Date.UTC(2026, 11, 10, 0, Math.round(minutes)));
  return new Intl.DateTimeFormat(locale === 'vi' ? 'vi-VN' : 'en-GB', {
    hour: '2-digit',
    minute: '2-digit',
    hourCycle: 'h23',
    timeZone: 'UTC',
  }).format(date);
}

/**
 * Centres come from the AtoDemo fixture that renders every screenshot
 * (Sources/AtoDemo/DemoTelemetry.swift, DemoServices.swift, DemoClock.swift) and were checked
 * against the popover and menubar-all WebP files in src/assets/shots/.
 */
/** The item whose popover is open when the page loads (the hero's first paint). */
export const DEFAULT_ITEM: MenubarItemId = 'cpu';

export const MENUBAR_ITEMS: ReadonlyArray<MenubarItem> = [
  // DemoTelemetry.cpu(): totalPercent = 23 (popover header "23 %").
  { id: 'cpu', shot: 'popover-cpu', center: 23, spread: 6, format: percent },
  // DemoTelemetry.gpu(): utilizationPercent = 18.
  { id: 'gpu', shot: 'popover-gpu', center: 18, spread: 5, format: percent },
  // DemoTelemetry.memory(): pressurePercent = 34 (the popover header and the bar show pressure).
  { id: 'memory', shot: 'popover-memory', center: 34, spread: 1.5, format: percent },
  // DemoTelemetry.disk(): freeBytes = 48 % of 1 TB, so 52 % used. Capacity does not tick.
  { id: 'disks', shot: 'popover-disks', center: 52, spread: 0, format: percent },
  // DemoTelemetry.network(): downloadBytesPerSec = 2.4e6, uploadBytesPerSec = 180e3.
  {
    id: 'network',
    shot: 'popover-network',
    center: 2.4e6,
    spread: 0.6e6,
    format: formatRate,
    secondary: { center: 180e3, spread: 40e3 },
  },
  // DemoTelemetry.sensors(): "CPU Performance Cores" = 58 °C (the popover gauge reads 58 °C).
  { id: 'sensors', shot: 'popover-sensors', center: 58, spread: 2, format: celsius },
  // The battery control demo (DemoBatteryScene.holding): 85% held at its 85% limit, which the site's shots use. Charge
  // does not move second to second.
  { id: 'power', shot: 'popover-power', center: 85, spread: 0, format: percent },
  // DemoServices.hanoi(): temperatureCelsius = 24.
  { id: 'weather', shot: 'popover-weather', center: 24, spread: 0, format: celsius },
  // DemoClock.now: 2026-12-10 09:41 = 581 minutes after midnight; the demo clock stands still.
  { id: 'time', shot: 'popover-time', center: 9 * 60 + 41, spread: 0, format: formatClock },
];

/**
 * Per-core totals (user + system) from DemoTelemetry.cpu(): six efficiency cores, then six
 * performance cores. Their mean is 23 %, the CPU centre; the bar graph scales them with the walk.
 */
export const CPU_CORES: readonly number[] = [26, 22, 19, 16, 14, 13, 41, 33, 28, 24, 22, 18];

/** The GPU item's sparkline: how many points it shows and the walk that fills it. */
export const GPU_SPARK = { points: 24, width: 26, height: 14, max: 60, seed: 202 } as const;

/** Seed of each item's walk (the secondary walk uses seed + 100). */
export const seedFor = (index: number) => 101 + index;
