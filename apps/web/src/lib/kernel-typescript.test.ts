import { beforeEach, describe, expect, it, vi } from 'vitest';

vi.mock('@tlockney/cdp-kernel/browser/language-worker?worker&url', () => ({
  default: '/language-worker.js',
}));

const { resetWarmForTests, warmWhenControlled } = await import('./kernel-typescript');

/** A ServiceWorkerContainer with only what `warmWhenControlled` reads. */
function container(controlled: boolean) {
  const target = new EventTarget();
  const sw = Object.assign(target, {
    controller: controlled ? ({} as ServiceWorker) : null,
  }) as unknown as ServiceWorkerContainer & { controller: ServiceWorker | null };
  const control = () => {
    sw.controller = {} as ServiceWorker;
    target.dispatchEvent(new Event('controllerchange'));
  };
  return { sw, control };
}

const files = Array.from({ length: 20 }, (_, i) => `/kernel-typescript/f${i}`);
const settle = () => new Promise(resolve => setTimeout(resolve, 0));

describe('warmWhenControlled (#1333)', () => {
  beforeEach(() => resetWarmForTests());

  it('fetches every file once the page gets a controller', async () => {
    const { sw, control } = container(false);
    const fetched: string[] = [];
    warmWhenControlled(sw, files, async url => void fetched.push(url));
    await settle();
    expect(fetched).toEqual([]);
    control();
    await settle();
    expect(fetched.sort()).toEqual([...files].sort());
  });

  it('does nothing when the page is already controlled', async () => {
    const { sw, control } = container(true);
    const fetchFile = vi.fn(async () => {});
    warmWhenControlled(sw, files, fetchFile);
    control();
    await settle();
    expect(fetchFile).not.toHaveBeenCalled();
  });

  it('does nothing without a service worker', () => {
    const fetchFile = vi.fn(async () => {});
    expect(() => warmWhenControlled(undefined, files, fetchFile)).not.toThrow();
    expect(fetchFile).not.toHaveBeenCalled();
  });

  it('waits once for several workers started before the controller', async () => {
    const { sw, control } = container(false);
    const fetchFile = vi.fn(async () => {});
    warmWhenControlled(sw, files, fetchFile);
    warmWhenControlled(sw, files, fetchFile);
    control();
    await settle();
    expect(fetchFile).toHaveBeenCalledTimes(files.length);
  });

  it('keeps at most 6 fetches in flight and goes on past a failed one', async () => {
    const { sw, control } = container(false);
    let inFlight = 0;
    let most = 0;
    const done: string[] = [];
    warmWhenControlled(sw, files, async url => {
      inFlight++;
      most = Math.max(most, inFlight);
      await settle();
      inFlight--;
      if (url.endsWith('f3')) throw new Error('offline');
      done.push(url);
    });
    control();
    await vi.waitFor(() => expect(done).toHaveLength(files.length - 1));
    expect(most).toBe(6);
  });
});
