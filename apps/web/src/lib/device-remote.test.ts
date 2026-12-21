import { describe, expect, it, vi } from 'vitest';
import type { ISessionContext } from '@jupyterlab/apputils';
import { Signal } from '@lumino/signaling';
import type { Forward, KernelComm, KernelCommMessage } from '@tlockney/ganymede-device/frontend';
import { DeviceMutes, mutedMessage } from './device-mute';
import {
  askMessage,
  attachDevice,
  clampDate,
  type DeviceDialogState,
  type DevicePromptState,
  formatDateInput,
  parseDateInput,
  PREVIEW_LENGTH,
  muteAction,
  muteLabel,
  type MuteOptions,
  previewText,
  promptClick,
  promptDialog,
} from './device-remote';

// The wiring only: one answerer per kernel the session has, none outside
// the app. ganymede-device tests answerDevice itself.
function fakeSession() {
  const holder = { session: null as { kernel: unknown } | null };
  const kernelChanged = new Signal<unknown, unknown>(holder);
  const session = {
    get session() {
      return holder.session;
    },
    kernelChanged,
  } as unknown as ISessionContext;
  const setKernel = (kernel: unknown) => {
    holder.session = { kernel };
    kernelChanged.emit(null);
  };
  return { session, setKernel };
}

describe('attachDevice', () => {
  it('answers nothing when disabled, as for a machine', () => {
    const { session, setKernel } = fakeSession();
    const answer = vi.fn();
    const attached = attachDevice(session, { available: () => false, answer, disabled: true });
    setKernel({ id: 1 });
    expect(answer).not.toHaveBeenCalled();
    attached.dispose();
  });

  it('answers each kernel the session gets, disposing the last', () => {
    const { session, setKernel } = fakeSession();
    const answered: { kernel: unknown; dispose: ReturnType<typeof vi.fn> }[] = [];
    const answer = (kernel: unknown) => {
      const a = { kernel, dispose: vi.fn(), pending: 0, rejectPending: vi.fn() };
      answered.push(a);
      return a;
    };
    const attached = attachDevice(session, { available: () => true, answer });
    expect(answered).toHaveLength(0);
    const k1 = { id: 1 };
    setKernel(k1);
    setKernel(k1);
    expect(answered.map(a => a.kernel)).toEqual([k1]);
    const k2 = { id: 2 };
    setKernel(k2);
    expect(answered[0].dispose).toHaveBeenCalledOnce();
    expect(answered.map(a => a.kernel)).toEqual([k1, k2]);
    attached.dispose();
    expect(answered[1].dispose).toHaveBeenCalledOnce();
    setKernel({ id: 3 });
    expect(answered).toHaveLength(2);
  });

  it('outside the app, answers with the browser fallback and exposes ui.* only with dialog', async () => {
    const { session, setKernel } = fakeSession();
    const answer = vi.fn((_kernel: unknown, _forward?: Forward) => ({
      dispose: vi.fn(),
      pending: 0,
      rejectPending: vi.fn(),
    }));
    attachDevice(session, { available: () => false, answer });
    setKernel({ id: 1 });
    expect(answer).toHaveBeenCalledOnce();
    const withoutDialog = answer.mock.calls[0][1]!;
    expect(typeof withoutDialog).toBe('function');
    const helloWithout = (await withoutDialog({ owner: 1, method: 'hello', params: {} })) as {
      result: { capabilities: string[] };
    };
    expect(helloWithout.result.capabilities).not.toContain('ui.alert');

    const answerWithDialog = vi.fn((_kernel: unknown, _forward?: Forward) => ({
      dispose: vi.fn(),
      pending: 0,
      rejectPending: vi.fn(),
    }));
    attachDevice(session, {
      available: () => false,
      dialog: async () => null,
      answer: answerWithDialog,
    });
    const withDialog = answerWithDialog.mock.calls[0][1]!;
    const helloWith = (await withDialog({ owner: 1, method: 'hello', params: {} })) as {
      result: { capabilities: string[] };
    };
    expect(helloWith.result.capabilities).toEqual(
      expect.arrayContaining([
        'ui.alert',
        'ui.confirm',
        'ui.prompt',
        'ui.actionSheet',
        'ui.pickDate',
      ]),
    );

    const inApp = vi.fn((_kernel: unknown, _forward?: Forward) => ({
      dispose: vi.fn(),
      pending: 0,
      rejectPending: vi.fn(),
    }));
    attachDevice(session, { available: () => true, answer: inApp });
    expect(inApp.mock.calls[0][1]).toBeUndefined();
  });
});

