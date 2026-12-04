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
  ToolResultEntry,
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
import { notebookKernelLanguage } from './tools';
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

  it('gives the session reference_read over the pages it is passed (#1158)', async () => {
    const notebook = YNotebook.create();
    const { faux, createModels: buildModels, modelRef } = fauxEnv();
    const settings = settingsHarness({ enabled: true });
    faux.setResponses([
      call('reference_read', { page: 'jupyter', entry: 'table' }),
      fauxAssistantMessage(fauxText('Read it.')),
    ]);

    const controller = new AgentSessionController({
      storageKey: 'test:reference',
      target: { notebook: () => notebook, kernel: () => null },
      openStorage: async () => new MemoryStorage(),
      createModels: buildModels,
      modelRef,
      settingsSource: settings.source,
      reference: [
        {
          id: 'jupyter',
          title: 'jupyter reference',
          packageName: '@tlockney/cdp-kernel',
          packageVersion: '0.18.0',
          markdown: '# jupyter\n\n## `jupyter.table(value)`\n\nShow rows and columns.\n',
        },
      ],
    });

    await controller.send('How do tables work?');
    await expect.poll(() => controller.snapshot.status === 'idle').toBe(true);
    const calls = controller.snapshot.messages.flatMap(message => message.toolCalls ?? []);
    const read = calls.find(tc => tc.name === 'reference_read');
    expect(read?.output).toContain('Show rows and columns.');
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

  it('stops a Run in kernel call whose kernel never answers kernel_info (#1146)', async () => {
    const notebook = YNotebook.create();
    notebook.setMetadata('language_info', { name: 'python' });
    const { kernel, ran } = fakeKernel();
    // A kernel that is still starting, or died before replying: `info` never settles.
    Object.assign(kernel, { info: new Promise(() => {}) });
    const { faux, createModels: buildModels, modelRef } = fauxEnv();
    const settings = settingsHarness({ enabled: true, approvalMode: 'notebook' });

    faux.setResponses([
      call('kernel_execute', { code: 'slow()' }),
      fauxAssistantMessage(fauxText('Never reached')),
    ]);

    const controller = new AgentSessionController({
      storageKey: 'test:stop-kernel-info',
      target: { notebook: () => notebook, kernel: () => kernel },
      openStorage: async () => new MemoryStorage(),
      createModels: buildModels,
      modelRef,
      settingsSource: settings.source,
    });

    await controller.send('Run slow');
    await expect
      .poll(() =>
        controller.snapshot.messages.some(m => m.toolCalls?.some(tc => tc.status === 'running')),
      )
      .toBe(true);
    // Stop ends the wait for kernel_info at once, not after KERNEL_INFO_WAIT_MS.
    const started = Date.now();
    await controller.stop();
    expect(Date.now() - started).toBeLessThan(1000);

    await expect.poll(() => controller.snapshot.status).toBe('idle');
    // Stopped while waiting for kernel_info, before any code ran.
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

  it('shows where notebook_publish will write the page on its approval card', async () => {
    const notebook = YNotebook.create();
    const { kernel } = fakeKernel();
    const { faux, createModels: buildModels, modelRef } = fauxEnv();
    faux.setResponses([
      call('notebook_publish', { code: 'shown', byline: 'Ada' }),
      fauxAssistantMessage(fauxText('Not published.')),
    ]);

    const controller = new AgentSessionController({
      storageKey: 'test:publish-summary',
      target: {
        notebook: () => notebook,
        kernel: () => kernel,
        contents: () => ({}) as unknown as Contents.IManager,
        notebookPath: () => 'work/reports/Sales.ipynb',
        workspaceRoot: () => 'work',
        publishPage: async () => '<html></html>',
      },
      openStorage: async () => new MemoryStorage(),
      createModels: buildModels,
      modelRef,
      settingsSource: settingsHarness({ enabled: true }).source,
    });

    await controller.send('Publish it');
    await expect.poll(() => controller.snapshot.pendingApproval?.toolName).toBe('notebook_publish');
    expect(controller.snapshot.pendingApproval!.summary).toBe(
      'Write: reports/published/Sales.html\nCode: shown\nByline: Ada',
    );
    expect(controller.resolveApproval(controller.snapshot.pendingApproval!.id, 'deny')).toBe(true);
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

  it('auto-allows only matching-scope queued approvals when allow_session is chosen (#1121)', async () => {
    const notebook = YNotebook.create();
    notebook.insertCell(0, { cell_type: 'code', source: 'b()' });
    const controller = new AgentSessionController({
      storageKey: 'test:multi-approval-queue',
      target: { notebook: () => notebook, kernel: () => null },
      openStorage: async () => new MemoryStorage(),
      settingsSource: settingsHarness({ enabled: true }).source,
    });
    const ask = (
      controller as unknown as {
        requestApproval: (
          call: { name: string; arguments: Record<string, unknown> },
          signal?: AbortSignal,
        ) => Promise<string>;
      }
    ).requestApproval.bind(controller);

    const p1 = ask({ name: 'kernel_execute', arguments: { code: 'a()' } });
    const p2 = ask({ name: 'notebook_run_cells', arguments: { indices: [0] } });
    const p3 = ask({ name: 'shell_run', arguments: { command: 'ls' } });
    expect(controller.snapshot.pendingApproval?.summary).toBe('a()');

    // allow_session on kernel_execute drains notebook_run_cells (same kernel scope)
    // while leaving shell_run queued for explicit approval.
    expect(
      controller.resolveApproval(controller.snapshot.pendingApproval!.id, 'allow_session'),
    ).toBe(true);
    expect(await Promise.all([p1, p2])).toEqual(['allow_once', 'allow_once']);
    expect(controller.snapshot.pendingApproval?.toolName).toBe('shell_run');
    expect(controller.snapshot.sessionScopes).toEqual(['kernel']);
    expect(controller.snapshot.autoRunCount).toBe(1);
    expect(controller.snapshot.sessionAllowed).toBe(true);

    // Switching back to Ask clears session scopes without wiping the conversation.
    controller.setApprovalMode('ask');
    expect(controller.snapshot.sessionScopes).toEqual([]);
    expect(controller.snapshot.sessionAllowed).toBe(false);
    expect(controller.resolveApproval(controller.snapshot.pendingApproval!.id, 'deny')).toBe(true);
    expect(await p3).toBe('deny');
    await controller.dispose();
  });

  it('auto-applies edits and runs cells in notebook mode while still gating file_write (#1121)', async () => {
    const notebook = YNotebook.create();
    notebook.insertCell(0, { cell_type: 'code', source: 'const x = 1;' });
    const { kernel, ran } = fakeKernel();
    const { faux, createModels: buildModels, modelRef } = fauxEnv();
    const savedFiles: { path: string; content: string }[] = [];
    const contents = {
      save: vi.fn(async (path: string, model: { content: string }) => {
        savedFiles.push({ path, content: model.content });
        return {};
      }),
    } as unknown as Contents.IManager;

    faux.setResponses([
      call('notebook_edit', { op: 'replace', index: 0, source: 'const x = 42;' }),
      call('notebook_run_cells', { indices: [0] }),
      call('file_write', { path: 'notes.txt', content: 'hi' }),
      fauxAssistantMessage(fauxText('All done.')),
    ]);

    const controller = new AgentSessionController({
      storageKey: 'test:notebook-mode',
      target: {
        notebook: () => notebook,
        kernel: () => kernel,
        contents: () => contents,
        workspaceRoot: () => '',
      },
      openStorage: async () => new MemoryStorage(),
      createModels: buildModels,
      modelRef,
      settingsSource: settingsHarness({
        enabled: true,
        approvalMode: 'notebook',
        maxAutoRuns: 5,
      }).source,
    });

    await controller.send('Update, run, and write notes');
    // Edit and notebook_run_cells ran automatically; file_write stopped for approval.
    await expect.poll(() => controller.snapshot.pendingApproval?.toolName).toBe('file_write');
    expect(notebook.cells[0]!.getSource()).toBe('const x = 42;');
    expect(ran).toEqual(['const x = 42;']);
    expect(controller.snapshot.pendingEdits).toEqual([]);
    expect(controller.snapshot.approvalMode).toBe('notebook');
    expect(controller.snapshot.autoRunCount).toBe(1);
    expect(controller.snapshot.pendingApproval?.scope).toBe('file_write');

    controller.resolveApproval(controller.snapshot.pendingApproval!.id, 'allow_once');
    await expect.poll(() => controller.snapshot.status).toBe('idle');
    expect(savedFiles).toEqual([{ path: 'notes.txt', content: 'hi' }]);
    await controller.dispose();
  });

  it('trips the auto-run budget safety valve and resumes on Continue auto-run (#1121)', async () => {
    const notebook = YNotebook.create();
    const { kernel, ran } = fakeKernel();
    const { faux, createModels: buildModels, modelRef } = fauxEnv();

    faux.setResponses([
      call('kernel_execute', { code: 'step(1)' }),
      call('kernel_execute', { code: 'step(2)' }),
      call('kernel_execute', { code: 'step(3)' }),
      call('kernel_execute', { code: 'step(4)' }),
      fauxAssistantMessage(fauxText('Done 4 steps.')),
    ]);

    const controller = new AgentSessionController({
      storageKey: 'test:budget-valve',
      target: { notebook: () => notebook, kernel: () => kernel },
      openStorage: async () => new MemoryStorage(),
      createModels: buildModels,
      modelRef,
      settingsSource: settingsHarness({
        enabled: true,
        approvalMode: 'notebook',
        maxAutoRuns: 2,
      }).source,
    });

    await controller.send('Run 4 steps');
    await expect
      .poll(() => controller.snapshot.pendingApproval?.safetyValve?.reason)
      .toBe('budget_exceeded');
    expect(ran).toEqual(['step(1)', 'step(2)']);
    expect(controller.snapshot.pendingApproval?.safetyValve?.canContinueAuto).toBe(true);
    expect(controller.snapshot.autoRunCount).toBe(2);

    // Continue auto-run resets the per-turn budget so steps 3 and 4 finish automatically.
    controller.resolveApproval(controller.snapshot.pendingApproval!.id, 'allow_session');
    await expect.poll(() => controller.snapshot.status).toBe('idle');
    expect(ran).toEqual(['step(1)', 'step(2)', 'step(3)', 'step(4)']);
    await controller.dispose();
  });

  it('trips the consecutive-error circuit breaker after 3 failures and pauses auto-run (#1121)', async () => {
    const notebook = YNotebook.create();
    const ran: string[] = [];
    const failingKernel = {
      requestExecute(content: { code: string }) {
        ran.push(content.code);
        const failThis = content.code !== 'recover()';
        const future: {
          onIOPub?: (msg: KernelMessage.IIOPubMessage) => void;
          done: Promise<unknown>;
        } = {
          done: Promise.resolve().then(() => {
            future.onIOPub?.({
              header: { msg_type: failThis ? 'error' : 'stream' },
              content: failThis
                ? { ename: 'Error', evalue: 'nope' }
                : { name: 'stdout', text: 'ok' },
            } as unknown as KernelMessage.IIOPubMessage);
            return { content: { status: failThis ? 'error' : 'ok' } };
          }),
        };
        return future;
      },
    } as unknown as Kernel.IKernelConnection;
    const { faux, createModels: buildModels, modelRef } = fauxEnv();

    faux.setResponses([
      call('kernel_execute', { code: 'bad1()' }),
      call('kernel_execute', { code: 'bad2()' }),
      call('kernel_execute', { code: 'bad3()' }),
      call('kernel_execute', { code: 'recover()' }),
      fauxAssistantMessage(fauxText('Recovered.')),
    ]);

    const controller = new AgentSessionController({
      storageKey: 'test:error-valve',
      target: { notebook: () => notebook, kernel: () => failingKernel },
      openStorage: async () => new MemoryStorage(),
      createModels: buildModels,
      modelRef,
      settingsSource: settingsHarness({
        enabled: true,
        approvalMode: 'notebook',
        maxAutoRuns: 10,
      }).source,
    });

    await controller.send('Keep trying');
    await expect
      .poll(() => controller.snapshot.pendingApproval?.safetyValve?.reason)
      .toBe('consecutive_errors');
    expect(ran).toEqual(['bad1()', 'bad2()', 'bad3()']);

    controller.resolveApproval(controller.snapshot.pendingApproval!.id, 'allow_session');
    await expect.poll(() => controller.snapshot.status).toBe('idle');
    expect(ran).toEqual(['bad1()', 'bad2()', 'bad3()', 'recover()']);
    await controller.dispose();
  });

  it('pauses auto-run on untrusted notebooks and updates live via refreshTargetState (#1121)', async () => {
    const notebook = YNotebook.create();
    notebook.insertCell(0, { cell_type: 'code', source: 'x = 1' });
    const { kernel, ran } = fakeKernel();
    const { faux, createModels: buildModels, modelRef } = fauxEnv();
    let trusted = false;

    faux.setResponses([
      call('notebook_edit', { op: 'replace', index: 0, source: 'x = 2' }),
      call('kernel_execute', { code: 'x' }),
      fauxAssistantMessage(fauxText('Finished.')),
    ]);

    const controller = new AgentSessionController({
      storageKey: 'test:untrusted-valve',
      target: { notebook: () => notebook, kernel: () => kernel, trusted: () => trusted },
      openStorage: async () => new MemoryStorage(),
      createModels: buildModels,
      modelRef,
      settingsSource: settingsHarness({ enabled: true, approvalMode: 'notebook' }).source,
    });

    expect(controller.snapshot.untrustedNotebook).toBe(true);
    await controller.send('Edit and run');

    // Untrusted notebook forces manual edit proposal even in notebook auto mode.
    await expect.poll(() => controller.snapshot.pendingEdits.length).toBe(1);
    controller.resolveEdit(controller.snapshot.pendingEdits[0]!.id, 'accept');

    // Kernel run also pauses with untrusted_notebook hard safety valve.
    await expect
      .poll(() => controller.snapshot.pendingApproval?.safetyValve?.reason)
      .toBe('untrusted_notebook');
    expect(controller.snapshot.pendingApproval?.safetyValve?.canContinueAuto).toBe(false);

    // Trusting the notebook clears the untrusted indicator live.
    trusted = true;
    controller.refreshTargetState();
    expect(controller.snapshot.untrustedNotebook).toBeUndefined();

    controller.resolveApproval(controller.snapshot.pendingApproval!.id, 'allow_once');
    await expect.poll(() => controller.snapshot.status).toBe('idle');
    expect(ran).toEqual(['x']);
    await controller.dispose();
  });

  it('drains eligible pending approvals and edits when upgrading mode mid-session (#1121)', async () => {
    const notebook = YNotebook.create();
    notebook.insertCell(0, { cell_type: 'code', source: 'x = 1' });
    const { kernel, ran } = fakeKernel();
    const { faux, createModels: buildModels, modelRef } = fauxEnv();

    faux.setResponses([
      call('notebook_edit', { op: 'replace', index: 0, source: 'x = 9' }),
      call('kernel_execute', { code: 'x' }),
      fauxAssistantMessage(fauxText('Done.')),
    ]);

    const controller = new AgentSessionController({
      storageKey: 'test:mode-upgrade-drain',
      target: { notebook: () => notebook, kernel: () => kernel },
      openStorage: async () => new MemoryStorage(),
      createModels: buildModels,
      modelRef,
      settingsSource: settingsHarness({ enabled: true, approvalMode: 'ask' }).source,
    });

    await controller.send('Edit and run');
    await expect.poll(() => controller.snapshot.pendingEdits.length).toBe(1);

    // Upgrading from ask -> notebook accepts the queued edit and auto-runs the next kernel call.
    controller.setApprovalMode('notebook');
    await expect.poll(() => controller.snapshot.status).toBe('idle');
    expect(notebook.cells[0]!.getSource()).toBe('x = 9');
    expect(ran).toEqual(['x']);
    await controller.dispose();
  });

  it('does not reset safety valves or drain queued approvals/edits when clearing extra scopes (#1121)', async () => {
    const notebook = YNotebook.create();
    notebook.insertCell(0, { cell_type: 'code', source: 'x = 1' });
    const controller = new AgentSessionController({
      storageKey: 'test:clear-scopes-preserves-valve',
      target: { notebook: () => notebook, kernel: () => null },
      openStorage: async () => new MemoryStorage(),
      settingsSource: settingsHarness({
        enabled: true,
        approvalMode: 'notebook',
        maxAutoRuns: 2,
      }).source,
    });

    const internal = controller as unknown as {
      policy: {
        grantSessionScope(scope: 'shell'): void;
        recordAutoRun(): void;
        recordExecutionResult(ok: boolean): void;
      };
      requestApproval(call: {
        name: string;
        arguments: Record<string, unknown>;
        safetyValve?: { reason: string; message: string; canContinueAuto: boolean };
      }): Promise<string>;
      requestEdit(edit: {
        op: 'replace';
        index: number;
        cellType: 'code';
        originalSource: string;
        proposedSource: string;
      }): Promise<string>;
    };

    // Simulate notebook mode + extra shell scope + tripped budget & error safety valves.
    internal.policy.grantSessionScope('shell');
    internal.policy.recordAutoRun();
    internal.policy.recordAutoRun();
    internal.policy.recordExecutionResult(false);
    internal.policy.recordExecutionResult(false);
    internal.policy.recordExecutionResult(false);

    const approvalPromise = internal.requestApproval({
      name: 'kernel_execute',
      arguments: { code: 'danger()' },
      safetyValve: {
        reason: 'consecutive_errors',
        message: 'Safety valve: 3 executions failed in a row.',
        canContinueAuto: true,
      },
    });
    const editPromise = internal.requestEdit({
      op: 'replace',
      index: 0,
      cellType: 'code',
      originalSource: 'x = 1',
      proposedSource: 'x = 99',
    });

    expect(controller.snapshot.sessionScopes).toEqual(['shell']);
    expect(controller.snapshot.pendingApproval?.safetyValve?.reason).toBe('consecutive_errors');
    expect(controller.snapshot.pendingEdits).toHaveLength(1);

    // Clicking "Clear session approvals" sends the current mode ('notebook').
    // It must clear `shell` without resetting autoRunCount/errorStreak or draining the queues.
    controller.setApprovalMode('notebook');
    expect(controller.snapshot.approvalMode).toBe('notebook');
    expect(controller.snapshot.sessionScopes).toEqual([]);
    expect(controller.snapshot.autoRunCount).toBe(2);
    expect(controller.snapshot.pendingApproval?.safetyValve?.reason).toBe('consecutive_errors');
    expect(controller.snapshot.pendingEdits).toHaveLength(1);

    // Cleanly reject queued items before dispose.
    controller.resolveApproval(controller.snapshot.pendingApproval!.id, 'deny');
    controller.resolveEdit(controller.snapshot.pendingEdits[0]!.id, 'reject');
    expect(await approvalPromise).toBe('deny');
    expect(await editPromise).toBe('reject');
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

describe('kernel language recorded on tool calls (#1146)', () => {
  const assistantRecord = {
    id: 1,
    kind: AssistantEntry.kind,
    model: [
      {
        role: 'assistant',
        content: [
          { type: 'toolCall', id: 'tc-py', name: 'kernel_execute', arguments: { code: '1' } },
          { type: 'toolCall', id: 'tc-old', name: 'kernel_execute', arguments: { code: '2' } },
          { type: 'toolCall', id: 'tc-live', name: 'kernel_execute', arguments: { code: '3' } },
        ],
        timestamp: 1000,
      },
    ],
  } as unknown as EntryRecord;
  const result = (id: number, toolCallId: string, details?: unknown) =>
    ({
      id,
      kind: ToolResultEntry.kind,
      model: [
        {
          role: 'toolResult',
          toolCallId,
          toolName: 'kernel_execute',
          content: [{ type: 'text', text: 'ok' }],
          ...(details !== undefined ? { details } : {}),
          isError: false,
          timestamp: 1001,
        },
      ],
    }) as unknown as EntryRecord;

  it('takes each call language from its result or live slot details, and leaves older calls without one', () => {
    const live = {
      tools: [{ callId: 'tc-live', status: 'running', details: { kernelLanguage: 'typescript' } }],
    } as unknown as LiveState;
    const messages = buildMessages(
      [assistantRecord, result(2, 'tc-py', { kernelLanguage: 'python' }), result(3, 'tc-old')],
      live,
    );
    const calls = messages[0]!.toolCalls!;
    expect(calls[0]).toMatchObject({ id: 'tc-py', status: 'done', language: 'python' });
    expect(calls[1]).toMatchObject({ id: 'tc-old', status: 'done' });
    expect(calls[1]).not.toHaveProperty('language');
    expect(calls[2]).toMatchObject({ id: 'tc-live', status: 'running', language: 'typescript' });
  });

  it('ignores details that carry no language string', () => {
    const messages = buildMessages(
      [assistantRecord, result(2, 'tc-py', { kernelLanguage: 7 }), result(3, 'tc-old', ['python'])],
      undefined,
    );
    const calls = messages[0]!.toolCalls!;
    expect(calls[0]).not.toHaveProperty('language');
    expect(calls[1]).not.toHaveProperty('language');
    expect(calls[2]).not.toHaveProperty('language');
  });
});

describe('notebookKernelLanguage', () => {
  it('prefers language_info.name, then kernelspec.language, lowercased', () => {
    const notebook = YNotebook.create();
    notebook.setMetadata('language_info', { name: 'TypeScript' });
    notebook.setMetadata('kernelspec', { name: 'x', display_name: 'X', language: 'javascript' });
    expect(notebookKernelLanguage(notebook.metadata)).toBe('typescript');

    notebook.deleteMetadata('language_info');
    expect(notebookKernelLanguage(notebook.metadata)).toBe('javascript');

    notebook.deleteMetadata('kernelspec');
    expect(notebookKernelLanguage(notebook.metadata)).toBeUndefined();
    expect(notebookKernelLanguage(undefined)).toBeUndefined();
  });

  it('carries the notebook language in the controller snapshot', () => {
    const notebook = YNotebook.create();
    notebook.setMetadata('language_info', { name: 'Python' });
    const metadata = vi.spyOn(notebook, 'metadata', 'get');
    const settings = settingsHarness();
    const faux = fauxEnv();
    const controller = new AgentSessionController({
      storageKey: 'test:kernel-language',
      target: { notebook: () => notebook, kernel: () => null },
      openStorage: async () => new MemoryStorage(),
      createModels: faux.createModels,
      modelRef: faux.modelRef,
      settingsSource: settings.source,
    });
    expect(controller.snapshot.kernelLanguage).toBe('python');
    // The snapshot reads only the two keys; `.metadata` deep-copies the map.
    expect(metadata).not.toHaveBeenCalled();
  });
});
