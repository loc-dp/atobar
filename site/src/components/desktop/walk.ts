/**
 * A smoothed, seeded random walk for the demo menu bar. Each step eases towards a fresh random
 * target inside [center − spread, center + spread]; a convex mix of in-range values never leaves
 * the range, so no clamping is needed. Deterministic for a seed (mulberry32).
 */
export interface WalkOptions {
  center: number;
  spread: number;
  seed: number;
  /** 0 = never moves from the start, 1 = jumps straight to each target. Default 0.35. */
  smoothing?: number;
}

function mulberry32(seed: number): () => number {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = a;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

export function createWalk({ center, spread, seed, smoothing = 0.35 }: WalkOptions): () => number {
  const random = mulberry32(seed);
  const k = Math.min(1, Math.max(0, smoothing));
  const low = center - spread;
  const high = center + spread;
  let value = center;
  return () => {
    const target = center + (random() * 2 - 1) * spread;
    value += (target - value) * k;
    // Guards only against floating-point drift at the edges.
    value = Math.min(high, Math.max(low, value));
    return value;
  };
}

/** The first `count` values of a walk, used to seed a sparkline identically on server and client. */
export function walkHistory(opts: WalkOptions, count: number): { values: number[]; next: () => number } {
  const next = createWalk(opts);
  return { values: Array.from({ length: count }, () => next()), next };
}

/**
 * SVG path data for a sparkline: the line and the closed area under it, in a `width`×`height`
 * box where `max` maps to the top edge. Values are clamped to [0, max].
 */
export function sparkline(values: readonly number[], width: number, height: number, max: number) {
  const step = values.length > 1 ? width / (values.length - 1) : 0;
  const points = values.map((v, i) => {
    const y = height - (Math.min(max, Math.max(0, v)) / max) * height;
    return `${(i * step).toFixed(2)},${y.toFixed(2)}`;
  });
  const line = `M${points.join('L')}`;
  return { line, area: `${line}L${width},${height}L0,${height}Z` };
}
