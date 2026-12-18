// The extension e2e runs against the newest installed JupyterLab, whatever
// order `ganymede info --json` lists them in (#1501).
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { join } from 'node:path';
import { compareVersions, labStaticDir, newestVersion } from '../e2e/lab-version.ts';

test('picks the newest whether the list is newest or oldest first', () => {
  assert.equal(newestVersion(['4.7.0', '4.6.7']), '4.7.0');
  assert.equal(newestVersion(['4.6.7', '4.7.0']), '4.7.0');
  assert.equal(newestVersion(['4.6.7', '4.10.0', '4.7.0']), '4.10.0');
});

test('an empty list has no newest', () => {
  assert.equal(newestVersion([]), undefined);
});

test('a release is newer than its pre-releases', () => {
  assert.equal(newestVersion(['4.7.0rc1', '4.7.0', '4.7.0a2']), '4.7.0');
  assert.ok(compareVersions('4.7.0rc1', '4.7.0a2') > 0);
  assert.ok(compareVersions('4.7.0rc1', '4.6.9') > 0);
  assert.equal(compareVersions('4.7', '4.7.0'), 0);
});

test('a dotted tag reads as Ganymede reads it, and a name with no numbers sorts oldest', () => {
  // Ganymede drops the dot: `dev0` < `a1` as strings.
  assert.ok(compareVersions('4.7.0.dev0', '4.7.0a1') > 0);
  assert.ok(compareVersions('4.7.0.dev0', '4.7.0') < 0);
  assert.equal(newestVersion(['latest', '4.6.7']), '4.6.7');
});

test("the global setup's static dir is the newest JupyterLab's, in either order", () => {
  for (const lab_versions of [
    ['4.7.0', '4.6.7'],
    ['4.6.7', '4.7.0'],
  ]) {
    assert.equal(labStaticDir({ lab_dir: '/x', lab_versions }), join('/x', '4.7.0', 'static'));
  }
  assert.throws(() => labStaticDir({ lab_dir: '/x', lab_versions: [] }), /lab install/);
  assert.throws(() => labStaticDir({ lab_dir: null, lab_versions: ['4.7.0'] }), /lab install/);
});
