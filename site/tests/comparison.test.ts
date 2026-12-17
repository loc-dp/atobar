import { describe, expect, it } from 'vitest';
import comparison from '../src/data/comparison.json';
import en from '../src/i18n/en.json';
import vi from '../src/i18n/vi.json';

const MARKS = new Set(['yes', 'no']);

function has(dict: unknown, key: string): boolean {
  let node: unknown = dict;
  for (const part of key.split('.')) {
    if (node === null || typeof node !== 'object' || !(part in node)) return false;
    node = (node as Record<string, unknown>)[part];
  }
  return typeof node === 'string';
}

describe('comparison.json', () => {
  it('has an asOf that is a real YYYY-MM-DD date', () => {
    expect(comparison.asOf).toMatch(/^\d{4}-\d{2}-\d{2}$/);
    const d = new Date(`${comparison.asOf}T00:00:00Z`);
    expect(Number.isNaN(d.getTime())).toBe(false);
    expect(d.toISOString().slice(0, 10)).toBe(comparison.asOf);
  });

  it('compares AtoBar with Activity Monitor, Stats and iStat Menus, AtoBar first', () => {
    expect(comparison.columns).toEqual(['AtoBar', 'Activity Monitor', 'Stats', 'iStat Menus']);
  });

  it('has at most 7 rows, each with one cell per column', () => {
    expect(comparison.rows.length).toBeGreaterThan(0);
    expect(comparison.rows.length).toBeLessThanOrEqual(7);
    for (const row of comparison.rows) expect(row.cells).toHaveLength(comparison.columns.length);
  });

  it('has a source URL for every non-AtoBar cell', () => {
    for (const row of comparison.rows) {
      // sources[i] backs cells[i + 1]: the competitor's own page for that cell
      expect(row.sources, row.key).toHaveLength(comparison.columns.length - 1);
      for (const url of row.sources) expect(url, row.key).toMatch(/^https:\/\/[^\s]+$/);
    }
  });

  it('uses only known marks or translated notes in cells', () => {
    for (const row of comparison.rows) {
      expect(has(en, `compare.row.${row.key}.label`), row.key).toBe(true);
      expect(has(vi, `compare.row.${row.key}.label`), row.key).toBe(true);
      for (const cell of row.cells) {
        if (MARKS.has(cell)) continue;
        expect(has(en, `compare.cell.${cell}`), cell).toBe(true);
        expect(has(vi, `compare.cell.${cell}`), cell).toBe(true);
      }
    }
  });
});
