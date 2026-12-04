// @vitest-environment node
import { readFileSync } from 'node:fs';
import { describe, expect, it, vi } from 'vitest';
import { createNotebookExtension, RUNS_CODE, type NotebookTarget } from './index';
import { MAX_TEXT } from './output';
import { scopeForTool } from './policy';
import {
  createReferenceTool,
  entryNamesLine,
  parseReferencePage,
  referencePreamble,
  type ParsedReferencePage,
} from './reference-tool';
import type { ReferencePage } from './types';

type Result = { output?: { type: string; text: string }[]; isError?: boolean };

const JUPYTER: ReferencePage = {
  id: 'jupyter',
  title: 'jupyter reference',
  packageName: '@tlockney/cdp-kernel',
  packageVersion: '0.18.0',
  markdown: [
    '# `jupyter` reference',
    '',
    'Every member of the `jupyter` global.',
    '',
    '## `jupyter`',
    '',
    'Helpers.',
    '',
    '### `jupyter.display(obj, options?)`',
    '',
    'Show a value now.',
    '',
    '### `jupyter.table(value, options?)`',
    '',
    'Show rows and columns.',
    '',
    '### `jupyter.title(text)`',
    '',
    'Set the title.',
    '',
    '### `jupyter.widget(options)`',
    '',
    'Create a widget.',
    '',
    '### `jupyter.widgets()`',
    '',
    'List widgets.',
    '',
    '## Types',
    '',
    '```md',
    '## not an entry',
    '### also not an entry',
    '```',
    '',
    '### `TableOptions` {#table-options}',
    '',
    'The options.',
  ].join('\n'),
};

const WIDGETS: ReferencePage = {
  id: 'widgets',
  title: 'Widgets and comms reference',
  packageName: '@tlockney/cdp-kernel',
  packageVersion: '0.18.0',
  markdown: [
    '# Widgets and comms reference',
    '',
    'Widgets and comms in cells.',
    '',
    '## Comms',
    '',
    '### `jupyter.comm`',
    '',
    'The comm object.',
    '',
    '### `table`',
    '',
    'Only here so several pages have a table.',
  ].join('\n'),
};

const PAGES: readonly ReferencePage[] = [JUPYTER, WIDGETS];

function outputText(result: Result): string {
  return (result.output ?? []).map(block => block.text).join('\n');
}

async function read(args: { page?: string; entry?: string }, pages = PAGES) {
  const tool = createReferenceTool(pages);
  const result = (await tool.execute(args, {} as never, {} as never)) as Result;
  return { text: outputText(result), error: !!result.isError };
}

function target(): NotebookTarget {
  return { notebook: () => undefined, kernel: () => null };
}

function extension(reference?: readonly ReferencePage[], approve = vi.fn(async () => true)) {
  return {
    extension: createNotebookExtension(target(), approve, reference ? { reference } : {}),
    approve,
  };
}

async function throughExtension(reference: readonly ReferencePage[] | undefined, args: object) {
  const { extension: tools } = extension(reference);
  const tool = tools.tools!.find(candidate => candidate.name === 'reference_read')!;
  const result = (await tool.execute(args, {} as never, {} as never)) as Result;
  return { text: outputText(result), error: !!result.isError };
}

