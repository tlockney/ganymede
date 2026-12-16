import { describe, expect, it, vi } from 'vitest';
import { DeviceMutes, deviceHost, mutedMessage } from './device-mute';

describe('DeviceMutes', () => {
  it('mutes and unmutes by key, telling listeners once each', () => {
    const mutes = new DeviceMutes();
    const heard = vi.fn();
    const stop = mutes.subscribe(heard);
    const mini = { key: 'http://mini:8888/', name: 'mini:8888' };
    mutes.mute(mini);
    mutes.mute(mini);
    expect(mutes.isMuted(mini.key)).toBe(true);
    expect(mutes.isMuted('http://io:8888/')).toBe(false);
    expect(mutes.muted).toEqual([mini]);
    expect(heard).toHaveBeenCalledExactlyOnceWith(mini, true);
    mutes.unmute(mini.key);
    mutes.unmute(mini.key);
    expect(mutes.isMuted(mini.key)).toBe(false);
    expect(heard).toHaveBeenCalledTimes(2);
    expect(heard).toHaveBeenLastCalledWith(mini, false);
    stop();
    mutes.mute(mini);
    expect(heard).toHaveBeenCalledTimes(2);
  });
});

describe('deviceHost', () => {
  it('keys a server by its resolved base URL and names it by host', () => {
    expect(deviceHost('http://mini.local:8888/', 'http://localhost:5173/')).toEqual({
      key: 'http://mini.local:8888/',
      name: 'mini.local:8888',
    });
    // A relative base URL is the page's own server.
    expect(deviceHost('/machines/abc/', 'http://127.0.0.1:9000/app/')).toEqual({
      key: 'http://127.0.0.1:9000/machines/abc/',
      name: '127.0.0.1:9000',
    });
    // Different paths on one origin are different servers.
    expect(deviceHost('/a/', 'http://h/').key).not.toBe(deviceHost('/b/', 'http://h/').key);
  });

  it('keys an unparseable base URL by itself', () => {
    expect(deviceHost('http://[bad', 'not a url')).toEqual({
      key: 'http://[bad',
      name: 'http://[bad',
    });
  });
});

describe('mutedMessage', () => {
  it('names the host and how to unmute', () => {
    expect(mutedMessage({ key: 'k', name: 'mini' })).toMatch(/^mini is muted for this session/);
  });
});
