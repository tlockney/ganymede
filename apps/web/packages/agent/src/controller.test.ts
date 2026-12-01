// @vitest-environment node
import 'fake-indexeddb/auto';
import { YNotebook } from '@jupyter/ydoc';
import type { Kernel, KernelMessage } from '@jupyterlab/services';
import { createModels } from '@earendil-works/pi-ai/models';
import {
  fauxAssistantMessage,
  fauxProvider,
  fauxText,
  fauxToolCall,
} from '@earendil-works/pi-ai/providers/faux';
import {
  AssistantEntry,
  MemoryStorage,
  type EntryRecord,
  type LiveState,
  type Storage,
} from '@earendil-works/pi-durable';
import { IndexedDbStorage } from '@earendil-works/pi-durable/storage/indexeddb';
import { describe, expect, it, vi } from 'vitest';
import {
  AgentSessionController,
  agentStorageName,
  buildMessages,
  normalizeToolSlotStatus,
} from './controller';
import { AGENT_CELL_METADATA_KEY, DEFAULT_SETTINGS, type AgentSettings } from './settings';
import type { AgentSnapshot } from './types';
import type { Contents } from '@jupyterlab/services';

function call(name: string, args: Parameters<typeof fauxToolCall>[1]) {
  return fauxAssistantMessage(fauxToolCall(name, args), { stopReason: 'toolUse' });
}

function fakeKernel(options: { hang?: boolean } = {}) {
  const ran: string[] = [];
  const interrupted = vi.fn(async () => {});
  const kernel = {
    requestExecute(content: { code: string }) {
      ran.push(content.code);
      const future: {
        onIOPub?: (msg: KernelMessage.IIOPubMessage) => void;
        done: Promise<unknown>;
      } = {
        done: options.hang
          ? new Promise(() => {})
          : Promise.resolve().then(() => {
              future.onIOPub?.({
                header: { msg_type: 'stream' },
                content: { name: 'stdout', text: `ran: ${content.code}\n` },
              } as unknown as KernelMessage.IIOPubMessage);
              return { content: { status: 'ok' } };
            }),
      };
      return future;
    },
    interrupt: interrupted,
  };
  return { kernel: kernel as unknown as Kernel.IKernelConnection, ran, interrupted };
}

function settingsHarness(initial: Partial<AgentSettings> = {}) {
  let current: AgentSettings = { ...DEFAULT_SETTINGS, enabled: true, ...initial };
  const listeners = new Set<() => void>();
  return {
    source: {
      load: () => current,
      onChange: (fn: () => void) => {
        listeners.add(fn);
        return () => listeners.delete(fn);
      },
    },
    update(patch: Partial<AgentSettings>) {
      current = { ...current, ...patch };
      for (const fn of [...listeners]) fn();
    },
  };
}

function fauxEnv() {
  const faux = fauxProvider();
  const models = createModels();
  models.setProvider(faux.provider);
  const model = faux.getModel();
  return {
    faux,
    createModels: () => models,
    modelRef: () => ({ provider: model.provider, modelId: model.id }),
  };
}