/**
 * A kernel connection the real `answerDevice` answers: `announce()` is a
 * cell's `connectDevice`, `call()` a call on the calls comm the page
 * opened, and `sent` what the page sent back on it.
 */
function fakeKernel() {
  const targets = new Map<string, (comm: KernelComm, msg: KernelCommMessage) => unknown>();
  const comms: (KernelComm & { sent: Record<string, unknown>[]; opened: boolean })[] = [];
  const kernel = {
    clientId: 'page',
    registerCommTarget: (t: string, cb: (comm: KernelComm, msg: KernelCommMessage) => unknown) =>
      void targets.set(t, cb),
    removeCommTarget: (t: string) => void targets.delete(t),
    createComm() {
      const comm = {
        isDisposed: false,
        opened: false,
        sent: [] as Record<string, unknown>[],
        onMsg: undefined as KernelComm['onMsg'],
        onClose: undefined as KernelComm['onClose'],
        open() {
          comm.opened = true;
        },
        send(data: Record<string, unknown>) {
          comm.sent.push(data);
        },
        close() {
          comm.isDisposed = true;
        },
      };
      comms.push(comm);
      return comm;
    },
  };
  const announce = () =>
    targets.get('ganymede.device.v1')!({} as KernelComm, {
      parent_header: { session: 'page' },
      content: { data: {} },
    });
  const call = (id: number, method: string, params: Record<string, unknown>) =>
    comms.at(-1)!.onMsg!({ content: { data: { id, method, params } } });
  return { kernel, comms, announce, call };
}

const settle = () => new Promise(resolve => setTimeout(resolve, 0));

