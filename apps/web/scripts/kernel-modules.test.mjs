import { expect, test } from 'vitest';
import { fileName } from './kernel-modules.ts';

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