describe('AgentSessionController', () => {
  it('produces deterministic short IndexedDB names per storage key', () => {
    const a = agentStorageName('ganymede:moons/Io.ipynb');
    const b = agentStorageName('ganymede:moons/Europa.ipynb');
    expect(a).toMatch(/^ganymede-agent:[0-9a-f]{16}$/);
    expect(a).toBe(agentStorageName('ganymede:moons/Io.ipynb'));
    expect(a).not.toBe(b);
  });

  it('stays idle without opening storage while disabled, then opens when enabled in Settings', async () => {
    const notebook = YNotebook.create();
    const { faux, createModels: buildModels, modelRef } = fauxEnv();
    const openStorage = vi.fn(async () => new MemoryStorage());
    const settings = settingsHarness({ enabled: false });

    const controller = new AgentSessionController({
      storageKey: 'test:disabled',
      target: { notebook: () => notebook, kernel: () => null },
      openStorage,
      createModels: buildModels,
      modelRef,
      settingsSource: settings.source,
    });

    expect(controller.snapshot.enabled).toBe(false);
    await controller.ready();
    expect(openStorage).not.toHaveBeenCalled();

    await controller.send('Hello');
    expect(controller.snapshot.status).toBe('error');
    expect(controller.snapshot.error).toMatch(/Settings/i);

    // Turning on in Settings opens the session and clears the error.
    faux.setResponses([fauxAssistantMessage(fauxText('Hello back!'))]);
    settings.update({ enabled: true });
    await expect.poll(() => openStorage.mock.calls.length).toBe(1);
    expect(controller.snapshot.enabled).toBe(true);

    await controller.send('Hi');
    await expect
      .poll(() => controller.snapshot.status === 'idle' && controller.snapshot.messages.length >= 2)
      .toBe(true);
    expect(controller.snapshot.messages.map(m => [m.role, m.text])).toEqual([
      ['user', 'Hi'],
      ['assistant', 'Hello back!'],
    ]);

    // Turning back off tears down and clears snapshot messages.
    settings.update({ enabled: false });
    await expect.poll(() => controller.snapshot.enabled).toBe(false);
    expect(controller.snapshot.messages).toEqual([]);
    await controller.dispose();
  });

  it('handles edit proposals (accept & reject) and per-session approvals', async () => {
    const notebook = YNotebook.create();
    notebook.insertCell(0, { cell_type: 'code', source: 'const x = 1;' });
    const { kernel, ran } = fakeKernel();
    const { faux, createModels: buildModels, modelRef } = fauxEnv();
    const settings = settingsHarness({ enabled: true });

    faux.setResponses([
      call('notebook_edit', { op: 'replace', index: 0, source: 'const x = 42;' }),
      call('notebook_edit', { op: 'delete', index: 0 }),
      call('kernel_execute', { code: 'console.log(x)' }),
      call('kernel_execute', { code: 'console.log(x + 1)' }),
      fauxAssistantMessage(fauxText('Updated x and ran both cells.')),
    ]);

    const seen: AgentSnapshot[] = [];
    const controller = new AgentSessionController({
      storageKey: 'test:proposals-approvals',
      target: { notebook: () => notebook, kernel: () => kernel },
      openStorage: async () => new MemoryStorage(),
      createModels: buildModels,
      modelRef,
      settingsSource: settings.source,
    });
    controller.subscribe(snap => seen.push(snap));

    await controller.send('Update x to 42 and run it');

    // First edit proposal: accept replace.
    await expect.poll(() => controller.snapshot.pendingEdits.length).toBe(1);
    const edit1 = controller.snapshot.pendingEdits[0]!;
    expect(edit1).toMatchObject({
      op: 'replace',
      index: 0,
      originalSource: 'const x = 1;',
      proposedSource: 'const x = 42;',
    });
    expect(notebook.cells[0]!.getSource()).toBe('const x = 1;');
    expect(controller.resolveEdit(edit1.id, 'accept')).toBe(true);

    // Second edit proposal: reject delete.
    await expect.poll(() => controller.snapshot.pendingEdits.length).toBe(1);
    const edit2 = controller.snapshot.pendingEdits[0]!;
    expect(edit2.op).toBe('delete');
    expect(controller.resolveEdit(edit2.id, 'reject')).toBe(true);

    // First kernel_execute prompts; allow_session lets the second run without prompting!
    await expect.poll(() => controller.snapshot.pendingApproval !== null).toBe(true);
    const approval = controller.snapshot.pendingApproval!;
    expect(approval.toolName).toBe('kernel_execute');
    expect(approval.summary).toBe('console.log(x)');
    expect(controller.resolveApproval(approval.id, 'allow_session')).toBe(true);
    expect(controller.snapshot.sessionAllowed).toBe(true);

    await expect
      .poll(
        () =>
          controller.snapshot.status === 'idle' &&
          controller.snapshot.messages.at(-1)?.text === 'Updated x and ran both cells.',
      )
      .toBe(true);

    expect(notebook.cells).toHaveLength(1);
    expect(notebook.cells[0]!.getSource()).toBe('const x = 42;');
    expect(notebook.cells[0]!.getMetadata(AGENT_CELL_METADATA_KEY)).toBe(true);
    expect(ran).toEqual(['console.log(x)', 'console.log(x + 1)']);
    expect(seen.length).toBeGreaterThan(0);

    // Reset clears transcript and per-session approval.
    await controller.reset();
    expect(controller.snapshot.messages).toEqual([]);
    expect(controller.snapshot.sessionAllowed).toBe(false);
    expect(controller.snapshot.status).toBe('idle');

    await controller.dispose();
  });

  it('aborts an active run and clears pending approval on stop()', async () => {
    const notebook = YNotebook.create();
    const { kernel, ran } = fakeKernel();
    const { faux, createModels: buildModels, modelRef } = fauxEnv();
    const settings = settingsHarness({ enabled: true });

    faux.setResponses([
      call('kernel_execute', { code: 'slow()' }),
      fauxAssistantMessage(fauxText('Never reached')),
    ]);

    const controller = new AgentSessionController({
      storageKey: 'test:stop',
      target: { notebook: () => notebook, kernel: () => kernel },
      openStorage: async () => new MemoryStorage(),
      createModels: buildModels,
      modelRef,
      settingsSource: settings.source,
    });

    await controller.send('Run slow');
    await expect.poll(() => controller.snapshot.pendingApproval !== null).toBe(true);
    await controller.stop();

    await expect.poll(() => controller.snapshot.status).toBe('idle');
    expect(controller.snapshot.pendingApproval).toBeNull();
    expect(controller.snapshot.error).toBeUndefined();
    expect(ran).toEqual([]);
    await controller.dispose();
  });

  it('resumes an interrupted run from IndexedDB when reopened', async () => {
    const dbName = `ganymede-agent-test-${Math.random().toString(36).slice(2)}`;
    const notebook = YNotebook.create();
    notebook.insertCell(0, { cell_type: 'code', source: 'const x = 1;' });
    const stuck = fakeKernel({ hang: true });
    const env1 = fauxEnv();
    env1.faux.setResponses([
      call('notebook_edit', { op: 'insert', index: 1, source: 'slow()' }),
      call('kernel_execute', { code: 'slow()' }),
    ]);

    const first = new AgentSessionController({
      storageKey: dbName,
      target: { notebook: () => notebook, kernel: () => stuck.kernel },
      openStorage: () => IndexedDbStorage.open(dbName),
      createModels: env1.createModels,
      modelRef: env1.modelRef,
      settingsSource: settingsHarness({ enabled: true }).source,
      proposeEdits: false,
    });

    await first.send('Insert and run slow');
    await expect.poll(() => first.snapshot.pendingApproval !== null).toBe(true);
    first.resolveApproval(first.snapshot.pendingApproval!.id, 'allow_once');
    await expect.poll(() => stuck.ran.length).toBe(1);
    // Drop `first` without disposing (simulates a page crash mid-execution).

    const env2 = fauxEnv();
    env2.faux.setResponses([fauxAssistantMessage(fauxText('Recovered after reload.'))]);
    const fresh = fakeKernel();
    const second = new AgentSessionController({
      storageKey: dbName,
      target: { notebook: () => notebook, kernel: () => fresh.kernel },
      openStorage: () => IndexedDbStorage.open(dbName),
      createModels: env2.createModels,
      modelRef: env2.modelRef,
      settingsSource: settingsHarness({ enabled: true }).source,
      proposeEdits: false,
    });

    await second.ready();
    await expect
      .poll(
        () =>
          second.snapshot.status === 'idle' &&
          second.snapshot.messages.some(m => m.text === 'Recovered after reload.'),
      )
      .toBe(true);

    // Non-replay-safe kernel_execute was NOT re-run; its interrupted tool result was recorded.
    expect(fresh.ran).toEqual([]);
    const toolCalls = second.snapshot.messages.flatMap(m => m.toolCalls ?? []);
    const kernelCall = toolCalls.find(tc => tc.name === 'kernel_execute');
    expect(kernelCall?.isError).toBe(true);
    expect(kernelCall?.output).toMatch(/interrupt/i);
    await second.dispose();
  });

  it('serializes teardown and preserves live state across a rapid disable→re-enable race', async () => {
    const dbName = `ganymede-agent-disable-reenable-${Math.random().toString(36).slice(2)}`;
    const notebook = YNotebook.create();
    const { kernel, ran } = fakeKernel();
    const { faux, createModels: buildModels, modelRef } = fauxEnv();
    const settings = settingsHarness({ enabled: true });

    let signalFirstCloseEntered!: () => void;
    const firstCloseEntered = new Promise<void>(resolve => {
      signalFirstCloseEntered = resolve;
    });
    let releaseFirstClose!: () => void;
    const firstCloseGate = new Promise<void>(resolve => {
      releaseFirstClose = resolve;
    });
    let openCount = 0;

    const openStorage = async (): Promise<Storage> => {
      openCount += 1;
      const inner = await IndexedDbStorage.open(dbName);
      if (openCount === 1) {
        const originalClose = inner.close.bind(inner);
        inner.close = async ctx => {
          signalFirstCloseEntered();
          await firstCloseGate;
          return originalClose(ctx);
        };
      }
      return inner;
    };

    faux.setResponses([
      call('kernel_execute', { code: 'x = 1' }),
      fauxAssistantMessage(fauxText('First reply')),
      call('kernel_execute', { code: 'x = 2' }),
      fauxAssistantMessage(fauxText('Second reply after quick re-enable')),
    ]);

    const controller = new AgentSessionController({
      storageKey: dbName,
      target: { notebook: () => notebook, kernel: () => kernel },
      openStorage,
      createModels: buildModels,
      modelRef,
      settingsSource: settings.source,
    });

    await controller.send('Turn 1');
    await expect.poll(() => controller.snapshot.pendingApproval !== null).toBe(true);
    controller.resolveApproval(controller.snapshot.pendingApproval!.id, 'allow_session');
    await expect
      .poll(
        () =>
          controller.snapshot.status === 'idle' &&
          controller.snapshot.messages.some(m => m.text === 'First reply'),
      )
      .toBe(true);
    expect(controller.snapshot.sessionAllowed).toBe(true);

    // Disable (pauses inside first storage.close()), then immediately re-enable before close finishes.
    settings.update({ enabled: false });
    await firstCloseEntered;

    const snapshotsAfterReenable: AgentSnapshot[] = [];
    const unsubscribe = controller.subscribe(snap => {
      snapshotsAfterReenable.push(snap);
    });

    settings.update({ enabled: true });
    // Calling ready() directly while teardown is still in flight exercises ensureOpen()'s tearingDown guard.
    const readyPromise = controller.ready();
    for (let i = 0; i < 6; i++) await Promise.resolve();
    // Second storage handle MUST NOT open until the first teardown finishes closing.
    expect(openCount).toBe(1);

    releaseFirstClose();
    await readyPromise;
    await expect
      .poll(
        () => openCount === 2 && controller.snapshot.messages.some(m => m.text === 'First reply'),
      )
      .toBe(true);

    // Stale disable teardown must NOT have wiped messages or sessionAllowed.
    expect(controller.snapshot.enabled).toBe(true);
    expect(controller.snapshot.sessionAllowed).toBe(true);
    expect(snapshotsAfterReenable.some(s => s.enabled && s.messages.length === 0)).toBe(false);

    // Turn 2's kernel_execute must succeed without re-prompting because sessionAllowed survived.
    await controller.send('Turn 2');
    await expect
      .poll(
        () =>
          controller.snapshot.status === 'idle' &&
          controller.snapshot.messages.some(m => m.text === 'Second reply after quick re-enable'),
      )
      .toBe(true);

    unsubscribe();
    expect(controller.snapshot.pendingApproval).toBeNull();
    expect(controller.snapshot.sessionAllowed).toBe(true);
    expect(ran).toEqual(['x = 1', 'x = 2']);
    expect(controller.snapshot.messages.map(m => m.text).filter(Boolean)).toEqual([
      'Turn 1',
      'First reply',
      'Turn 2',
      'Second reply after quick re-enable',
    ]);
    await controller.dispose();
  });

  it('ignores a superseded enable emitted during disable→enable→disable while tearing down', async () => {
    const dbName = `ganymede-agent-disable-enable-disable-${Math.random().toString(36).slice(2)}`;
    const notebook = YNotebook.create();
    const { faux, createModels: buildModels, modelRef } = fauxEnv();
    const settings = settingsHarness({ enabled: true });

    let signalFirstCloseEntered!: () => void;
    const firstCloseEntered = new Promise<void>(resolve => {
      signalFirstCloseEntered = resolve;
    });
    let releaseFirstClose!: () => void;
    const firstCloseGate = new Promise<void>(resolve => {
      releaseFirstClose = resolve;
    });
    let openCount = 0;

    const openStorage = async (): Promise<Storage> => {
      openCount += 1;
      const inner = await IndexedDbStorage.open(dbName);
      if (openCount === 1) {
        const originalClose = inner.close.bind(inner);
        inner.close = async ctx => {
          signalFirstCloseEntered();
          await firstCloseGate;
          return originalClose(ctx);
        };
      }
      return inner;
    };

    faux.setResponses([fauxAssistantMessage(fauxText('First reply'))]);

    const controller = new AgentSessionController({
      storageKey: dbName,
      target: { notebook: () => notebook, kernel: () => null },
      openStorage,
      createModels: buildModels,
      modelRef,
      settingsSource: settings.source,
    });

    await controller.send('Turn 1');
    await expect
      .poll(() => controller.snapshot.messages.some(m => m.text === 'First reply'))
      .toBe(true);

    settings.update({ enabled: false });
    await firstCloseEntered;

    const emitted: AgentSnapshot[] = [];
    const unsubscribe = controller.subscribe(snap => emitted.push(snap));

    // Flip enable→disable while teardown is still blocked: the superseded enable
    // must wait on tearingDown rather than emitting enabled: true or reopening.
    settings.update({ enabled: true });
    settings.update({ enabled: false });
    releaseFirstClose();

    await expect
      .poll(() => !controller.snapshot.enabled && controller.snapshot.messages.length === 0)
      .toBe(true);

    unsubscribe();
    expect(emitted.some(s => s.enabled)).toBe(false);
    expect(openCount).toBe(1);
    await controller.dispose();
  });

  it('awaits an in-flight opening in stop() and aborts a resumed run cleanly', async () => {
    const dbName = `ganymede-agent-stop-race-${Math.random().toString(36).slice(2)}`;
    const notebook = YNotebook.create();
    const stuck = fakeKernel({ hang: true });
    const env1 = fauxEnv();
    env1.faux.setResponses([call('kernel_execute', { code: 'hang()' })]);

    const first = new AgentSessionController({
      storageKey: dbName,
      target: { notebook: () => notebook, kernel: () => stuck.kernel },
      openStorage: () => IndexedDbStorage.open(dbName),
      createModels: env1.createModels,
      modelRef: env1.modelRef,
      settingsSource: settingsHarness({ enabled: true }).source,
      proposeEdits: false,
    });
    await first.send('Hang');
    await expect.poll(() => first.snapshot.pendingApproval !== null).toBe(true);
    first.resolveApproval(first.snapshot.pendingApproval!.id, 'allow_once');
    await expect.poll(() => stuck.ran.length).toBe(1);

    // Reopen with a gated openStorage and call stop() while opening is still in flight.
    let releaseOpen!: () => void;
    const openGate = new Promise<void>(resolve => {
      releaseOpen = resolve;
    });
    const env2 = fauxEnv();
    // If stop() didn't abort the resumed run, the model would ask to run another tool.
    env2.faux.setResponses([
      call('kernel_execute', { code: 'should_not_run()' }),
      fauxAssistantMessage(fauxText('Should not reach')),
    ]);
    const fresh = fakeKernel();
    const second = new AgentSessionController({
      storageKey: dbName,
      target: { notebook: () => notebook, kernel: () => fresh.kernel },
      openStorage: async () => {
        await openGate;
        return IndexedDbStorage.open(dbName);
      },
      createModels: env2.createModels,
      modelRef: env2.modelRef,
      settingsSource: settingsHarness({ enabled: true }).source,
      proposeEdits: false,
    });

    const readyPromise = second.ready();
    const stopPromise = second.stop();
    releaseOpen();
    await Promise.all([readyPromise, stopPromise]);

    await expect.poll(() => second.snapshot.status).toBe('idle');
    expect(second.snapshot.pendingApproval).toBeNull();
    expect(fresh.ran).toEqual([]);
    await second.dispose();
  });

  it('opens storage on reset() before send() so old IndexedDB history is cleared', async () => {
    const dbName = `ganymede-agent-reset-before-open-${Math.random().toString(36).slice(2)}`;
    const notebook = YNotebook.create();
    const env1 = fauxEnv();
    env1.faux.setResponses([fauxAssistantMessage(fauxText('Old answer'))]);

    const first = new AgentSessionController({
      storageKey: dbName,
      target: { notebook: () => notebook, kernel: () => null },
      openStorage: () => IndexedDbStorage.open(dbName),
      createModels: env1.createModels,
      modelRef: env1.modelRef,
      settingsSource: settingsHarness({ enabled: true }).source,
    });
    await first.send('Old question');
    await expect.poll(() => first.snapshot.messages.some(m => m.text === 'Old answer')).toBe(true);
    await first.dispose();

    // Fresh controller: click New (reset) BEFORE calling ready() or send().
    const env2 = fauxEnv();
    env2.faux.setResponses([fauxAssistantMessage(fauxText('Fresh answer'))]);
    const second = new AgentSessionController({
      storageKey: dbName,
      target: { notebook: () => notebook, kernel: () => null },
      openStorage: () => IndexedDbStorage.open(dbName),
      createModels: env2.createModels,
      modelRef: env2.modelRef,
      settingsSource: settingsHarness({ enabled: true }).source,
    });
    await second.reset();
    expect(second.snapshot.messages).toEqual([]);

    await second.send('Fresh question');
    await expect
      .poll(
        () =>
          second.snapshot.status === 'idle' &&
          second.snapshot.messages.some(m => m.text === 'Fresh answer'),
      )
      .toBe(true);
    expect(second.snapshot.messages.map(m => m.text)).toEqual(['Fresh question', 'Fresh answer']);
    await second.dispose();
  });

  it('reconfigures provider and model live on an already-open session', async () => {
    const notebook = YNotebook.create();
    const seenModels: string[] = [];
    const fauxA = fauxProvider({
      provider: 'anthropic',
      models: [{ id: 'claude-sonnet-5-5' }],
    });
    const fauxB = fauxProvider({
      provider: 'openai',
      models: [{ id: 'gpt-5.5' }],
    });
    fauxA.setResponses([
      (_ctx, _opts, _state, model) => {
        seenModels.push(`${model.provider}:${model.id}`);
        return fauxAssistantMessage(fauxText('From Anthropic'));
      },
      (_ctx, _opts, _state, model) => {
        seenModels.push(`${model.provider}:${model.id}`);
        return fauxAssistantMessage(fauxText('Still Anthropic'));
      },
    ]);
    fauxB.setResponses([
      (_ctx, _opts, _state, model) => {
        seenModels.push(`${model.provider}:${model.id}`);
        return fauxAssistantMessage(fauxText('From OpenAI'));
      },
    ]);

    const models = createModels();
    models.setProvider(fauxA.provider);
    models.setProvider(fauxB.provider);

    const settings = settingsHarness({
      enabled: true,
      provider: 'anthropic',
      model: 'claude-sonnet-5-5',
    });

    const controller = new AgentSessionController({
      storageKey: 'test:live-reconfigure',
      target: { notebook: () => notebook, kernel: () => null },
      openStorage: async () => new MemoryStorage(),
      // Both providers stay registered in the same Models registry so only
      // `root.configure({ model })` can switch which model handles turn 2.
      createModels: () => models,
      modelRef: s => ({ provider: s.provider, modelId: s.model }),
      settingsSource: settings.source,
    });

    await controller.ready();
    expect(controller.snapshot.modelLabel).toBe('Anthropic · claude-sonnet-5-5');

    await controller.send('Hello A');
    await expect
      .poll(() => controller.snapshot.messages.some(m => m.text === 'From Anthropic'))
      .toBe(true);

    // Switch provider + model live while session is open.
    settings.update({ provider: 'openai', model: 'gpt-5.5' });
    await expect.poll(() => controller.snapshot.modelLabel).toBe('OpenAI · gpt-5.5');

    await controller.send('Hello B');
    await expect
      .poll(
        () =>
          controller.snapshot.status === 'idle' &&
          controller.snapshot.messages.some(m => m.text === 'Hello B') &&
          seenModels.length === 2,
      )
      .toBe(true);

    expect(seenModels).toEqual(['anthropic:claude-sonnet-5-5', 'openai:gpt-5.5']);
    expect(controller.snapshot.messages.some(m => m.text === 'From OpenAI')).toBe(true);
    await controller.dispose();
  });

  it('re-applies model settings switched while ensureOpen() is awaiting root.watch()', async () => {
    const notebook = YNotebook.create();
    const seenModels: string[] = [];
    const fauxA = fauxProvider({
      provider: 'anthropic',
      models: [{ id: 'claude-sonnet-5-5' }],
    });
    const fauxB = fauxProvider({
      provider: 'openai',
      models: [{ id: 'gpt-5.5' }],
    });
    fauxA.setResponses([
      (_ctx, _opts, _state, model) => {
        seenModels.push(`${model.provider}:${model.id}`);
        return fauxAssistantMessage(fauxText('From Anthropic'));
      },
    ]);
    fauxB.setResponses([
      (_ctx, _opts, _state, model) => {
        seenModels.push(`${model.provider}:${model.id}`);
        return fauxAssistantMessage(fauxText('From OpenAI'));
      },
    ]);

    const models = createModels();
    models.setProvider(fauxA.provider);
    models.setProvider(fauxB.provider);

    let signalWatchEntered!: () => void;
    const watchEntered = new Promise<void>(resolve => {
      signalWatchEntered = resolve;
    });
    let releaseWatch!: () => void;
    const watchGate = new Promise<void>(resolve => {
      releaseWatch = resolve;
    });

    const settings = settingsHarness({
      enabled: true,
      provider: 'anthropic',
      model: 'claude-sonnet-5-5',
    });

    const controller = new AgentSessionController({
      storageKey: 'test:watch-configure-race',
      target: { notebook: () => notebook, kernel: () => null },
      openStorage: async () => {
        const inner = new MemoryStorage();
        const originalScanEntries = inner.scanEntries.bind(inner);
        let paused = false;
        inner.scanEntries = async (query, limit, cursor, ctx) => {
          if (!paused) {
            paused = true;
            signalWatchEntered();
            await watchGate;
          }
          return originalScanEntries(query, limit, cursor, ctx);
        };
        return inner;
      },
      createModels: () => models,
      modelRef: s => ({ provider: s.provider, modelId: s.model }),
      settingsSource: settings.source,
    });

    const readyPromise = controller.ready();
    // Wait until ensureOpen() has finished root.configure(anthropic) and is inside root.watch().
    await watchEntered;
    settings.update({ provider: 'openai', model: 'gpt-5.5' });
    releaseWatch();
    await readyPromise;

    await controller.send('Hello after watch race');
    await expect
      .poll(() => controller.snapshot.status === 'idle' && seenModels.length === 1)
      .toBe(true);

    expect(seenModels).toEqual(['openai:gpt-5.5']);
    expect(controller.snapshot.messages.some(m => m.text === 'From OpenAI')).toBe(true);
    await controller.dispose();
  });

  it('handles deny, file_write approval summary, and multi-approval queuing', async () => {
    const notebook = YNotebook.create();
    const { kernel, ran } = fakeKernel();
    const saved: string[] = [];
    const contents = {
      async get() {
        throw new Error('not found');
      },
      async save(path: string) {
        saved.push(path);
        return { path };
      },
    } as unknown as Contents.IManager;

    const { faux, createModels: buildModels, modelRef } = fauxEnv();
    faux.setResponses([
      call('kernel_execute', { code: 'bad()' }),
      call('file_write', { path: 'notes.txt', content: 'hello' }),
      call('kernel_execute', { code: 'good()' }),
      fauxAssistantMessage(fauxText('All handled.')),
    ]);

    const controller = new AgentSessionController({
      storageKey: 'test:deny-and-file-write',
      target: { notebook: () => notebook, kernel: () => kernel, contents: () => contents },
      openStorage: async () => new MemoryStorage(),
      createModels: buildModels,
      modelRef,
      settingsSource: settingsHarness({ enabled: true }).source,
    });

    await controller.send('Run tools');

    // First approval: deny kernel_execute.
    await expect.poll(() => controller.snapshot.pendingApproval?.toolName).toBe('kernel_execute');
    expect(controller.resolveApproval(controller.snapshot.pendingApproval!.id, 'deny')).toBe(true);

    // Second approval: file_write shows target path and length in summary -> allow_once.
    await expect.poll(() => controller.snapshot.pendingApproval?.toolName).toBe('file_write');
    expect(controller.snapshot.pendingApproval!.summary).toBe('notes.txt (5 chars)');
    expect(controller.resolveApproval(controller.snapshot.pendingApproval!.id, 'allow_once')).toBe(
      true,
    );

    // Third approval: still prompts after allow_once -> allow_once.
    await expect.poll(() => controller.snapshot.pendingApproval?.toolName).toBe('kernel_execute');
    expect(controller.resolveApproval(controller.snapshot.pendingApproval!.id, 'allow_once')).toBe(
      true,
    );

    await expect
      .poll(
        () =>
          controller.snapshot.status === 'idle' &&
          controller.snapshot.messages.some(m => m.text === 'All handled.'),
      )
      .toBe(true);

    expect(ran).toEqual(['good()']);
    expect(saved).toEqual(['notes.txt']);
    expect(controller.resolveApproval('non-existent-id', 'deny')).toBe(false);
    await controller.dispose();
  });

  it('auto-allows queued approvals when allow_session is chosen', async () => {
    const notebook = YNotebook.create();
    const controller = new AgentSessionController({
      storageKey: 'test:multi-approval-queue',
      target: { notebook: () => notebook, kernel: () => null },
      openStorage: async () => new MemoryStorage(),
      settingsSource: settingsHarness({ enabled: true }).source,
    });
    // Exercise the internal approval queue directly with two concurrent requests.
    const ask = (
      controller as unknown as {
        requestApproval: (
          call: { name: string; arguments: Record<string, unknown> },
          signal?: AbortSignal,
        ) => Promise<string>;
      }
    ).requestApproval.bind(controller);

    const p1 = ask({ name: 'kernel_execute', arguments: { code: 'a()' } });
    const p2 = ask({ name: 'shell_run', arguments: { command: 'ls' } });
    expect(controller.snapshot.pendingApproval?.summary).toBe('a()');

    // allow_session on the first resolves both queued approvals immediately.
    expect(
      controller.resolveApproval(controller.snapshot.pendingApproval!.id, 'allow_session'),
    ).toBe(true);
    expect(await Promise.all([p1, p2])).toEqual(['allow_session', 'allow_session']);
    expect(controller.snapshot.pendingApproval).toBeNull();
    expect(controller.snapshot.sessionAllowed).toBe(true);
    await controller.dispose();
  });

  it('normalizes waiting and sleeping Pi Durable tool slot states to running', () => {
    expect(normalizeToolSlotStatus('pending')).toBe('pending');
    expect(normalizeToolSlotStatus('running')).toBe('running');
    expect(normalizeToolSlotStatus('waiting')).toBe('running');
    expect(normalizeToolSlotStatus('sleeping')).toBe('running');
    expect(normalizeToolSlotStatus('done')).toBe('done');

    const assistantRecord = {
      id: 1,
      kind: AssistantEntry.kind,
      model: [
        {
          role: 'assistant',
          content: [
            { type: 'toolCall', id: 'tc-wait', name: 'shell_run', arguments: { command: 'ls' } },
            { type: 'toolCall', id: 'tc-sleep', name: 'kernel_execute', arguments: { code: '1' } },
          ],
          timestamp: 1000,
        },
      ],
    } as unknown as EntryRecord;

    const live = {
      tools: [
        { callId: 'tc-wait', status: 'waiting', output: 'waiting output' },
        { callId: 'tc-sleep', status: 'sleeping' },
      ],
    } as unknown as LiveState;

    const messages = buildMessages([assistantRecord], live);
    expect(messages).toHaveLength(1);
    expect(messages[0]!.toolCalls).toEqual([
      {
        id: 'tc-wait',
        name: 'shell_run',
        arguments: { command: 'ls' },
        status: 'running',
        output: 'waiting output',
      },
      {
        id: 'tc-sleep',
        name: 'kernel_execute',
        arguments: { code: '1' },
        status: 'running',
      },
    ]);
  });
});