describe('attachDevice with a host to mute (#1222)', () => {
  const host = { key: 'http://mini.local:8888/', name: 'mini.local:8888' };

  function attach(mutes: DeviceMutes, which = host) {
    const { session, setKernel } = fakeSession();
    const fake = fakeKernel();
    let shown: DeviceDialogState | undefined;
    const attached = attachDevice(session, {
      available: () => false,
      host: which,
      mutes,
      dialog: promptDialog(
        update => {
          shown = update(shown);
        },
        undefined,
        muteAction(which, mutes),
      ),
    });
    setKernel(fake.kernel);
    return { ...fake, attached, shown: () => shown };
  }

  it('mutes from a dialog: the waiting calls fail unavailable, later ones get no dialog, and other hosts go on', async () => {
    const mutes = new DeviceMutes();
    const a = attach(mutes);
    // A second notebook on the same server, and one on another.
    const b = attach(mutes);
    const other = attach(mutes, { key: 'http://io.local:8888/', name: 'io.local:8888' });
    for (const k of [a, b, other]) {
      k.announce();
      await settle();
      expect(k.comms.at(-1)!.opened).toBe(true);
    }

    a.call(1, 'ui.alert', { message: 'first' });
    b.call(1, 'ui.alert', { message: 'from b' });
    other.call(1, 'ui.alert', { message: 'elsewhere' });
    await settle();
    expect(a.shown()?.mute?.name).toBe('mini.local:8888');
    expect(b.shown()?.request.kind).toBe('alert');

    a.shown()!.mute!.mute();
    await settle();
    for (const k of [a, b]) {
      expect(k.comms.at(-1)!.sent).toEqual([
        { id: 1, error: { code: 'unavailable', message: expect.stringContaining('muted') } },
      ]);
      expect(k.shown()).toBeUndefined();
    }
    // Another server's dialog stays, and answers.
    expect(other.shown()?.request.kind).toBe('alert');
    other.shown()!.resolve(null);
    await settle();
    expect(other.comms.at(-1)!.sent).toEqual([{ id: 1, result: null }]);

    // The second call fails at once, with no dialog.
    a.call(2, 'ui.alert', { message: 'second' });
    await settle();
    expect(a.shown()).toBeUndefined();
    expect(a.comms.at(-1)!.sent.at(-1)).toEqual({
      id: 2,
      error: { code: 'unavailable', message: expect.stringContaining('muted') },
    });

    // A re-announce is turned away: no calls comm opens.
    const before = a.comms.length;
    a.announce();
    await settle();
    expect(a.comms).toHaveLength(before);

    // Unmuted: the kernel is answered again.
    mutes.unmute(host.key);
    a.announce();
    await settle();
    expect(a.comms).toHaveLength(before + 1);
    a.call(3, 'ui.alert', { message: 'third' });
    await settle();
    expect(a.shown()?.request).toMatchObject({ kind: 'alert', message: 'third' });
    for (const k of [a, b, other]) k.attached.dispose();
  });

  it('a host muted before the kernel announces is turned away', async () => {
    const mutes = new DeviceMutes();
    mutes.mute(host);
    const a = attach(mutes);
    a.announce();
    await settle();
    expect(a.comms).toHaveLength(0);
    a.attached.dispose();
  });

  it('a call on a link already open fails with how to unmute, as a waiting call does', async () => {
    const mutes = new DeviceMutes();
    const a = attach(mutes);
    a.announce();
    await settle();
    mutes.mute(host);
    a.call(1, 'ui.alert', { message: 'after the mute' });
    await settle();
    expect(a.shown()).toBeUndefined();
    expect(a.comms.at(-1)!.sent).toEqual([
      { id: 1, error: { code: 'unavailable', message: mutedMessage(host) } },
    ]);
    expect(mutedMessage(host)).toContain('reload the page to unmute');
    a.attached.dispose();
  });

  it("rejects the waiting calls on its host's mute only, not on an unmute or after dispose", () => {
    const mutes = new DeviceMutes();
    const { session, setKernel } = fakeSession();
    const rejectPending = vi.fn();
    const answer = vi.fn((_kernel: unknown, _forward?: Forward, _mute?: MuteOptions) => ({
      dispose: vi.fn(),
      pending: 0,
      rejectPending,
    }));
    const attached = attachDevice(session, { available: () => true, host, mutes, answer });
    setKernel({ id: 1 });
    const mute = answer.mock.calls[0][2]!;
    expect(mute.accept()).toBe(true);
    expect(mute.mutedMessage).toBe(mutedMessage(host));

    mutes.mute({ key: 'http://io.local:8888/', name: 'io.local:8888' });
    expect(rejectPending).not.toHaveBeenCalled();
    mutes.mute(host);
    expect(mute.accept()).toBe(false);
    expect(rejectPending).toHaveBeenCalledExactlyOnceWith('unavailable', mutedMessage(host));
    mutes.unmute(host.key);
    expect(mute.accept()).toBe(true);
    expect(rejectPending).toHaveBeenCalledOnce();

    attached.dispose();
    mutes.mute(host);
    expect(rejectPending).toHaveBeenCalledOnce();
  });

  it('without a host, a mute of anything changes nothing', async () => {
    const mutes = new DeviceMutes();
    mutes.mute(host);
    const { session, setKernel } = fakeSession();
    const fake = fakeKernel();
    attachDevice(session, { available: () => false, mutes, dialog: async () => null });
    setKernel(fake.kernel);
    fake.announce();
    await settle();
    expect(fake.comms.at(-1)?.opened).toBe(true);
  });
});

