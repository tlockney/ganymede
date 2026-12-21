import { describe, expect, it } from 'vitest';
import { splitToolCode } from './tool-code';

describe('splitToolCode', () => {
  it('shows kernel_execute code in the notebook kernel language', () => {
    const split = splitToolCode(
      'kernel_execute',
      { code: 'const x = 1;', timeout: 30 },
      'typescript',
    );
    expect(split.code).toEqual({ code: 'const x = 1;', language: 'typescript' });
    expect(split.rest).toBe('{\n  "timeout": 30\n}');
    expect(split.rest).not.toContain('"code"');
  });

  it('shows shell_run commands as Bash', () => {
    const split = splitToolCode('shell_run', { command: 'npm test', cwd: 'src' }, 'python');
    expect(split.code).toEqual({ code: 'npm test', language: 'bash' });
    expect(split.rest).toBe('{\n  "cwd": "src"\n}');
  });

  it('passes an unknown kernel language through as plain text', () => {
    // `resolveCodeLanguage` has never heard of it, so the card renders plain.
    expect(splitToolCode('kernel_execute', { code: 'x' }, 'wat').code?.language).toBe('wat');
    expect(splitToolCode('kernel_execute', { code: 'x' }).code?.language).toBe('');
  });

  it('leaves other tools to the card’s existing argument display', () => {
    const split = splitToolCode('notebook_run_cells', { indices: [0, 2] }, 'python');
    expect(split.code).toBeNull();
    expect(split.rest).toBe('');
  });

  it('shows no code block while the code argument is still empty', () => {
    const split = splitToolCode('kernel_execute', { code: '' }, 'python');
    expect(split.code).toBeNull();
    expect(split.rest).toBe('');
  });

  it('ignores a code argument that is not a string', () => {
    const split = splitToolCode('kernel_execute', { code: 42 }, 'python');
    expect(split.code).toBeNull();
    expect(split.rest).toBe('');
  });
});
