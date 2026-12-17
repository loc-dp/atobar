import type { ImageMetadata } from 'astro';
import type { Locale } from '../i18n';
import manifest from '../assets/shots/manifest.json';

/**
 * Names of the rendered screenshots. Keep in step with src/assets/shots/manifest.json
 * (tests/shots.test.ts fails on drift). JSON imports widen names to `string`, so the union
 * has to be written out here.
 */
export const shotNames = [
  'menubar-all',
  'menubar-compact',
  'menubar-variants',
  'menubar-themes',
  'popover-cpu',
  'popover-gpu',
  'popover-memory',
  'popover-disks',
  'popover-network',
  'popover-sensors',
  'popover-power',
  'popover-time',
  'popover-weather',
  'popover-cpu-processes',
  'popover-network-ports',
  'popover-sensors-fans',
  'popover-power-devices',
  'history-cpu-1h',
  'history-cpu-24h',
  'history-cpu-7d',
  'history-cpu-30d',
  'popover-power-24h',
  'hud-grid',
  'hud-list',
  'fan-curve-editor',
  'settings-general',
  'settings-menubar',
  'settings-appearance',
  'settings-sensors',
  'settings-battery',
  'settings-alerts',
  'settings-about',
  'setup-0',
  'setup-1',
  'setup-2',
  'setup-3',
] as const;

export type ShotName = (typeof shotNames)[number];
export type ShotKind = 'menubar' | 'popover' | 'window' | 'panel';
export type Scheme = 'light' | 'dark';

/** One scheme's render: the half-size lossless copy for 1x screens and the @2x original. */
export interface ShotFiles {
  x1: ImageMetadata;
  x2: ImageMetadata;
}

export interface ShotSources {
  light: ShotFiles;
  dark: ShotFiles;
  /** 1x CSS pixels: the manifest stores @2x pixels, so this is half of the file's size. */
  width: number;
  height: number;
}

// Both densities come from Scripts/render-shots.sh: <name>.webp (@2x) and <name>@1x.webp.
const images = import.meta.glob<ImageMetadata>('../assets/shots/*/*/*.webp', {
  eager: true,
  import: 'default',
});

const entries = new Map(manifest.shots.map((s) => [s.name, s]));

function entry(name: ShotName) {
  const found = entries.get(name);
  if (!found) throw new Error(`Unknown shot "${name}"`);
  return found;
}

function image(locale: Locale, scheme: Scheme, file: string): ImageMetadata {
  const found = images[`../assets/shots/${locale}/${scheme}/${file}`];
  if (!found) throw new Error(`Missing screenshot ${locale}/${scheme}/${file}`);
  return found;
}

function files(locale: Locale, scheme: Scheme, name: ShotName): ShotFiles {
  return { x1: image(locale, scheme, `${name}@1x.webp`), x2: image(locale, scheme, `${name}.webp`) };
}

export function shotKind(name: ShotName): ShotKind {
  return entry(name).kind as ShotKind;
}

export function shotSources(name: ShotName, locale: Locale): ShotSources {
  const { width, height } = entry(name);
  return {
    light: files(locale, 'light', name),
    dark: files(locale, 'dark', name),
    width: width / 2,
    height: height / 2,
  };
}
