import { describe, expect, it } from 'vitest';
import { createWalk, sparkline, walkHistory } from '../src/components/desktop/walk';

const take = (next: () => number, n: number) => Array.from({ length: n }, () => next());

describe('createWalk', () => {
  it('stays within center ± spread over 10 000 steps for five seeds', () => {
    for (const seed of [1, 2, 42, 1234, 987654]) {
      const center = 23;
      const spread = 6;
      const values = take(createWalk({ center, spread, seed }), 10_000);
      expect(Math.min(...values)).toBeGreaterThanOrEqual(center - spread);
      expect(Math.max(...values)).toBeLessThanOrEqual(center + spread);
    }
  });

  it('stays in range with any smoothing, including the extremes', () => {
    for (const smoothing of [0, 0.01, 0.5, 1]) {
      const values = take(createWalk({ center: 2.4e6, spread: 0.6e6, seed: 7, smoothing }), 2_000);
      expect(Math.min(...values)).toBeGreaterThanOrEqual(1.8e6);
      expect(Math.max(...values)).toBeLessThanOrEqual(3.0e6);
    }
  });

  it('gives identical first 100 values for the same seed', () => {
    const a = take(createWalk({ center: 50, spread: 10, seed: 99 }), 100);
    const b = take(createWalk({ center: 50, spread: 10, seed: 99 }), 100);
    expect(a).toEqual(b);
  });

  it('gives different values for different seeds', () => {
    const a = take(createWalk({ center: 50, spread: 10, seed: 1 }), 100);
    const b = take(createWalk({ center: 50, spread: 10, seed: 2 }), 100);
    expect(a).not.toEqual(b);
  });

  it('actually moves when spread > 0 and stays put when spread is 0', () => {
    const moving = take(createWalk({ center: 50, spread: 10, seed: 3 }), 100);
    expect(new Set(moving.map((v) => v.toFixed(3))).size).toBeGreaterThan(20);
    const still = take(createWalk({ center: 80, spread: 0, seed: 3 }), 100);
    expect(new Set(still)).toEqual(new Set([80]));
  });
});

describe('sparkline', () => {
  it('maps values into the box, max at the top and 0 at the bottom', () => {
    const { line, area } = sparkline([0, 50, 100, 150], 30, 10, 100);
    expect(line).toBe('M0.00,10.00L10.00,5.00L20.00,0.00L30.00,0.00');
    expect(area).toBe(`${line}L30,10L0,10Z`);
  });

  it('seeds the same history and continuation from walkHistory as from a fresh walk', () => {
    const opts = { center: 18, spread: 5, seed: 5 };
    const fresh = take(createWalk(opts), 30);
    const { values, next } = walkHistory(opts, 24);
    expect([...values, ...take(next, 6)]).toEqual(fresh);
  });
});
