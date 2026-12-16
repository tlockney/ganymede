// attachDevice follows a notebook's kernel: one answerer for the kernel it
// has now, replaced when the kernel changes, gone when disposed.
// shareDevice gives every view of one notebook that one attachment.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import type { DeviceAnswerer, KernelConnectionLike } from '@tlockney/ganymede-device/frontend';
import { attachDevice, shareDevice, type SessionContextLike } from '../src/attach.ts';

function fakeKernel(clientId: string): KernelConnectionLike {
  return {
    clientId,
    registerCommTarget() {},
    removeCommTarget() {},
    createComm() {
      throw new Error('not used');
    },
  };
}

function fakeSignal() {
  const slots = new Set<() => void>();
  return {
    slots,
    signal: {
      connect: (slot: () => void) => slots.add(slot),
      disconnect: (slot: () => void) => slots.delete(slot),
    },
    emit: () => {
      for (const slot of [...slots]) slot();
    },
  };
}

function fakeSession(kernel: KernelConnectionLike | null) {
  const changed = fakeSignal();
  const gone = fakeSignal();
  const session = {
    session: kernel ? { kernel } : null,
    kernelChanged: changed.signal,
    disposed: gone.signal,
  } satisfies SessionContextLike;
  const change = (next: KernelConnectionLike | null) => {
    session.session = next ? { kernel: next } : null;
    changed.emit();
  };
  return { session, change, slots: changed.slots, dispose: gone.emit, disposedSlots: gone.slots };
}

function recorder() {
  const log: string[] = [];
  const answer = (kernel: KernelConnectionLike): DeviceAnswerer => {
    log.push(`answer ${kernel.clientId}`);
    return {
      pending: 0,
      rejectPending: () => {},
      dispose: () => log.push(`dispose ${kernel.clientId}`),
    };
  };
  return { log, answer };
}

test('answers the kernel the notebook has, and moves with it', () => {
  const { session, change } = fakeSession(fakeKernel('a'));
  const { log, answer } = recorder();
  attachDevice(session, answer);
  assert.deepEqual(log, ['answer a']);
  change(fakeKernel('b'));
  assert.deepEqual(log, ['answer a', 'dispose a', 'answer b']);
  // A change signal with the same kernel keeps its answerer.
  change(session.session!.kernel);
  assert.deepEqual(log, ['answer a', 'dispose a', 'answer b']);
  change(null);
  assert.deepEqual(log, ['answer a', 'dispose a', 'answer b', 'dispose b']);
});

test('waits for a kernel when the notebook has none yet', () => {
  const { session, change } = fakeSession(null);
  const { log, answer } = recorder();
  attachDevice(session, answer);
  assert.deepEqual(log, []);
  change(fakeKernel('a'));
  assert.deepEqual(log, ['answer a']);
});

test('dispose stops answering and following the kernel, once', () => {
  const { session, change, slots, disposedSlots } = fakeSession(fakeKernel('a'));
  const { log, answer } = recorder();
  const attached = attachDevice(session, answer);
  attached.dispose();
  attached.dispose();
  assert.equal(attached.isDisposed, true);
  assert.equal(slots.size, 0);
  assert.equal(disposedSlots.size, 0);
  change(fakeKernel('b'));
  assert.deepEqual(log, ['answer a', 'dispose a']);
});

test('the session context going disposes the attachment', () => {
  const { session, change, slots, dispose } = fakeSession(fakeKernel('a'));
  const { log, answer } = recorder();
  const attached = attachDevice(session, answer);
  dispose();
  assert.equal(attached.isDisposed, true);
  assert.equal(slots.size, 0);
  change(fakeKernel('b'));
  assert.deepEqual(log, ['answer a', 'dispose a']);
});

test('views of one notebook share one attachment until the last closes', () => {
  const { session, change } = fakeSession(fakeKernel('a'));
  const { log, answer } = recorder();
  const first = shareDevice(session, answer);
  const second = shareDevice(session, answer);
  // One answerer, so one comm target registration for the kernel.
  assert.deepEqual(log, ['answer a']);
  // The second view closes: the first keeps answering, and follows the kernel.
  second.dispose();
  second.dispose();
  assert.equal(second.isDisposed, true);
  assert.equal(first.isDisposed, false);
  assert.deepEqual(log, ['answer a']);
  change(fakeKernel('b'));
  assert.deepEqual(log, ['answer a', 'dispose a', 'answer b']);
  first.dispose();
  assert.deepEqual(log, ['answer a', 'dispose a', 'answer b', 'dispose b']);
  // A view opened after the last closed attaches afresh.
  const third = shareDevice(session, answer);
  assert.deepEqual(log, ['answer a', 'dispose a', 'answer b', 'dispose b', 'answer b']);
  third.dispose();
});

test('the first view closing leaves the shared attachment to the others', () => {
  const { session } = fakeSession(fakeKernel('a'));
  const { log, answer } = recorder();
  const first = shareDevice(session, answer);
  const second = shareDevice(session, answer);
  first.dispose();
  assert.equal(second.isDisposed, false);
  assert.deepEqual(log, ['answer a']);
  second.dispose();
  assert.deepEqual(log, ['answer a', 'dispose a']);
});

test('a shared attachment ends with its session context', () => {
  const { session, dispose } = fakeSession(fakeKernel('a'));
  const { log, answer } = recorder();
  const first = shareDevice(session, answer);
  const second = shareDevice(session, answer);
  dispose();
  assert.equal(first.isDisposed, true);
  assert.equal(second.isDisposed, true);
  assert.deepEqual(log, ['answer a', 'dispose a']);
  // Releasing afterwards is harmless.
  first.dispose();
  second.dispose();
  assert.deepEqual(log, ['answer a', 'dispose a']);
});
