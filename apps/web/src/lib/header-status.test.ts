import { describe, expect, it } from 'vitest';
import type { BackendConfig } from './backends';
import { hostOf, placeOf, shortStatusText, statusText, type StatusInput } from './header-status';

const base = (config: BackendConfig, over: Partial<StatusInput> = {}): StatusInput => ({
  place: placeOf(config),
  dirty: false,
  locked: false,
  kernelName: 'cdp-node',
  kernelDisplay: 'TypeScript',
  status: 'idle',
  ...over,
});

const BROWSER: BackendConfig = { kind: 'browser' };
const LOCAL: BackendConfig = { kind: 'ganymede', url: '', token: '' };
const REMOTE: BackendConfig = {
  kind: 'ganymede',
  url: 'https://lab.example.com:8888/x',
  token: 't',
};
const MACHINE: BackendConfig = {
  kind: 'ganymede',
  url: '',
  token: '',
  machine: 'm1',
  machineName: 'Studio Mac',
};

describe('statusText (#801)', () => {
  it('names the browser backend', () => {
    expect(statusText(base(BROWSER))).toBe('Saved in this browser · Runs here · TypeScript');
  });

  it('names the host of a Ganymede server', () => {
    expect(statusText(base(REMOTE))).toBe(
      'Saved on lab.example.com:8888 · Runs on lab.example.com:8888 · TypeScript',
    );
    expect(statusText(base(LOCAL))).toBe(
      'Saved on local server · Runs on local server · TypeScript',
    );
  });

  it('names a connected machine, or a fallback without its name', () => {
    expect(statusText(base(MACHINE))).toBe('Saved on Studio Mac · Runs on Studio Mac · TypeScript');
    expect(hostOf({ ...MACHINE, machineName: undefined })).toBe('connected machine');
  });

  it('runs kernels here when the page hosts them', () => {
    expect(statusText(base({ ...REMOTE, kernels: 'page' }))).toBe(
      'Saved on lab.example.com:8888 · Runs here · TypeScript',
    );
  });

  it('tells a page kernel from a server kernel when both are listed', () => {
    const both: BackendConfig = { ...LOCAL, kernels: 'both' };
    expect(statusText(base(both, { kernelName: 'cdp-browser', pageKernel: true }))).toBe(
      'Saved on local server · Runs here · TypeScript',
    );
    // The server's own spec of that name wins over the page's, and runs there.
    expect(statusText(base(both, { kernelName: 'cdp-browser' }))).toBe(
      'Saved on local server · Runs on local server · TypeScript',
    );
    expect(statusText(base(both, { kernelName: 'python3', kernelDisplay: 'Python 3' }))).toBe(
      'Saved on local server · Runs on local server · Python 3',
    );
    expect(statusText(base(both, { kernelName: undefined, kernelDisplay: undefined }))).toBe(
      'Saved on local server · No kernel',
    );
  });

  it('says Edited for unsaved edits, in place of the save part', () => {
    expect(statusText(base(BROWSER, { dirty: true }))).toBe('Edited · Runs here · TypeScript');
  });

  it('says Read-only when another Ganymede server owns the notebook (#839)', () => {
    expect(statusText(base(LOCAL, { readOnly: true }))).toBe(
      'Read-only · Runs on local server · TypeScript',
    );
    expect(shortStatusText(base(LOCAL, { readOnly: true }))).toBe(
      'Read-only · Runs on local server',
    );
  });

  it('says Locked when the file changed on disk, and Edited too when it was', () => {
    expect(statusText(base(BROWSER, { locked: true }))).toBe(
      'Locked: changed on disk · Runs here · TypeScript',
    );
    expect(statusText(base(BROWSER, { locked: true, dirty: true }))).toBe(
      'Edited · Locked: changed on disk · Runs here · TypeScript',
    );
  });

  describe('shortStatusText, the phone form', () => {
    const LONG: BackendConfig = {
      kind: 'ganymede',
      url: 'https://a-rather-long-hostname.lab.example.com:8888',
      token: '',
    };
    it('keeps the save state and where it runs, and drops the kernel', () => {
      expect(shortStatusText(base(BROWSER))).toBe('Saved · Runs here');
      expect(shortStatusText(base(LONG))).toBe(
        'Saved · Runs on a-rather-long-hostname.lab.example.com:8888',
      );
      expect(shortStatusText(base(MACHINE, { status: 'busy' }))).toBe('Saved · Runs on Studio Mac');
    });
    it('says Edited and Locked and Save needs attention', () => {
      expect(shortStatusText(base(BROWSER, { dirty: true }))).toBe('Edited · Runs here');
      expect(shortStatusText(base(BROWSER, { locked: true }))).toBe('Locked · Runs here');
      expect(shortStatusText(base(BROWSER, { locked: true, dirty: true }))).toBe(
        'Edited · Locked · Runs here',
      );
      expect(shortStatusText(base(BROWSER, { saveAttention: true }))).toBe(
        'Needs attention · Runs here',
      );
      expect(shortStatusText(base(BROWSER, { saveAttention: true, dirty: true }))).toBe(
        'Edited · Attention · Runs here',
      );
    });
    it('leaves out where it runs when the page cannot tell', () => {
      const both: BackendConfig = { ...LOCAL, kernels: 'both' };
      expect(shortStatusText(base(both, { kernelName: undefined }))).toBe('Saved');
    });
  });

  it('asks to choose a kernel that is not installed, and leaves out where it runs', () => {
    expect(
      statusText(
        base(REMOTE, { kernelName: undefined, kernelDisplay: undefined, missingKernel: 'julia' }),
      ),
    ).toBe(
      'Saved on lab.example.com:8888 · Runs on lab.example.com:8888 · julia (not installed) · Choose kernel',
    );
    const both: BackendConfig = { ...LOCAL, kernels: 'both' };
    expect(statusText(base(both, { kernelName: undefined, missingKernel: 'julia' }))).toBe(
      'Saved on local server · julia (not installed) · Choose kernel',
    );
  });

  it('falls back to the kernel name, or none', () => {
    expect(statusText(base(BROWSER, { kernelDisplay: undefined }))).toBe(
      'Saved in this browser · Runs here · cdp-node',
    );
    expect(statusText(base(BROWSER, { kernelName: undefined, kernelDisplay: undefined }))).toBe(
      'Saved in this browser · Runs here · No kernel',
    );
  });

  it('adds the kernel state only when it is not idle or unstarted', () => {
    const state = (status: string) => statusText(base(BROWSER, { status }));
    expect(state('idle')).not.toContain('Idle');
    expect(state('none')).toBe('Saved in this browser · Runs here · TypeScript');
    expect(state('busy')).toMatch(/ · TypeScript · Running$/);
    expect(state('starting')).toMatch(/ · Starting$/);
    expect(state('restarting')).toMatch(/ · Restarting$/);
    expect(state('autorestarting')).toMatch(/ · Restarting$/);
    expect(state('connecting')).toMatch(/ · Connecting$/);
    expect(state('dead')).toMatch(/ · Stopped$/);
  });

  it('puts the state after "Choose kernel" without losing either', () => {
    expect(
      statusText(base(BROWSER, { kernelName: undefined, missingKernel: 'julia', status: 'dead' })),
    ).toBe('Saved in this browser · Runs here · julia (not installed) · Choose kernel · Stopped');
  });

  it('shows Save needs attention on the full line when saveAttention is set', () => {
    expect(statusText(base(BROWSER, { saveAttention: true }))).toBe(
      'Save needs attention · Runs here · TypeScript',
    );
    expect(statusText(base(BROWSER, { saveAttention: true, dirty: true }))).toBe(
      'Edited · Save needs attention · Runs here · TypeScript',
    );
    // A read-only file with a failed save or recovery copy must still flag save attention (#831).
    expect(statusText(base(BROWSER, { saveAttention: true, readOnly: true }))).toBe(
      'Save needs attention · Runs here · TypeScript',
    );
    expect(shortStatusText(base(BROWSER, { saveAttention: true, readOnly: true }))).toBe(
      'Needs attention · Runs here',
    );
  });

  describe('document save states (#808)', () => {
    it('shows Saving, Offline edits, and Save unconfirmed in full and short forms', () => {
      expect(statusText(base(LOCAL, { saving: true, dirty: true }))).toBe(
        'Saving · Runs on local server · TypeScript',
      );
      expect(shortStatusText(base(LOCAL, { saving: true, dirty: true }))).toBe(
        'Saving · Runs on local server',
      );

      expect(statusText(base(LOCAL, { offlineEdits: true, dirty: true }))).toBe(
        'Offline edits · Runs on local server · TypeScript',
      );
      expect(shortStatusText(base(LOCAL, { offlineEdits: true, dirty: true }))).toBe(
        'Offline edits · Runs on local server',
      );

      expect(statusText(base(LOCAL, { saveUnconfirmed: true, dirty: true }))).toBe(
        'Save unconfirmed · Runs on local server · TypeScript',
      );
      expect(shortStatusText(base(LOCAL, { saveUnconfirmed: true, dirty: true }))).toBe(
        'Save unconfirmed · Runs on local server',
      );
    });

    it('enforces exact precedence: locked > saveAttention > offlineEdits > saving > saveUnconfirmed > readOnly > dirty > saved', () => {
      // locked beats everything
      expect(
        statusText(
          base(LOCAL, {
            locked: true,
            saveAttention: true,
            offlineEdits: true,
            saving: true,
            saveUnconfirmed: true,
            readOnly: true,
            dirty: true,
          }),
        ),
      ).toBe('Edited · Locked: changed on disk · Runs on local server · TypeScript');
      expect(
        shortStatusText(
          base(LOCAL, {
            locked: true,
            saveAttention: true,
            offlineEdits: true,
            saving: true,
            saveUnconfirmed: true,
            readOnly: true,
            dirty: true,
          }),
        ),
      ).toBe('Edited · Locked · Runs on local server');

      // saveAttention beats offlineEdits, saving, saveUnconfirmed, readOnly
      expect(
        statusText(
          base(LOCAL, {
            saveAttention: true,
            offlineEdits: true,
            saving: true,
            saveUnconfirmed: true,
            readOnly: true,
            dirty: true,
          }),
        ),
      ).toBe('Edited · Save needs attention · Runs on local server · TypeScript');
      expect(
        shortStatusText(
          base(LOCAL, {
            saveAttention: true,
            offlineEdits: true,
            saving: true,
            saveUnconfirmed: true,
            readOnly: true,
            dirty: false,
          }),
        ),
      ).toBe('Needs attention · Runs on local server');

      // offlineEdits beats saving, saveUnconfirmed, readOnly, dirty
      expect(
        statusText(
          base(LOCAL, {
            offlineEdits: true,
            saving: true,
            saveUnconfirmed: true,
            readOnly: true,
            dirty: true,
          }),
        ),
      ).toBe('Offline edits · Runs on local server · TypeScript');
      expect(
        shortStatusText(
          base(LOCAL, {
            offlineEdits: true,
            readOnly: true,
            dirty: true,
          }),
        ),
      ).toBe('Offline edits · Runs on local server');

      // saving beats saveUnconfirmed, readOnly, dirty (retrying an unconfirmed save shows Saving)
      expect(
        statusText(
          base(LOCAL, {
            saving: true,
            saveUnconfirmed: true,
            readOnly: true,
            dirty: true,
          }),
        ),
      ).toBe('Saving · Runs on local server · TypeScript');
      expect(
        shortStatusText(
          base(LOCAL, {
            saving: true,
            saveUnconfirmed: true,
            readOnly: true,
            dirty: true,
          }),
        ),
      ).toBe('Saving · Runs on local server');

      // saveUnconfirmed beats readOnly and dirty
      expect(
        statusText(
          base(LOCAL, {
            saveUnconfirmed: true,
            readOnly: true,
            dirty: true,
          }),
        ),
      ).toBe('Save unconfirmed · Runs on local server · TypeScript');
      expect(
        shortStatusText(
          base(LOCAL, {
            saveUnconfirmed: true,
            readOnly: true,
            dirty: true,
          }),
        ),
      ).toBe('Save unconfirmed · Runs on local server');

      // readOnly still beats dirty when not offline
      expect(statusText(base(LOCAL, { readOnly: true, dirty: true }))).toBe(
        'Read-only · Runs on local server · TypeScript',
      );
      expect(shortStatusText(base(LOCAL, { readOnly: true, dirty: true }))).toBe(
        'Read-only · Runs on local server',
      );
    });
  });
});
