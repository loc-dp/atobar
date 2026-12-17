// Fails when vi.json misses or adds keys relative to en.json, or any value is empty or not a
// string (lists are keyed objects, never arrays). 
// Nested keys are flattened with dots. Usage: node check-i18n.mjs [en.json vi.json]
import { readFileSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const here = dirname(fileURLToPath(import.meta.url));
const [enPath = resolve(here, '../src/i18n/en.json'), viPath = resolve(here, '../src/i18n/vi.json')] =
  process.argv.slice(2);

function flatten(value, prefix = '', out = new Map()) {
  for (const [key, child] of Object.entries(value)) {
    const path = prefix ? `${prefix}.${key}` : key;
    // Arrays and null are leaves (flagged as non-string below); only plain objects nest.
    if (child !== null && typeof child === 'object' && !Array.isArray(child)) {
      flatten(child, path, out);
    } else {
      out.set(path, child);
    }
  }
  return out;
}

const load = (path) => flatten(JSON.parse(readFileSync(path, 'utf8')));
const en = load(enPath);
const vi = load(viPath);

const problems = [];
for (const key of en.keys()) if (!vi.has(key)) problems.push(`missing from vi.json: ${key}`);
for (const key of vi.keys()) if (!en.has(key)) problems.push(`extra in vi.json: ${key}`);
for (const [name, map] of [['en.json', en], ['vi.json', vi]]) {
  for (const [key, value] of map) {
    if (typeof value !== 'string') {
      problems.push(`non-string value in ${name}: ${key}`);
    } else if (value.trim() === '') {
      problems.push(`empty value in ${name}: ${key}`);
    }
  }
}

if (problems.length > 0) {
  console.error(`i18n check failed:\n${problems.map((p) => `  ${p}`).join('\n')}`);
  process.exit(1);
}
console.log(`i18n check passed: ${en.size} keys in en.json and vi.json.`);
