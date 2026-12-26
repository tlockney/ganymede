import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { expect, test } from 'vitest';
import { fileName, kernelModules, PACKAGES } from './kernel-modules.ts';

// A bundle holds its package's dependencies too, so an update to one of them
// has to change the URL, or a web view may keep running its cached copy (#1240).
test('a bundle is renamed when only the lockfile changes', () => {
  const before = fileName('linkedom', '{"htmlparser2":"10.1.0"}');
  const after = fileName('linkedom', '{"htmlparser2":"12.0.0"}');
  expect(before).toMatch(/^linkedom-\d+\.\d+\.\d+-[0-9a-f]{8}\.js$/);
  expect(after).not.toBe(before);
  expect(fileName('linkedom', '{"htmlparser2":"10.1.0"}')).toBe(before);
});

test("a scoped package's name has no slash", () => {
  expect(fileName('@duckdb/duckdb-wasm', '')).toMatch(/^duckdb-duckdb-wasm-/);
});

test("the plugin names each bundle by package-lock.json's text", () => {
  const plugin = kernelModules();
  const source = plugin.load(plugin.resolveId('virtual:kernel-modules'));
  const map = JSON.parse(source.match(/^export default (.*);$/)[1]);
  const lockfile = readFileSync(join(process.cwd(), 'package-lock.json'), 'utf8');
  expect(PACKAGES['npm:linkedom@0.18']).toBe('linkedom');
  expect(map).toEqual(
    Object.fromEntries(
      Object.entries(PACKAGES).map(([specifier, name]) => [
        specifier,
        `/kernel-modules/${fileName(name, lockfile)}`,
      ]),
    ),
  );
});
