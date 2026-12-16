import { afterEach, beforeEach, describe, expect, it } from 'vitest';
import {
  moveNotifyFinished,
  notifyAsksEnabled,
  notifyFinishedEnabled,
  resetNotifySettingsForTests,
  setNotifyAsksEnabled,
  setNotifyFinishedEnabled,
} from './journal-notify-settings';

const S = 'http://s';

beforeEach(resetNotifySettingsForTests);
afterEach(resetNotifySettingsForTests);

describe('"Notify when the agent asks"', () => {
  it('is on until turned off', () => {
    expect(notifyAsksEnabled()).toBe(true);
    setNotifyAsksEnabled(false);
    expect(notifyAsksEnabled()).toBe(false);
    setNotifyAsksEnabled(true);
    expect(notifyAsksEnabled()).toBe(true);
  });
});

describe('"Notify when finished"', () => {
  it('is per journal, and off until turned on', () => {
    expect(notifyFinishedEnabled(S, 'a.ipynb')).toBe(false);
    setNotifyFinishedEnabled(S, 'a.ipynb', true);
    expect(notifyFinishedEnabled(S, 'a.ipynb')).toBe(true);
    expect(notifyFinishedEnabled(S, 'b.ipynb')).toBe(false);
    expect(notifyFinishedEnabled('http://other', 'a.ipynb')).toBe(false);
    setNotifyFinishedEnabled(S, 'a.ipynb', false);
    expect(notifyFinishedEnabled(S, 'a.ipynb')).toBe(false);
  });
});

describe('moveNotifyFinished', () => {
  it('follows a renamed file', () => {
    setNotifyFinishedEnabled(S, 'w/x.ipynb', true);
    moveNotifyFinished(S, 'w/x.ipynb', 'w/y.ipynb');
    expect(notifyFinishedEnabled(S, 'w/y.ipynb')).toBe(true);
    expect(notifyFinishedEnabled(S, 'w/x.ipynb')).toBe(false);
  });

  it('follows a moved folder, and only what is inside it', () => {
    setNotifyFinishedEnabled(S, 'w/x.ipynb', true);
    setNotifyFinishedEnabled(S, 'w/deep/z.ipynb', true);
    setNotifyFinishedEnabled(S, 'wx/other.ipynb', true);
    moveNotifyFinished(S, 'w', 'v');
    expect(notifyFinishedEnabled(S, 'v/x.ipynb')).toBe(true);
    expect(notifyFinishedEnabled(S, 'v/deep/z.ipynb')).toBe(true);
    expect(notifyFinishedEnabled(S, 'w/x.ipynb')).toBe(false);
    // A sibling whose name starts the same is not inside the folder.
    expect(notifyFinishedEnabled(S, 'wx/other.ipynb')).toBe(true);
  });

  it('drops the opt-in of a deleted file or folder', () => {
    setNotifyFinishedEnabled(S, 'w/x.ipynb', true);
    setNotifyFinishedEnabled(S, 'w/deep/z.ipynb', true);
    setNotifyFinishedEnabled(S, 'keep.ipynb', true);
    moveNotifyFinished(S, 'w/x.ipynb', null);
    expect(notifyFinishedEnabled(S, 'w/x.ipynb')).toBe(false);
    expect(notifyFinishedEnabled(S, 'w/deep/z.ipynb')).toBe(true);
    moveNotifyFinished(S, 'w', null);
    expect(notifyFinishedEnabled(S, 'w/deep/z.ipynb')).toBe(false);
    expect(notifyFinishedEnabled(S, 'keep.ipynb')).toBe(true);
  });

  it('leaves another server’s journals alone', () => {
    setNotifyFinishedEnabled('http://other', 'w/x.ipynb', true);
    moveNotifyFinished(S, 'w', 'v');
    expect(notifyFinishedEnabled('http://other', 'w/x.ipynb')).toBe(true);
  });
});