describe('parseReferencePage', () => {
  it('splits a page into its intro and its ## and ### entries', () => {
    const page = parseReferencePage(JUPYTER.markdown);

    expect(page.intro).toBe('Every member of the `jupyter` global.');
    expect(page.entries.map(entry => entry.name)).toEqual([
      'jupyter',
      'jupyter.display(obj, options?)',
      'jupyter.table(value, options?)',
      'jupyter.title(text)',
      'jupyter.widget(options)',
      'jupyter.widgets()',
      'Types',
      'TableOptions',
    ]);
    expect(page.entries.map(entry => entry.level)).toEqual([2, 3, 3, 3, 3, 3, 2, 3]);
  });

  it('ends a ## entry at the next ## heading, holding its ### entries', () => {
    const page = parseReferencePage(JUPYTER.markdown);
    const helpers = page.entries.find(entry => entry.name === 'jupyter')!;

    expect(helpers.body).toContain('### `jupyter.widgets()`');
    expect(helpers.body).not.toContain('## Types');
    expect(helpers.body).not.toContain('TableOptions');
  });

  it('ignores headings inside fenced code blocks', () => {
    const page = parseReferencePage(JUPYTER.markdown);

    expect(page.entries.map(entry => entry.name)).not.toContain('not an entry');
    expect(page.entries.map(entry => entry.name)).not.toContain('also not an entry');
    expect(page.entries.at(-1)!.name).toBe('TableOptions');
  });

  it('ends a ### entry at the next ## and the last entry at the page’s end', () => {
    const page = parseReferencePage(JUPYTER.markdown);
    const title = page.entries.find(entry => entry.name === 'jupyter.title(text)')!;
    const options = page.entries.find(entry => entry.name === 'TableOptions')!;

    expect(title.body).toContain('Set the title.');
    expect(title.body).not.toContain('## Types');
    expect(options.body).toContain('### `TableOptions` {#table-options}');
    expect(options.body).toContain('The options.');
  });

  it('leaves out a # title and leading comments at the start of the intro', () => {
    const page = parseReferencePage(
      '<!-- generated -->\n\n# Title\n\nIntro text.\n\n## One\n\nBody.',
    );

    expect(page.intro).toBe('Intro text.');
  });

  it('writes short entry lists as parent > child', () => {
    const page = parseReferencePage('## A\n\n### B\n\n### C\n\n## D\n');

    expect(entryNamesLine(page.entries)).toBe('A, A > B, A > C, D');
  });
});

