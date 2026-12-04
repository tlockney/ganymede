// @vitest-environment node
import { readFileSync } from 'node:fs';
import { describe, expect, it } from 'vitest';
import { createNotebookExtension, type NotebookTarget } from './index';
import { createSkillTool, parseSkill, SKILLS, skillIndex } from './skills';

const TEMPLATE =
  '---\nname: demo\ndescription: Do the demonstration work.\n---\n\n# Demo\n\nBody.\n';

async function read(args: { name: string; file?: string }) {
  return (await createSkillTool().execute(args, {} as never, {} as never)) as {
    output?: { type: string; text: string }[];
    isError?: boolean;
  };
}

function outputText(result: { output?: { text: string }[] }): string {
  return (result.output ?? []).map(block => block.text).join('\n');
}

describe('parseSkill', () => {
  it('reads name and description and strips the front matter from the body', () => {
    const skill = parseSkill(TEMPLATE);

    expect(skill.name).toBe('demo');
    expect(skill.description).toBe('Do the demonstration work.');
    expect(skill.body).toBe('# Demo\n\nBody.');
    expect(skill.body).not.toContain('---');
    expect(skill.files).toEqual({});
  });

  it('keeps files it is given', () => {
    const skill = parseSkill(TEMPLATE, { 'extra.md': '# Extra' });
    expect(skill.files['extra.md']).toBe('# Extra');
  });

  it('throws on no front matter', () => {
    expect(() => parseSkill('# Just Markdown')).toThrow(/front matter/);
  });

  it('throws on a missing name or description', () => {
    expect(() => parseSkill('---\ndescription: Only a description.\n---\n\nBody.')).toThrow(/name/);
    expect(() => parseSkill('---\nname: only-name\n---\n\nBody.')).toThrow(/description/);
  });
});

describe('SKILLS', () => {
  it('has journal, typescript-notebooks and notebook-programs, in order', () => {
    expect(SKILLS.map(skill => skill.name)).toEqual([
      'journal',
      'typescript-notebooks',
      'notebook-programs',
    ]);
  });

  it('gives each a description and a body', () => {
    for (const skill of SKILLS) {
      expect(skill.description.length).toBeGreaterThan(0);
      expect(skill.body.length).toBeGreaterThan(0);
      expect(skill.body).not.toContain('name:');
    }
  });

  it('lists every skill by name and description', () => {
    const index = skillIndex();
    expect(index).toContain('Skills: read one with skill_read before work its description covers.');
    for (const skill of SKILLS) {
      expect(index).toContain(`- ${skill.name}: ${skill.description}`);
    }
  });
});

describe('skill_read', () => {
  it('returns a skill body and lists its other files', async () => {
    const result = await read({ name: 'journal' });

    expect(result.isError).toBeFalsy();
    expect(outputText(result)).toContain('# Journal an analysis into a notebook');
    expect(outputText(result)).toContain(
      'Files: typescript.md, python.md (read with skill_read(name, file))',
    );
  });

  it('returns one of a skill’s files', async () => {
    const result = await read({ name: 'journal', file: 'python.md' });

    expect(result.isError).toBeFalsy();
    expect(outputText(result)).toContain('# Python in a journal (ipykernel)');
  });

  it('returns a skill with no files without a Files line', async () => {
    const result = await read({ name: 'typescript-notebooks' });

    expect(outputText(result)).toContain('# TypeScript in cdp-kernel notebooks');
    expect(outputText(result)).not.toContain('Files:');
  });

  it('fails an unknown name with the skill names', async () => {
    const result = await read({ name: 'nope' });

    expect(result.isError).toBe(true);
    expect(outputText(result)).toContain('No skill named "nope"');
    for (const skill of SKILLS) expect(outputText(result)).toContain(skill.name);
  });

  it('fails a file name that is an object property, not a file', async () => {
    for (const file of ['constructor', '__proto__', 'toString']) {
      const result = await read({ name: 'journal', file });
      expect(result.isError).toBe(true);
      expect(outputText(result)).toContain(`No file "${file}" in skill "journal"`);
    }
  });

  it('is one of the notebook extension’s tools, and reads skills through it', async () => {
    const tool = extension().tools!.find(candidate => candidate.name === 'skill_read');
    expect(tool).toBeDefined();
    const result = (await tool!.execute({ name: 'journal' }, {} as never, {} as never)) as {
      output?: { text: string }[];
    };
    expect(outputText(result)).toContain('# Journal an analysis into a notebook');
  });

  it('fails an unknown file with that skill’s files', async () => {
    const result = await read({ name: 'journal', file: 'ruby.md' });

    expect(result.isError).toBe(true);
    expect(outputText(result)).toContain('No file "ruby.md" in skill "journal"');
    expect(outputText(result)).toContain('typescript.md, python.md');
  });
});

