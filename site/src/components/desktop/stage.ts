/**
 * The virtual desktop the tour's pinned scenes are laid out on, in CSS pixels. tour.ts scales it
 * to fit; Tour.astro hands these to tour.css as custom properties. Kept apart from data/tour.ts
 * so the browser bundle does not carry the step data.
 */
export const STAGE = {
  width: 720,
  height: 620,
  /** Popover top: 6px under the 24px menu bar, as in the hero. */
  popTop: 30,
  /** Popover width (the screenshots' 1x width). */
  popWidth: 340,
  /** Popover height, on the stage and in the list alike; taller screenshots scroll inside it. */
  frame: 566,
  /** Popover tab row and footer heights, which stay put while the cards scroll (1x px). */
  head: 50,
  foot: 38,
} as const;