describe('muteAction', () => {
  it('names the host and mutes it', () => {
    const mutes = new DeviceMutes();
    const action = muteAction({ key: 'k', name: 'mini' }, mutes);
    expect(muteLabel(action.name)).toBe('Mute mini for this session');
    action.mute();
    expect(mutes.isMuted('k')).toBe(true);
  });
});

describe('promptClick', () => {
  it('names what asks, read when the prompt shows', () => {
    let shown: DevicePromptState | undefined;
    let name = 'Io.ipynb (Python 3)';
    const click = promptClick(
      update => {
        shown = update(shown);
      },
      () => name,
    );
    const signal = new AbortController().signal;
    void click(
      { method: 'clipboard.writeText', label: 'Copy to clipboard', signal },
      async () => null,
    ).catch(() => {});
    expect(shown?.asker).toBe('Io.ipynb (Python 3)');
    shown!.dismiss();
    name = 'Europa.ipynb (Python 3)';
    void click(
      { method: 'clipboard.writeText', label: 'Copy to clipboard', signal },
      async () => null,
    ).catch(() => {});
    expect(shown?.asker).toBe('Europa.ipynb (Python 3)');
    expect(askMessage(shown?.asker)).toBe(
      'A cell in Europa.ipynb (Python 3) asks to use this device.',
    );
    expect(askMessage()).toBe('A cell asks to use this device.');
  });

  it('previews what a call carries, shortened to one line (#389)', () => {
    let shown: DevicePromptState | undefined;
    const click = promptClick(update => {
      shown = update(shown);
    });
    const signal = new AbortController().signal;
    void click(
      { method: 'clipboard.writeText', label: 'Copy to clipboard', signal, detail: 'a\n  b' },
      async () => null,
    ).catch(() => {});
    expect(shown?.preview).toBe('a b');
    shown!.dismiss();
    void click(
      { method: 'clipboard.readText', label: 'Paste from clipboard', signal },
      async () => null,
    ).catch(() => {});
    expect(shown?.preview).toBeUndefined();

    expect(previewText(undefined)).toBeUndefined();
    expect(previewText('')).toBe('');
    expect(previewText('x'.repeat(PREVIEW_LENGTH))).toBe('x'.repeat(PREVIEW_LENGTH));
    const long = previewText('x'.repeat(PREVIEW_LENGTH + 1))!;
    expect(Array.from(long)).toHaveLength(PREVIEW_LENGTH);
    expect(long.endsWith('…')).toBe(true);
    // Counted in characters, so an emoji isn't cut in half.
    const emoji = previewText('😀'.repeat(10), 5)!;
    expect(emoji).toBe('😀😀😀😀…');
    // Spaces only isn't empty; a right-to-left override can't flip the preview.
    expect(previewText('  \n ')).toBe(' ');
    expect(previewText('pay \u202Eevil\u202C now\u0007')).toBe('pay evil now');
    // Invisible format characters go, and a removed one leaves no double space.
    expect(previewText('pay\u{E0041}\u{E0042}x \u200B\u2060y')).toBe('payx y');
    expect(previewText('a \u0007 b')).toBe('a b');
    // A joined emoji keeps its zero-width joiner.
    expect(previewText('👩\u200D💻')).toBe('👩\u200D💻');
  });

  it('shows a prompt, runs the call on accept, and takes it down', async () => {
    let shown: DevicePromptState | undefined;
    const show = (update: (c: DevicePromptState | undefined) => DevicePromptState | undefined) => {
      shown = update(shown);
    };
    const click = promptClick(show);
    const run = vi.fn(async () => 'pasted');
    const signal = new AbortController().signal;
    const pending = click(
      { method: 'clipboard.readText', label: 'Paste from clipboard', signal },
      run,
    );
    expect(shown?.label).toBe('Paste from clipboard');
    expect(shown?.asker).toBeUndefined();
    expect(run).not.toHaveBeenCalled();
    shown!.accept();
    expect(run).toHaveBeenCalledOnce();
    expect(shown).toBeUndefined();
    await expect(pending).resolves.toBe('pasted');
  });

  it('rejects on dismiss and on a cancel, taking the prompt down', async () => {
    let shown: DevicePromptState | undefined;
    const click = promptClick(update => (shown = update(shown)));
    const dismissed = click(
      { method: 'share', label: 'Share', signal: new AbortController().signal },
      vi.fn(),
    );
    shown!.dismiss();
    await expect(dismissed).rejects.toThrow('dismissed');
    expect(shown).toBeUndefined();

    const controller = new AbortController();
    const cancelled = click(
      { method: 'share', label: 'Share', signal: controller.signal },
      vi.fn(),
    );
    expect(shown?.label).toBe('Share');
    controller.abort();
    await expect(cancelled).rejects.toThrow();
    expect(shown).toBeUndefined();
  });
});

