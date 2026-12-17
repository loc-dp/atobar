import type { MenubarItemId } from '../components/desktop/menubar-items';
import type { ShotName } from '../lib/shots';

/**
 * The scroll tour ("one menu bar, every detail"): nine steps, each a heading, a short text, a
 * few facts and the real screenshots it shows. The server renders them as a stacked list; at
 * 900px and wider, with JS and without reduced motion, tour.ts pins a desktop beside the steps
 * and shows each step's scene on it as the step crosses the middle of the viewport.
 *
 * Scene geometry is in CSS pixels of a fixed virtual desktop (STAGE), which tour.ts scales to
 * fit. Points on a screenshot (chips) are in the @2x pixels of that screenshot, the same units
 * as src/assets/shots/manifest.json, so they can be read straight off the image file. The
 * layouts are identical in English and Vietnamese, so one set of points serves both.
 */

export { STAGE } from '../components/desktop/stage';

/** One annotation: a short chip with a leader line to a point on a screenshot. */
export interface TourChip {
  /** i18n key of the chip text (four words or fewer; the step copy says the same). */
  key: string;
  /** The point, in @2x pixels of the visual's screenshot. */
  x: number;
  y: number;
  /** Which side of the point the chip sits on. */
  side: 'left' | 'right' | 'top';
}

export interface TourVisual {
  shot: ShotName;
  /**
   * popover: a popover frame whose content can scroll (header and footer stay put, as in the
   * app), dropped under a menu bar item. float: a panel or window placed on the wallpaper.
   */
  kind: 'popover' | 'float';
  /** popover: the menu bar item it opens from (highlighted while the scene shows). */
  anchor?: MenubarItemId;
  /**
   * popover: how far to scroll the content, in CSS pixels, to bring the step's card into view.
   * Clamped to what the frame can scroll, so a large value means "to the end".
   */
  focus?: number;
  /** popover: alternatives of the same surface, switched by the step's range control. */
  ranges?: ReadonlyArray<{ id: string; shot: ShotName }>;
  /**
   * Placement on the stage, in virtual pixels. Popovers without `left` follow their anchor.
   * Leave `width` out to draw a float at its 1x size (sharp); a narrower width scales it down.
   */
  stage?: { left?: number; top?: number; width?: number; z?: number };
  /**
   * float: 1x pixels of the screenshot's left side that hang past the desktop's (or the list
   * tile's) left edge, for a window wider than the desktop: it stays at 1x and the edge cuts it.
   */
  crop?: number;
  /** Direction a float slides in from when its scene appears. */
  enter?: 'up' | 'left';
  chip?: TourChip;
}

export interface TourStep {
  id: string;
  /** The step's main screenshot (its first visual). */
  shot: ShotName;
  titleKey: string;
  bodyKey: string;
  /** Short facts listed under the text. */
  factKeys: readonly string[];
  /**
   * Marks a feature that needs extra setup with the optional bundled helper: true when it needs it
   * (fan control), 'partly' when only some of it does (battery control).
   */
  optional?: true | 'partly';
  visuals: readonly TourVisual[];
}

const keys = (id: string) => ({
  titleKey: `tour.${id}.title`,
  bodyKey: `tour.${id}.body`,
  factKeys: [`tour.${id}.fact1`, `tour.${id}.fact2`, `tour.${id}.fact3`],
});

/** The history step's range switcher: the 30-day render is the default. */
export const HISTORY_RANGES = [
  { id: '1h', shot: 'history-cpu-1h' },
  { id: '24h', shot: 'history-cpu-24h' },
  { id: '7d', shot: 'history-cpu-7d' },
  { id: '30d', shot: 'history-cpu-30d' },
] as const satisfies ReadonlyArray<{ id: string; shot: ShotName }>;
export const DEFAULT_RANGE = '30d';