function extension() {
  const target: NotebookTarget = {
    notebook: () => undefined,
    kernel: () => null,
    contents: () => null,
    serverSettings: () => null,
    workspaceRoot: () => '',
    cwd: () => undefined,
  };
  return createNotebookExtension(target, async () => true);
}

describe('preamble', () => {
  it('lists skill_read and every skill', async () => {
    const preamble = await extension().sections![0]!.render({} as never, {} as never);

    expect(preamble).toContain('skill_read');
    for (const skill of SKILLS) expect(preamble).toContain(skill.name);
  });
});

describe('skill tool names', () => {
  it('names only tools the built-in agent has', () => {
    const agentTools = new Set(extension().tools!.map(tool => tool.name));
    expect(agentTools.has('notebook_edit')).toBe(true);
    expect(agentTools.has('code_check')).toBe(true);
    expect(agentTools.has('data_query')).toBe(true);
    const prefixes = [
      'notebook_',
      'cell_',
      'kernel_',
      'file_',
      'shell_',
      'skill_',
      'notebooks_',
      'kernelspecs_',
      'code_',
      'data_',
      'reference_',
    ];
    // The journal copy and the TypeScript skill both name agent tools.
    for (const name of ['journal', 'typescript-notebooks']) {
      const skill = SKILLS.find(candidate => candidate.name === name)!;
      const texts = [skill.body, ...Object.values(skill.files)];

      const named = new Set<string>();
      for (const text of texts) {
        for (const match of text.matchAll(/`([a-z]+_[a-z_]+)\(?/g)) {
          const tool = match[1]!;
          if (prefixes.some(prefix => tool.startsWith(prefix))) named.add(tool);
        }
      }

      expect(named.size, `${name} names a tool`).toBeGreaterThan(0);
      expect(
        [...named].filter(tool => !agentTools.has(tool)),
        `${name} names only tools the agent has`,
      ).toEqual([]);
    }
  });
});

// What `GANYMEDE_REF` in ci.yml holds, and so what `--update` writes: a
// commit between releases, a release tag after `scripts/release-pins.sh`.
const GANYMEDE_REF = /^(?:[0-9a-f]{40}|v\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?)$/;

describe('GANYMEDE_REF pattern', () => {
  it('accepts a commit and a release tag, and nothing else', () => {
    expect('c876760b0661f402d2f61583304666d14e46997f').toMatch(GANYMEDE_REF);
    expect('v0.19.1').toMatch(GANYMEDE_REF);
    expect('v1.0.0-rc.1').toMatch(GANYMEDE_REF);
    expect('main').not.toMatch(GANYMEDE_REF);
    expect('c876760').not.toMatch(GANYMEDE_REF);
  });
});

describe('journal UPSTREAM.json', () => {
  it('records the Ganymede ref and a sha256 for each of the three plugin files', () => {
    const upstream = JSON.parse(
      readFileSync(new URL('../skills/journal/UPSTREAM.json', import.meta.url), 'utf8'),
    ) as { ganymede_ref?: unknown; files?: Record<string, unknown> };

    expect(upstream.ganymede_ref).toMatch(GANYMEDE_REF);
    expect(Object.keys(upstream.files ?? {}).sort()).toEqual([
      'SKILL.md',
      'python.md',
      'typescript.md',
    ]);
    for (const hash of Object.values(upstream.files ?? {})) {
      expect(hash).toMatch(/^[0-9a-f]{64}$/);
    }
  });
});
