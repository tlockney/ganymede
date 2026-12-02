import '../test/notebook-env';
import { render, screen, waitFor, within } from '@testing-library/react';
import { describe, expect, it } from 'vitest';
import { AgentMarkdown } from './AgentMarkdown';

describe('AgentMarkdown', () => {
  it('renders formatted paragraphs, inline code, GFM tables, and bullet lists', () => {
    const markdown = [
      "It's a small **TypeScript** notebook running on the `cdp-kernel`.",
      '',
      '**What it does, in order**',
      '',
      '| Cell | Type | Content |',
      '|---|:---:|---:|',
      '| 0 | code | Hello-world — starter cell. |',
      '| 4 | code | Renders from `moons` via `jupyter.md`. |',
      '| 7 | markdown | Points at the **H** shortcut key. |',
      '',
      '- Plain expression output (cell 2)',
      '- `jupyter.md` for Markdown (cell 4)',
    ].join('\n');

    const { container } = render(<AgentMarkdown text={markdown} />);

    // Bold and inline code render semantically with no raw delimiters left behind.
    const strongs = Array.from(container.querySelectorAll('strong')).map(el => el.textContent);
    expect(strongs).toEqual(['TypeScript', 'What it does, in order', 'H']);
    const codes = Array.from(container.querySelectorAll('code')).map(el => el.textContent);
    expect(codes).toEqual(['cdp-kernel', 'moons', 'jupyter.md', 'jupyter.md']);
    expect(container.textContent).not.toContain('**TypeScript**');
    expect(container.textContent).not.toContain('|---|---|');

    // GFM table structure and alignments.
    const table = screen.getByRole('table');
    const headers = within(table).getAllByRole('columnheader');
    expect(headers.map(h => h.textContent)).toEqual(['Cell', 'Type', 'Content']);
    expect(headers[1]).toHaveStyle({ textAlign: 'center' });
    expect(headers[2]).toHaveStyle({ textAlign: 'right' });

    const rows = within(table).getAllByRole('row');
    expect(rows).toHaveLength(4); // 1 header + 3 body rows
    expect(
      within(rows[1]!)
        .getAllByRole('cell')
        .map(c => c.textContent),
    ).toEqual(['0', 'code', 'Hello-world — starter cell.']);
    expect(within(rows[3]!).getAllByRole('cell')[2]?.querySelector('strong')?.textContent).toBe(
      'H',
    );

    // Bullet list.
    const items = screen.getAllByRole('listitem');
    expect(items).toHaveLength(2);
    expect(items[1]).toHaveTextContent('jupyter.md for Markdown (cell 4)');
  });

  it('preserves empty table cells, escaped pipes, and <br> tags inside cells', () => {
    const markdown = [
      '| A | B | C |',
      '|---|---|---|',
      '| first | | third |',
      '| `x\\|y` | line1<br>line2 | a\\|b |',
    ].join('\n');

    const { container } = render(<AgentMarkdown text={markdown} />);
    const rows = Array.from(container.querySelectorAll('tbody tr'));
    expect(rows).toHaveLength(2);

    const row0Cells = Array.from(rows[0]!.querySelectorAll('td'));
    expect(row0Cells.map(c => c.textContent)).toEqual(['first', '', 'third']);

    const row1Cells = Array.from(rows[1]!.querySelectorAll('td'));
    expect(row1Cells[0]?.querySelector('code')?.textContent).toBe('x|y');
    expect(row1Cells[1]?.querySelector('br')).toBeInTheDocument();
    expect(row1Cells[2]?.textContent).toBe('a|b');
  });

  it('renders headings, fenced code blocks (including unclosed streaming), lists, tasks, and blockquotes', () => {
    const markdown = [
      '# Title',
      '### Sub `code`',
      '',
      '> Quoted line 1',
      '> Quoted **line 2**',
      '> ```ts',
      '> const a = 1;',
      '> const b = 2;',
      '> ```',
      '',
      '3. Third',
      '4. Fourth',
      '',
      '- [x] Done task',
      '- [ ] Todo task',
      '',
      '---',
      '',
      '```python',
      'def streaming():',
      '    return 42',
    ].join('\n');

    const { container } = render(<AgentMarkdown text={markdown} />);

    expect(screen.getByRole('heading', { level: 1 })).toHaveTextContent('Title');
    const h3 = screen.getByRole('heading', { level: 3 });
    expect(h3).toHaveTextContent('Sub code');
    expect(h3.querySelector('code')?.textContent).toBe('code');

    // Multi-line blockquote strips `>` markers and preserves nested multi-line fenced code.
    const quote = container.querySelector('blockquote');
    expect(quote).toBeInTheDocument();
    expect(quote?.textContent).not.toContain('>');
    expect(quote?.querySelector('pre code')?.textContent).toBe('const a = 1;\nconst b = 2;');

    // Ordered list keeps start=3.
    const ol = container.querySelector('ol');
    expect(ol).toHaveAttribute('start', '3');

    // Task checkboxes.
    const boxes = screen.getAllByRole('checkbox');
    expect(boxes).toHaveLength(2);
    expect(boxes[0]).toBeChecked();
    expect(boxes[1]).not.toBeChecked();

    expect(container.querySelector('hr')).toBeInTheDocument();

    // Unclosed streaming code fence still renders cleanly with language header.
    const langs = Array.from(container.querySelectorAll('.agent-md-code-lang')).map(
      el => el.textContent,
    );
    expect(langs).toEqual(['ts', 'python']);
    const pres = Array.from(container.querySelectorAll('pre code')).map(el => el.textContent);
    expect(pres[1]).toBe('def streaming():\n    return 42');
  });

  it('highlights a ts fence, keeps unknown fences plain, and renders markup as text', async () => {
    const { container, rerender } = render(
      <AgentMarkdown text={'```ts\nconst x = 1 // hi\n```'} />,
    );
    const code = () => container.querySelector('pre code')!;

    // The TypeScript grammar loads cold here, which can take over waitFor's
    // default second.
    await waitFor(() => expect(code().querySelectorAll('span').length).toBeGreaterThan(0), {
      timeout: 5000,
    });
    expect(code().textContent).toBe('const x = 1 // hi');

    // A streaming update highlights the new code, never the old parse.
    rerender(<AgentMarkdown text={'```ts\nconst x = 1 // hi\nconst y = 2\n```'} />);
    await waitFor(() => expect(code().textContent).toBe('const x = 1 // hi\nconst y = 2'));
    await waitFor(() => expect(code().querySelectorAll('span').length).toBeGreaterThan(0));
    expect(code().textContent).not.toContain('const y = 2const');

    // Unknown and unlabelled fences stay one plain text node.
    const plain = render(
      <AgentMarkdown text={'```nosuchlang\nconst x = 1\n```\n\n```\nplain\n```'} />,
    );
    const blocks = Array.from(plain.container.querySelectorAll('pre code'));
    expect(blocks).toHaveLength(2);
    for (const block of blocks) {
      expect(block.querySelector('span')).toBeNull();
      expect(block.childNodes).toHaveLength(1);
      expect(block.firstChild?.nodeType).toBe(Node.TEXT_NODE);
    }

    // A script tag in code is text, not markup.
    const scripted = render(
      <AgentMarkdown text={'```ts\nconst s = "<script>alert(1)</script>"\n```'} />,
    );
    await waitFor(() =>
      expect(scripted.container.querySelector('pre code')?.textContent).toContain('<script>'),
    );
    expect(scripted.container.querySelector('script')).toBeNull();
    expect(scripted.container.querySelector('pre code')?.textContent).toBe(
      'const s = "<script>alert(1)</script>"',
    );
  });

  it('blocks raw HTML/XSS, strips unsafe link schemes, and avoids loading remote images', () => {
    const markdown = [
      'Literal <script>alert(1)</script> and <img src=x onerror=alert(1)>.',
      '',
      '[Safe](https://ganymede-server.com) and [Mail](mailto:hi@example.com) and [Ref][docs].',
      '',
      '[Bad JS](javascript:alert(1)) [Bad App](ganymede://run?path=x.ipynb) [Bad File](file:///etc/passwd) [Bad Rel](./secret.ipynb).',
      '',
      '![Diagram](https://evil.example/track.png) ~5ms 2^10 &amp; \\*literal\\*',
      '',
      '[docs]: https://docs.ganymede-server.com',
    ].join('\n');

    const { container } = render(<AgentMarkdown text={markdown} />);

    // Zero script or img elements injected.
    expect(container.querySelector('script')).toBeNull();
    expect(container.querySelector('img')).toBeNull();
    expect(container.textContent).toContain('<script>alert(1)</script>');
    expect(container.textContent).toContain('Diagram');
    expect(container.textContent).toContain('~5ms 2^10 & *literal*');

    // Only safe links become <a> elements with noopener noreferrer.
    const links = Array.from(container.querySelectorAll('a'));
    expect(links.map(a => [a.textContent, a.getAttribute('href')])).toEqual([
      ['Safe', 'https://ganymede-server.com/'],
      ['Mail', 'mailto:hi@example.com'],
      ['Ref', 'https://docs.ganymede-server.com/'],
    ]);
    for (const link of links) {
      expect(link).toHaveAttribute('target', '_blank');
      expect(link).toHaveAttribute('rel', 'noopener noreferrer');
    }

    // Unsafe link labels remain readable text without href.
    expect(container.textContent).toContain('Bad JS');
    expect(container.textContent).toContain('Bad App');
    expect(container.textContent).toContain('Bad File');
    expect(container.textContent).toContain('Bad Rel');
  });

  it('renders italic, strikethrough, autolinks, Setext headings, indented code, collapsed refs, and blockquote inline code', () => {
    const markdown = [
      'Setext One',
      '===',
      '',
      'Setext Two',
      '---',
      '',
      'Use *italic*, ~~deleted~~, <https://ganymede-server.com>, <mailto:direct@example.com>, <https://unpkg.com/@codemirror/lang-markdown/dist/index.js>, <user@example.com>, and [docs][].',
      '',
      '> `line1',
      '> line2`',
      '',
      '    const indented = 1;',
      '    const line2 = 2;',
      '',
      '[docs]: https://docs.ganymede-server.com/guide',
    ].join('\n');

    const { container } = render(<AgentMarkdown text={markdown} />);

    expect(screen.getByRole('heading', { level: 1 })).toHaveTextContent('Setext One');
    expect(screen.getByRole('heading', { level: 2 })).toHaveTextContent('Setext Two');
    expect(container.querySelector('em')?.textContent).toBe('italic');
    expect(container.querySelector('del')?.textContent).toBe('deleted');

    const links = Array.from(container.querySelectorAll('a'));
    expect(links.map(a => [a.textContent, a.getAttribute('href')])).toEqual([
      ['https://ganymede-server.com', 'https://ganymede-server.com/'],
      ['mailto:direct@example.com', 'mailto:direct@example.com'],
      [
        'https://unpkg.com/@codemirror/lang-markdown/dist/index.js',
        'https://unpkg.com/@codemirror/lang-markdown/dist/index.js',
      ],
      ['user@example.com', 'mailto:user@example.com'],
      ['docs', 'https://docs.ganymede-server.com/guide'],
    ]);

    expect(container.querySelector('blockquote code')?.textContent).toBe('line1 line2');
    expect(container.querySelector('pre code')?.textContent).toBe(
      'const indented = 1;\nconst line2 = 2;',
    );
  });

  it('normalizes www autolinks and rejects path-only http(s), empty mailto, data, protocol-relative, and control-char URLs', () => {
    const markdown = [
      'Visit www.example.com and [Local](http://localhost:8888/nb).',
      '[PathOnly](http:/api/contents) [NoSlashes](http:secret.ipynb) [Backslash](http:\\\\secret.ipynb) [HttpsPath](https:/api/contents)',
      '<javascript:alert(1)@evil.com> <http:/api/contents@foo.bar>',
      '[EmptyMail](mailto:) [QueryMail](mailto:?subject=hi) [Data](data:text/html,hi) [Proto](//evil.example) [Ctrl](https://example.com/\x00bad)',
    ].join('\n');

    const { container } = render(<AgentMarkdown text={markdown} />);
    const links = Array.from(container.querySelectorAll('a'));
    expect(links.map(a => [a.textContent, a.getAttribute('href')])).toEqual([
      ['www.example.com', 'https://www.example.com/'],
      ['Local', 'http://localhost:8888/nb'],
    ]);
    expect(container.textContent).toContain('<javascript:alert(1)@evil.com>');
    expect(container.textContent).toContain('<http:/api/contents@foo.bar>');
    for (const label of [
      'PathOnly',
      'NoSlashes',
      'Backslash',
      'HttpsPath',
      'EmptyMail',
      'QueryMail',
      'Data',
      'Proto',
      'Ctrl',
    ]) {
      expect(container.textContent).toContain(label);
    }
  });
});