export const TOUR_STEPS: ReadonlyArray<TourStep> = [
  {
    id: 'processes',
    shot: 'popover-cpu-processes',
    ...keys('processes'),
    visuals: [
      {
        shot: 'popover-cpu-processes',
        kind: 'popover',
        anchor: 'cpu',
        focus: 999,
        // The end of the first row of "Top processes"
        chip: { key: 'tour.processes.chip', x: 634, y: 973, side: 'right' },
      },
    ],
  },
  {
    id: 'ports',
    shot: 'popover-network-ports',
    ...keys('ports'),
    visuals: [
      {
        shot: 'popover-network-ports',
        kind: 'popover',
        anchor: 'network',
        focus: 70,
        // The project name under the :3000 row
        chip: { key: 'tour.ports.chip', x: 34, y: 713, side: 'left' },
      },
    ],
  },
  {
    id: 'history',
    shot: 'history-cpu-30d',
    ...keys('history'),
    visuals: [
      {
        shot: 'history-cpu-30d',
        kind: 'popover',
        anchor: 'cpu',
        ranges: HISTORY_RANGES,
        // The end of the range switcher
        chip: { key: 'tour.history.chip', x: 634, y: 564, side: 'right' },
      },
    ],
  },
  {
    id: 'sensors',
    shot: 'popover-sensors-fans',
    ...keys('sensors'),
    optional: true,
    visuals: [
      {
        shot: 'popover-sensors-fans',
        kind: 'popover',
        anchor: 'sensors',
        // The fan presets
        chip: { key: 'tour.sensors.chip', x: 30, y: 428, side: 'left' },
      },
      // At its 1x size (432 x 310), over the popover's lower left corner
      { shot: 'fan-curve-editor', kind: 'float', stage: { left: 12, top: 298, z: 2 }, enter: 'up' },
    ],
  },
  {
    id: 'power',
    shot: 'popover-power-devices',
    ...keys('power'),
    visuals: [
      {
        // The popover scrolled to its last cards: the Charging card, which the next step is about, takes the first screen
        shot: 'popover-power-devices',
        kind: 'popover',
        anchor: 'power',
        focus: 999,
        // "Devices": Bluetooth accessory batteries
        chip: { key: 'tour.power.chip', x: 30, y: 1180, side: 'left' },
      },
    ],
  },
  {
    id: 'battery',
    shot: 'popover-power-24h',
    ...keys('battery'),
    optional: 'partly',
    visuals: [
      {
        // The Charging card and, in the chart below it, the dashed line of the limit over the day
        shot: 'popover-power-24h',
        kind: 'popover',
        anchor: 'power',
        focus: 999,
        // The left edge of the "Limit" row, above the card's slider
        chip: { key: 'tour.battery.chip', x: 30, y: 476, side: 'left' },
      },
      // The Battery pane, scaled down, over the popover's lower left corner
      { shot: 'settings-battery', kind: 'float', stage: { left: 8, top: 318, width: 380, z: 2 }, enter: 'up' },
    ],
  },
  {
    id: 'time',
    shot: 'popover-time',
    ...keys('time'),
    visuals: [
      {
        shot: 'popover-time',
        kind: 'popover',
        anchor: 'time',
        stage: { z: 2 },
        // The month header of the calendar
        chip: { key: 'tour.time.chip', x: 60, y: 154, side: 'left' },
      },
      { shot: 'popover-weather', kind: 'popover', anchor: 'weather', stage: { left: 20, top: 122, z: 1 } },
    ],
  },
  {
    id: 'hud',
    shot: 'hud-grid',
    ...keys('hud'),
    visuals: [
      {
        shot: 'hud-grid',
        kind: 'float',
        stage: { left: 40, top: 170, width: 617, z: 2 },
        enter: 'up',
        // The top edge of the strip, over its first reading
        chip: { key: 'tour.hud.chip', x: 150, y: 18, side: 'top' },
      },
      { shot: 'hud-list', kind: 'float', stage: { left: 420, top: 330, width: 247 }, enter: 'up' },
    ],
  },
  {
    id: 'rules',
    shot: 'settings-alerts',
    ...keys('rules'),
    visuals: [
      {
        shot: 'settings-alerts',
        kind: 'float',
        // 820px wide at 1x, wider than the 720px desktop: the sidebar's labels hang past the left
        // edge and the rules, the part this step is about, stay whole
        crop: 150,
        stage: { top: 56 },
        enter: 'left',
        // Just after "Then" in the second rule; the chip sits in the row's empty middle
        chip: { key: 'tour.rules.chip', x: 540, y: 1042, side: 'right' },
      },
    ],
  },
];
