// watchAll covers the notebooks open at activation and those opened later.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { watchAll, type TrackerLike } from '../src/track.ts';

function fakeTracker(open: string[]) {
  const slots: ((sender: unknown, panel: string) => void)[] = [];
  const tracker: TrackerLike<string> = {
    forEach: fn => open.forEach(panel => fn(panel)),
    widgetAdded: { connect: slot => slots.push(slot) },
  };
  return { tracker, add: (panel: string) => slots.forEach(slot => slot(tracker, panel)) };
}

test('watches notebooks already open, then each added later', () => {
  const { tracker, add } = fakeTracker(['a.ipynb', 'b.ipynb']);
  const seen: string[] = [];
  watchAll(tracker, panel => seen.push(panel));
  assert.deepEqual(seen, ['a.ipynb', 'b.ipynb']);
  add('c.ipynb');
  assert.deepEqual(seen, ['a.ipynb', 'b.ipynb', 'c.ipynb']);
});

test('with no notebooks open, watches only those added', () => {
  const { tracker, add } = fakeTracker([]);
  const seen: string[] = [];
  watchAll(tracker, panel => seen.push(panel));
  assert.deepEqual(seen, []);
  add('d.ipynb');
  assert.deepEqual(seen, ['d.ipynb']);
});
