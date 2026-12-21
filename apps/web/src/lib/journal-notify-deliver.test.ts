import { afterEach, describe, expect, it, vi } from 'vitest';
import {
  deliverNotification,
  notificationAccess,
  requestBrowserPermission,
} from './journal-notify-deliver';

const note = { id: 'a#1', title: 'Agent asks in Trend', body: 'Which?', path: 'a.ipynb' };

afterEach(() => {
  vi.unstubAllGlobals();
  delete (globalThis as { webkit?: unknown }).webkit;
});

function stubNotification(permission: NotificationPermission, request = 'granted') {
  const shown = vi.fn();
  const requestPermission = vi.fn(async () => request as NotificationPermission);
  class Fake {
    static permission = permission;
    static requestPermission = requestPermission;
    constructor(title: string, options: unknown) {
      shown(title, options);
    }
    close() {}
  }
  vi.stubGlobal('Notification', Fake);
  return { shown, requestPermission };
}

describe('deliverNotification', () => {
  it('posts to the app when it has a notify handler', () => {
    const post = vi.fn();
    (globalThis as { webkit?: unknown }).webkit = {
      messageHandlers: { notify: { postMessage: post } },
    };
    const { shown } = stubNotification('granted');
    expect(deliverNotification(note)).toBe('native');
    expect(post).toHaveBeenCalledWith(note);
    expect(shown).not.toHaveBeenCalled();
  });

  it('uses the Notification API in a browser only when permission is granted', () => {
    const { shown } = stubNotification('granted');
    expect(deliverNotification(note)).toBe('browser');
    expect(shown).toHaveBeenCalledWith('Agent asks in Trend', { body: 'Which?', tag: 'a#1' });
  });

  it('skips in a browser that has not granted permission, without asking', () => {
    const { shown, requestPermission } = stubNotification('default');
    expect(deliverNotification(note)).toBe('skipped');
    expect(shown).not.toHaveBeenCalled();
    expect(requestPermission).not.toHaveBeenCalled();
  });
});

describe('requestBrowserPermission', () => {
  it('asks when permission is undecided, and not when it is decided', async () => {
    const asked = stubNotification('default');
    expect(await requestBrowserPermission()).toBe(true);
    expect(asked.requestPermission).toHaveBeenCalledOnce();
    const denied = stubNotification('denied');
    expect(await requestBrowserPermission()).toBe(false);
    expect(denied.requestPermission).not.toHaveBeenCalled();
  });
});

describe('notificationAccess', () => {
  it('is native in the apps, the browser’s permission otherwise, and unsupported without the API', () => {
    expect(notificationAccess()).toBe('unsupported');
    stubNotification('default');
    expect(notificationAccess()).toBe('default');
    (globalThis as { webkit?: unknown }).webkit = {
      messageHandlers: { notify: { postMessage: vi.fn() } },
    };
    expect(notificationAccess()).toBe('native');
  });
});
