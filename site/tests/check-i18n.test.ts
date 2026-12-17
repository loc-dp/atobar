import { spawnSync } from 'node:child_process';
import { mkdtempSync, writeFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { afterEach, describe, expect, it } from 'vitest';

const script = resolve(__dirname, '../scripts/check-i18n.mjs');
const dirs: string[] = [];

function run(en: unknown, vi: unknown) {
  const dir = mkdtempSync(join(tmpdir(), 'check-i18n-'));
  dirs.push(dir);
  const enPath = join(dir, 'en.json');
  const viPath = join(dir, 'vi.json');
  writeFileSync(enPath, JSON.stringify(en));
  writeFileSync(viPath, JSON.stringify(vi));
  return spawnSync('node', [script, enPath, viPath], { encoding: 'utf8' });
}

afterEach(() => {
  while (dirs.length) rmSync(dirs.pop()!, { recursive: true, force: true });
});

describe('check-i18n', () => {
  it('exits 0 when both files have the same keys', () => {
    const result = run(
      { a: 'One', nested: { b: 'Two' } },
      { a: 'Một', nested: { b: 'Hai' } },
    );
    expect(result.status).toBe(0);
  });

  it('exits 1 and names a key missing from vi.json', () => {
    const result = run({ a: 'One', nested: { b: 'Two' } }, { a: 'Một', nested: {} });
    expect(result.status).toBe(1);
    expect(result.stderr).toContain('nested.b');
  });

  it('exits 1 and names an extra key in vi.json', () => {
    const result = run({ a: 'One' }, { a: 'Một', extra: { deep: 'Thừa' } });
    expect(result.status).toBe(1);
    expect(result.stderr).toContain('extra.deep');
  });

  it('exits 1 and names a key with an empty value', () => {
    const result = run({ a: 'One', b: 'Two' }, { a: 'Một', b: '' });
    expect(result.status).toBe(1);
    expect(result.stderr).toMatch(/: b$/m);
  });

  it('exits 1 for an empty value in en.json too', () => {
    const result = run({ a: '', b: 'Two' }, { a: 'Một', b: 'Hai' });
    expect(result.status).toBe(1);
    expect(result.stderr).toMatch(/: a$/m);
  });

  it.each([
    ['an array', ['x', 'y']],
    ['null', null],
    ['a number', 3],
    ['a boolean', true],
  ])('exits 1 and names a key whose value is %s', (_label, bad) => {
    const result = run({ ok: 'One', list: { q1: 'Two' } }, { ok: 'Một', list: bad });
    expect(result.status).toBe(1);
    expect(result.stderr).toMatch(/non-string value in vi\.json: list$/m);
  });

  it('names a non-string leaf in en.json too', () => {
    const result = run({ ok: 'One', faq: ['a'] }, { ok: 'Một', faq: ['b'] });
    expect(result.status).toBe(1);
    expect(result.stderr).toMatch(/non-string value in en\.json: faq$/m);
  });
});
