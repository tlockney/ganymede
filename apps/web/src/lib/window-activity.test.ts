import { afterEach, describe, expect, it, vi } from 'vitest';
import {
  resetWindowActiveForTests,
  setWindowActive,
  subscribeWindowActive,
  windowActive,
} from './window-activity';

afterEach(() => {
  resetWindowActiveForTests();
  vi.restoreAllMocks();
});

describe('windowActive', () => {
  it('is the page’s own focus until the app has said', () => {
    const focus = vi.spyOn(document, 'hasFocus');
    focus.mockReturnValue(true);
    expect(windowActive()).toBe(true);
    focus.mockReturnValue(false);
    expect(windowActive()).toBe(false);
  });

  it('is the app’s word once it has said, whatever the page’s focus', () => {
    const focus = vi.spyOn(document, 'hasFocus');
    focus.mockReturnValue(false);
    setWindowActive(true);
    expect(windowActive()).toBe(true);
    focus.mockReturnValue(true);
    setWindowActive(false);
    expect(windowActive()).toBe(false);
  });

  it('tells subscribers only when the word changes', () => {
    const heard = vi.fn();
    const stop = subscribeWindowActive(heard);
    setWindowActive(true);
    setWindowActive(true);
    setWindowActive(false);
    expect(heard).toHaveBeenCalledTimes(2);
    stop();
    setWindowActive(true);
    expect(heard).toHaveBeenCalledTimes(2);
  });
});