describe('reference_read', () => {
  it('lists each page’s id, title, version and entries', async () => {
    const { text, error } = await read({});

    expect(error).toBe(false);
    expect(text).toContain('jupyter: jupyter reference (@tlockney/cdp-kernel 0.18.0)');
    expect(text).toContain('widgets: Widgets and comms reference (@tlockney/cdp-kernel 0.18.0)');
    expect(text).toContain('jupyter.table(value, options?)');
    expect(text).toContain('TableOptions');
    expect(text).not.toContain('not an entry');
    expect(text.endsWith('Read an entry with reference_read(page, entry).')).toBe(true);
  });

  it('keeps the closing line when the index is clipped', async () => {
    const huge: ReferencePage = {
      ...JUPYTER,
      markdown: `## ${'x'.repeat(7000)}\n`,
    };
    const { text, error } = await read({}, [huge, huge]);

    expect(error).toBe(false);
    expect(text).toContain('[... ');
    expect(text.endsWith('Read an entry with reference_read(page, entry).')).toBe(true);
    expect(text.length).toBeLessThanOrEqual(12_100);
  });

  it('answers a page with its intro and entries, ### entries indented', async () => {
    const { text, error } = await read({ page: 'jupyter' });

    expect(error).toBe(false);
    expect(text).toBe(
      [
        'Every member of the `jupyter` global.',
        '',
        'Entries:',
        'jupyter',
        '  jupyter.display(obj, options?)',
        '  jupyter.table(value, options?)',
        '  jupyter.title(text)',
        '  jupyter.widget(options)',
        '  jupyter.widgets()',
        'Types',
        '  TableOptions',
      ].join('\n'),
    );
  });

  it('answers an exact entry with its section', async () => {
    const { text, error } = await read({ page: 'jupyter', entry: 'TableOptions' });

    expect(error).toBe(false);
    expect(text).toBe(['### `TableOptions` {#table-options}', '', 'The options.'].join('\n'));
  });

  it('matches an entry case-insensitively', async () => {
    const { text, error } = await read({ page: 'jupyter', entry: 'tableoptions' });

    expect(error).toBe(false);
    expect(text).toContain('The options.');
  });

  it('matches an entry by prefix', async () => {
    const { text, error } = await read({ page: 'jupyter', entry: 'jupyter.tab' });

    expect(error).toBe(false);
    expect(text).toContain('jupyter.table(value, options?)');
    expect(text).toContain('Show rows and columns.');
  });

  it('finds jupyter.table when asked for table', async () => {
    const { text, error } = await read({ page: 'jupyter', entry: 'table' });

    expect(error).toBe(false);
    expect(text).toContain('jupyter.table(value, options?)');
    expect(text).toContain('Show rows and columns.');
  });

  it('fails an ambiguous entry, naming the matches', async () => {
    const { text, error } = await read({ page: 'jupyter', entry: 'jupyter.widge' });

    expect(error).toBe(true);
    expect(text).toBe(
      '"jupyter.widge" matches several entries: jupyter.widget(options), jupyter.widgets(). ' +
        'Pass one of them.',
    );
  });

  it('fails an unknown entry with close matches', async () => {
    const { text, error } = await read({ page: 'jupyter', entry: 'options' });

    expect(error).toBe(true);
    expect(text).toBe(
      'No entry "options" on jupyter. Close matches: jupyter.display(obj, options?), ' +
        'jupyter.table(value, options?), jupyter.widget(options), TableOptions',
    );
  });

  it('fails an unknown entry with the first entries when nothing contains it', async () => {
    const { text, error } = await read({ page: 'jupyter', entry: 'zzz' });

    expect(error).toBe(true);
    expect(text).toBe(
      'No entry "zzz" on jupyter. Entries: jupyter, jupyter.display(obj, options?), ' +
        'jupyter.table(value, options?), jupyter.title(text), jupyter.widget(options), ' +
        'jupyter.widgets(), Types, TableOptions',
    );
  });

  it('fails an unknown page with the real ids', async () => {
    const { text, error } = await read({ page: 'nope' });

    expect(error).toBe(true);
    expect(text).toBe('No reference page "nope". Pages: jupyter, widgets.');
  });

  it('finds an entry without a page when one page has it', async () => {
    const { text, error } = await read({ entry: 'TableOptions' });

    expect(error).toBe(false);
    expect(text).toContain('The options.');
    expect(text).toContain('TableOptions');
  });

  it('fails an entry without a page when several pages have it', async () => {
    const { text, error } = await read({ entry: 'table' });

    expect(error).toBe(true);
    expect(text).toContain('several pages');
    expect(text).toContain('jupyter: jupyter.table(value, options?)');
    expect(text).toContain('widgets: table');
  });

  it('clips a huge page and says to read single entries', async () => {
    const huge: ReferencePage = {
      ...JUPYTER,
      markdown: `# Huge\n\n${'x'.repeat(5000)}\n\n## One\n\nFirst.\n`,
    };
    const { text, error } = await read({ page: 'jupyter' }, [huge]);

    expect(error).toBe(false);
    expect(text).toContain('[... ');
    // The intro is cut, never the entry list after it.
    expect(text).toContain('Entries:\nOne');
    expect(text.endsWith('Read single entries with reference_read(page, entry).')).toBe(true);
    expect(text.length).toBeLessThanOrEqual(MAX_TEXT);
  });

  it('reads entries that share a name as Parent > Child, and lists them that way', async () => {
    const twins: ReferencePage = {
      ...JUPYTER,
      id: 'device',
      markdown: [
        '# device',
        '',
        '## Location',
        '',
        '### Properties',
        '',
        'Latitude and longitude.',
        '',
        '## Motion',
        '',
        '### Properties',
        '',
        'Acceleration.',
      ].join('\n'),
    };
    const both = await read({ page: 'device', entry: 'Properties' }, [twins]);
    expect(both.error).toBe(true);
    expect(both.text).toBe(
      '"Properties" matches several entries: Location > Properties, Motion > Properties. ' +
        'Pass one of them.',
    );

    const motion = await read({ page: 'device', entry: 'motion > Properties' }, [twins]);
    expect(motion.error).toBe(false);
    expect(motion.text).toContain('Acceleration.');
    expect(motion.text).not.toContain('Latitude');

    const none = await read({ page: 'device', entry: 'Battery > Properties' }, [twins]);
    expect(none.error).toBe(true);
  });

  it('fails when the build bundles no reference pages', async () => {
    const { text, error } = await read({}, []);

    expect(error).toBe(true);
    expect(text).toBe('The API reference is not bundled in this build.');
  });
});