describe('promptDialog', () => {
  it('shows a dialog with asker attribution and unique ids, resolves, and clears state', async () => {
    let shown: DeviceDialogState | undefined;
    let askerName = 'Io.ipynb (Python 3)';
    const dialog = promptDialog(
      update => {
        shown = update(shown);
      },
      () => askerName,
    );
    const signal = new AbortController().signal;
    const first = dialog({ kind: 'confirm', message: 'Continue?', destructive: false, signal });
    expect(shown?.request.kind).toBe('confirm');
    expect(shown?.asker).toBe('Io.ipynb (Python 3)');
    const firstId = shown!.id;
    // Double resolve is a no-op.
    shown!.resolve(true);
    expect(shown).toBeUndefined();
    await expect(first).resolves.toBe(true);

    askerName = 'Europa.ipynb (Deno)';
    const second = dialog({ kind: 'prompt', message: 'Name?', secure: false, signal });
    expect(shown?.asker).toBe('Europa.ipynb (Deno)');
    expect(shown!.id).toBeGreaterThan(firstId);
    const secondDialog = shown!;
    secondDialog.resolve('Ada');
    secondDialog.resolve('ignored');
    expect(shown).toBeUndefined();
    await expect(second).resolves.toBe('Ada');
  });

  it('rejects immediately and closes when signal aborts or is already aborted', async () => {
    let shown: DeviceDialogState | undefined;
    const dialog = promptDialog(update => {
      shown = update(shown);
    });

    const already = new AbortController();
    already.abort();
    await expect(
      dialog({ kind: 'alert', message: 'Never shown', signal: already.signal }),
    ).rejects.toThrow('cancelled');
    expect(shown).toBeUndefined();

    const controller = new AbortController();
    const pending = dialog({
      kind: 'actionSheet',
      title: 'Pick',
      options: ['A', 'B'],
      signal: controller.signal,
    });
    expect(shown?.request.kind).toBe('actionSheet');
    const captured = shown!;
    controller.abort();
    await expect(pending).rejects.toThrow('cancelled');
    expect(shown).toBeUndefined();
    // Late resolve after abort does not clobber a newer dialog.
    const next = dialog({
      kind: 'alert',
      message: 'Fresh',
      signal: new AbortController().signal,
    });
    captured.resolve(0);
    expect(shown?.request.kind).toBe('alert');
    shown!.resolve(null);
    await expect(next).resolves.toBeNull();
  });

  it('cancels an open browser dialog immediately when attachDevice disposes or the kernel changes', async () => {
    const { session, setKernel } = fakeSession();
    let shown: DeviceDialogState | undefined;
    let forward!: Forward;
    let cancelId = 0;
    const attached = attachDevice(session, {
      available: () => false,
      dialog: promptDialog(update => {
        shown = update(shown);
      }),
      answer: (_kernel, fwd) => {
        forward = fwd!;
        return {
          pending: 1,
          rejectPending() {},
          dispose() {
            if (cancelId) void forward({ id: cancelId, cancel: true });
          },
        };
      },
    });
    setKernel({ id: 1 });

    const tick = () => new Promise(resolve => setTimeout(resolve, 0));

    // Trigger a dialog through the real browserForward, then switch kernels.
    cancelId = 1;
    const first = forward({
      id: 1,
      owner: 1,
      method: 'ui.confirm',
      params: { message: 'Switch?' },
    });
    await tick();
    expect(shown?.request.kind).toBe('confirm');
    setKernel({ id: 2 });
    await expect(first).resolves.toEqual({
      error: { code: 'cancelled', message: 'ui.confirm was cancelled' },
    });
    expect(shown).toBeUndefined();

    // Trigger another dialog on the new kernel, then dispose attachDevice.
    cancelId = 2;
    const second = forward({ id: 2, owner: 1, method: 'ui.prompt', params: { message: 'Leave?' } });
    await tick();
    expect(shown?.request.kind).toBe('prompt');
    attached.dispose();
    await expect(second).resolves.toEqual({
      error: { code: 'cancelled', message: 'ui.prompt was cancelled' },
    });
    expect(shown).toBeUndefined();
  });
});

