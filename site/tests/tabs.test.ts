import { describe, expect, it } from 'vitest';
import { nextIndex } from '../src/components/desktop/tabs';

describe('nextIndex', () => {
  it('moves right and wraps from the last item to the first', () => {
    expect(nextIndex(0, 'ArrowRight', 9)).toBe(1);
    expect(nextIndex(8, 'ArrowRight', 9)).toBe(0);
  });

  it('moves left and wraps from the first item to the last', () => {
    expect(nextIndex(3, 'ArrowLeft', 9)).toBe(2);
    expect(nextIndex(0, 'ArrowLeft', 9)).toBe(8);
  });

  it('jumps to the ends with Home and End', () => {
    expect(nextIndex(5, 'Home', 9)).toBe(0);
    expect(nextIndex(2, 'End', 9)).toBe(8);
  });

  it('works with a single item', () => {
    for (const key of ['ArrowLeft', 'ArrowRight', 'Home', 'End'] as const) {
      expect(nextIndex(0, key, 1)).toBe(0);
    }
  });
});