describe('reference_read through the notebook extension', () => {
  it('asks for no approval and is a read tool', async () => {
    const { extension: tools, approve } = extension(PAGES);
    expect(tools.tools!.map(tool => tool.name)).toContain('reference_read');
    expect(RUNS_CODE.has('reference_read')).toBe(false);
    expect(scopeForTool('reference_read')).toBeUndefined();

    const { error } = await throughExtension(PAGES, { page: 'jupyter', entry: 'table' });
    expect(error).toBe(false);
    expect(approve).not.toHaveBeenCalled();
  });

  it('is registered without pages, and says the reference is not bundled', async () => {
    const { text, error } = await throughExtension(undefined, {});

    expect(error).toBe(true);
    expect(text).toBe('The API reference is not bundled in this build.');
  });
});

describe('preamble', () => {
  it('names the reference and its pages when they are bundled', async () => {
    const preamble = await extension(PAGES).extension.sections![0]!.render(
      {} as never,
      {} as never,
    );

    expect(preamble).toContain(
      'API reference: reference_read has the full jupyter and widgets APIs ' +
        '(pages: jupyter, widgets).',
    );
  });

  it('says nothing about the reference when no pages are bundled', async () => {
    const preamble = await extension().extension.sections![0]!.render({} as never, {} as never);

    expect(preamble).not.toContain('API reference');
  });

  it('builds one line from the page ids', () => {
    expect(referencePreamble([])).toBeUndefined();
    expect(referencePreamble(PAGES)).toBe(
      'API reference: reference_read has the full jupyter and widgets APIs ' +
        '(pages: jupyter, widgets).',
    );
    expect(referencePreamble([JUPYTER, WIDGETS, { ...WIDGETS, id: 'device' }])).toBe(
      'API reference: reference_read has the full jupyter, widgets and device APIs ' +
        '(pages: jupyter, widgets, device).',
    );
  });
});

describe('the real bundled jupyter reference', () => {
  const doc = new URL(
    '../../../node_modules/@tlockney/cdp-kernel/docs/jupyter-reference.md',
    import.meta.url,
  );
  const pkg = new URL('../../../node_modules/@tlockney/cdp-kernel/package.json', import.meta.url);
  const page: ReferencePage = {
    id: 'jupyter',
    title: 'jupyter reference',
    packageName: '@tlockney/cdp-kernel',
    packageVersion: (JSON.parse(readFileSync(pkg, 'utf8')) as { version: string }).version,
    markdown: readFileSync(doc, 'utf8'),
  };

  it('parses the package’s page into entries', () => {
    const parsed: ParsedReferencePage = parseReferencePage(page.markdown);

    expect(parsed.intro).toContain('Every member of the `jupyter` global');
    expect(parsed.intro.startsWith('<!--')).toBe(false);
    expect(parsed.entries.length).toBeGreaterThan(30);
    expect(parsed.entries.map(entry => entry.name)).toContain('jupyter.table(value, options?)');
    expect(parsed.entries.map(entry => entry.name)).not.toContain('jupyter.table');
  });

  it('reads a ## section without the sections after it', async () => {
    const { text, error } = await read({ page: 'jupyter', entry: 'Sql' }, [page]);

    expect(error).toBe(false);
    expect(text.startsWith('## `Sql`')).toBe(true);
    expect(text).not.toContain('## `Host`');
  });

  it('answers the page with its whole entry list despite a long intro', async () => {
    const parsed = parseReferencePage(page.markdown);
    const { text, error } = await read({ page: 'jupyter' }, [page]);

    expect(error).toBe(false);
    expect(parsed.intro.length).toBeGreaterThan(4000);
    for (const entry of parsed.entries) expect(text).toContain(entry.name);
  });

  it('reads jupyter.table by its short name', async () => {
    const { text, error } = await read({ page: 'jupyter', entry: 'table' }, [page]);

    expect(error).toBe(false);
    expect(text).toContain('jupyter.table(value, options?)');
    expect(text).toContain('Show rows and columns as a table.');
  });
});