describe('pickDate input helpers', () => {
  it('formats and parses date, time, and datetime-local values in local time', () => {
    const base = new Date(2026, 10, 4, 14, 30, 0, 0);
    expect(formatDateInput(base, 'date')).toBe('2026-11-04');
    expect(formatDateInput(base, 'time')).toBe('14:30');
    expect(formatDateInput(base, 'datetime')).toBe('2026-11-04T14:30');

    const parsedDate = parseDateInput('2026-11-04', 'date', base)!;
    expect(parsedDate.getFullYear()).toBe(2026);
    expect(parsedDate.getMonth()).toBe(10);
    expect(parsedDate.getDate()).toBe(4);
    expect(parsedDate.getHours()).toBe(0);

    const parsedTime = parseDateInput('08:45', 'time', base)!;
    expect(parsedTime.getFullYear()).toBe(2026);
    expect(parsedTime.getMonth()).toBe(10);
    expect(parsedTime.getDate()).toBe(4);
    expect(parsedTime.getHours()).toBe(8);
    expect(parsedTime.getMinutes()).toBe(45);

    const parsedDateTime = parseDateInput('2026-12-25T09:15:30', 'datetime', base)!;
    expect(parsedDateTime.getFullYear()).toBe(2026);
    expect(parsedDateTime.getMonth()).toBe(11);
    expect(parsedDateTime.getDate()).toBe(25);
    expect(parsedDateTime.getHours()).toBe(9);
    expect(parsedDateTime.getMinutes()).toBe(15);
    expect(parsedDateTime.getSeconds()).toBe(30);

    expect(parseDateInput('', 'date', base)).toBeNull();
    expect(parseDateInput('2026-02-30', 'date', base)).toBeNull();
    expect(parseDateInput('25:00', 'time', base)).toBeNull();
    expect(parseDateInput('2026-02-30T10:00', 'datetime', base)).toBeNull();
  });

  it('clamps initial dates into ordered min/max bounds and leaves inverted bounds alone', () => {
    const min = new Date(2026, 0, 10);
    const max = new Date(2026, 0, 20);
    expect(clampDate(new Date(2026, 0, 1), min, max).getTime()).toBe(min.getTime());
    expect(clampDate(new Date(2026, 0, 30), min, max).getTime()).toBe(max.getTime());
    expect(clampDate(new Date(2026, 0, 15), min, max).getTime()).toBe(
      new Date(2026, 0, 15).getTime(),
    );
    const inverted = new Date(2026, 0, 15);
    expect(clampDate(inverted, max, min).getTime()).toBe(inverted.getTime());
  });
});
