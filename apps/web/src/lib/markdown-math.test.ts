import { describe, expect, it } from 'vitest';
import {
  collectMarkdownCodeSkips,
  extractMarkdownMath,
  findMathRanges,
  hydrateMathPlaceholders,
} from './markdown-math';

describe('markdown-math', () => {
  it('keeps tight-list currency amounts from swallowing items into inline math', () => {
    const summary = [
      '## Summary (data pulled 2026-11-17)',
      '',
      '1. **Funnel:** 293 customers billing $16.11M a year (§2–§7, §11).',
      '2. **Most fixes are mechanical.** 1,418 conflicts have a clear Classic home.',
      '3. **Full cleanup:** about 1,089 Salesforce and 1,019 Epicor edits.',
      "4. **Billing is concentrated; work isn't.** The top 25 hold 63%.",
      '5. **Deals:** 22 open opportunities ($182,747) at 13 customers.',
      '6. **Rankings:** urgency ignores deal size ($0 and $78,990 both get 35), so Inspire ($1.20M) is #32.',
    ].join('\n');

    const extracted = extractMarkdownMath(summary);
    expect(extracted.entries).toEqual([]);
    expect(extracted.text).toBe(summary);
  });

  it('keeps bulleted currency amounts including parenthesized prices literal', () => {
    const finding = [
      '**Finding.** The two rankings share 18 of their top 25 customers.',
      "- **A's flaw:** NxStep II bills $1,688 a year, and B drops it below #60.",
      "- **B's flaw:** whether the deal is $0 (Horizon) or $78,990. Inspire Communities ($1.20M) sits at B #32.",
      '- **So:** B is the better guide.',
    ].join('\n');

    const extracted = extractMarkdownMath(finding);
    expect(extracted.entries).toEqual([]);
    expect(extracted.text).toBe(finding);
  });

  it('keeps currency literal while still matching real inline math on the same line', () => {
    const src = 'It costs $10 when $x + 1$ is large, or $20 when $y = 2$.';
    const extracted = extractMarkdownMath(src);
    expect(extracted.entries.map(e => e.raw)).toEqual(['$x + 1$', '$y = 2$']);
    expect(extracted.text).toContain('$10');
    expect(extracted.text).toContain('$20');
  });

  it('supports inline `$...$`, display `$$...$$`, `\\\\(...\\\\)`, `\\\\[...\\\\]` and `\\begin{...}`', () => {
    const src = [
      'Inline $a_1 + 2^n$, escaped \\$5, and \\\\(b + c\\\\).',
      '',
      '$$',
      '\\sum_{i=1}^n x_i',
      '$$',
      '',
      '\\\\[e^{i\\pi} + 1 = 0\\\\]',
      '',
      '\\begin{equation}',
      'E = mc^2',
      '\\end{equation}',
    ].join('\n');

    const extracted = extractMarkdownMath(src);
    expect(extracted.entries).toEqual([
      { source: '$a_1 + 2^n$', raw: '$a_1 + 2^n$', display: false },
      { source: '\\\\(b + c\\\\)', raw: '\\(b + c\\)', display: false },
      { source: '$$\n\\sum_{i=1}^n x_i\n$$', raw: '$$\n\\sum_{i=1}^n x_i\n$$', display: true },
      { source: '\\\\[e^{i\\pi} + 1 = 0\\\\]', raw: '\\[e^{i\\pi} + 1 = 0\\]', display: true },
      {
        source: '\\begin{equation}\nE = mc^2\n\\end{equation}',
        raw: '\\begin{equation}\nE = mc^2\n\\end{equation}',
        display: true,
      },
    ]);
  });

  it('handles nested braces, `<` / `>` comparisons inside math, and adjacent math spans', () => {
    const src = 'Ranges $a<b + c>d$, $\\text{if $x > 0$}$, and $x^2$–$y^2$.';
    const extracted = extractMarkdownMath(src);
    expect(extracted.entries.map(e => e.raw)).toEqual([
      '$a<b + c>d$',
      '$\\text{if $x > 0$}$',
      '$x^2$',
      '$y^2$',
    ]);
  });

  it('abandons an unclosed `$` before display `$$...$$` and ignores `$$$` slang', () => {
    const src = 'Costs $10 and $$x^2$$ plus $$$very expensive$$$.';
    const extracted = extractMarkdownMath(src);
    expect(extracted.entries.map(e => e.raw)).toEqual(['$$x^2$$']);
  });

  it('breaks unclosed inline `$` across blockquote depth changes and headings', () => {
    const src = [
      'Total is $10',
      '> Quoted $x$ here',
      '',
      '> 1. First $10',
      '> 2. Second $y$',
      '',
      'Price $10',
      '## Heading $z$',
    ].join('\n');

    const extracted = extractMarkdownMath(src);
    expect(extracted.entries.map(e => e.raw)).toEqual(['$x$', '$y$', '$z$']);
  });

  it('skips fenced code blocks, inline code spans, HTML tag attributes, and link destinations', () => {
    const src = [
      '```sh',
      '$ echo $HOME && echo $USER',
      '```',
      '',
      'Use `$a$` and ``$b`c$``, [cost $x$](https://example.com/$a/$b), <a title="$1 and $2">hi</a>, and if x <a and $y$ is > 0.',
    ].join('\n');

    expect(collectMarkdownCodeSkips(src).length).toBe(3);
    const extracted = extractMarkdownMath(src);
    expect(extracted.entries.map(e => e.raw)).toEqual(['$x$', '$y$']);
  });

  it('does not choke on many unmatched backticks in linear time', () => {
    const src = '` '.repeat(2000) + '$x$';
    const extracted = extractMarkdownMath(src);
    expect(extracted.entries.map(e => e.raw)).toEqual(['$x$']);
  });

  it('avoids colliding with placeholder-like text in source', () => {
    const src = 'Literal GANYMEDEMATH0END and math $x^2$.';
    const extracted = extractMarkdownMath(src);
    expect(extracted.prefix).not.toBe('GANYMEDEMATH');
    expect(extracted.text).toContain('GANYMEDEMATH0END');
    expect(extracted.entries.map(e => e.raw)).toEqual(['$x^2$']);
  });

  it('hydrates math into spans while restoring code/attribute placeholders verbatim', () => {
    const extracted = extractMarkdownMath('Price $10, formula $x < y$, ![alt $z$](a.png)');
    const host = document.createElement('div');
    host.innerHTML = `<p>Price $10, formula ${extracted.prefix}0END, <img alt="alt ${extracted.prefix}1END" src="a.png"></p><pre><code>${extracted.prefix}0END</code></pre>`;

    const nodes = hydrateMathPlaceholders(host, extracted);
    expect(nodes).toHaveLength(1);
    expect(nodes[0]!.className).toBe('gn-math gn-math-inline');
    expect(nodes[0]!.textContent).toBe('$x < y$');
    expect(host.querySelector('img')?.getAttribute('alt')).toBe('alt $z$');
    expect(host.querySelector('code')?.textContent).toBe('$x < y$');
  });

  it('applies the same Pandoc rules in Live Markdown preview findMathRanges', () => {
    expect(findMathRanges('($0 and $78,990) vs ($1.20M)', [])).toEqual([]);
    expect(findMathRanges('costs $10 when $a_1 + 2^n$ holds', []).map(m => m.tex)).toEqual([
      'a_1 + 2^n',
    ]);
    expect(
      findMathRanges('$$\n\\sum x_i\n$$', []).map(m => ({ tex: m.tex, display: m.display })),
    ).toEqual([{ tex: '\n\\sum x_i\n', display: true }]);
  });

  it('enforces each Pandoc delimiter rule and block boundary condition individually', () => {
    // Space after opening `$` (closing `$` is otherwise valid).
    expect(extractMarkdownMath('$ x$').entries).toEqual([]);
    // Space before closing `$` (no digit after closing `$`).
    expect(extractMarkdownMath('$x $').entries).toEqual([]);
    // Digit after closing `$` (no space before closing `$`).
    expect(extractMarkdownMath('($0 and ($1.20M))').entries).toEqual([]);

    // Each line-break block boundary terminates an unclosed `$` even when the next line has a valid close `cost$`.
    for (const boundaryCase of [
      'Price $10\n\ncost$',
      'Price $10\n> cost$',
      '> Price $10\ncost$',
      'Price $10\n## cost$',
      'Price $10\n- cost$',
      'Price $10\n---\ncost$',
      '1. Price $10\n2. cost$',
    ]) {
      expect(extractMarkdownMath(boundaryCase).entries, boundaryCase).toEqual([]);
    }
    // Code fence boundary in raw findMathRanges (without pre-collected code skips).
    expect(findMathRanges('Price $10\n```\ncost$', [])).toEqual([]);

    // Inverse: multi-line inline math inside the same paragraph or blockquote still works.
    expect(extractMarkdownMath('Sum $a +\nb$ done.').entries.map(e => e.raw)).toEqual(['$a +\nb$']);
    expect(extractMarkdownMath('> Sum $a +\n> b$ done.').entries.map(e => e.raw)).toEqual([
      '$a +\n> b$',
    ]);
  });

  it('handles tilde fences, blockquote fences, escaped backticks, comments, autolinks, and link destinations', () => {
    expect(extractMarkdownMath('~~~\n$x$\n~~~').entries).toEqual([]);
    // Fence inside blockquote closed by blockquote end; math outside still matches.
    expect(extractMarkdownMath('> ```\n> $x$\nOutside $y$').entries.map(e => e.raw)).toEqual([
      '$y$',
    ]);
    // Backtick info string containing a backtick is not a fence (CommonMark §4.5).
    expect(extractMarkdownMath('```a`b\n$x$').entries.map(e => e.raw)).toEqual(['$x$']);
    // Escaped opening backtick does not start a code span.
    expect(extractMarkdownMath('\\`$x$\\`').entries.map(e => e.raw)).toEqual(['$x$']);
    // HTML comment, autolink, unquoted attr, and nested/angle/escaped/titled link destinations.
    const markup = [
      '<!-- $a$ -->',
      '<https://example.com/$b/$c>',
      '<a href=https://example.com/$d/$e>x</a>',
      '<a title = "$m$ and $n$">y</a>',
      '[p](https://en.wikipedia.org/wiki/Foo_(bar)/$f/$g)',
      '[q](<https://example.com/a)b/$h/$i>)',
      '[q2](<https://example.com/a\\>b/$h/$i>)',
      '[r](https://example.com/a\\)$j/$k)',
      '[t1](https://example.com "say \\"$o$\\" ) $p$")',
      "[t2](https://example.com '$q$ ) $r$')",
      '[t3](https://example.com ($s$ $t$))',
      'escaped \\]($ok$)',
    ].join(' ');
    expect(extractMarkdownMath(markup).entries.map(e => e.raw)).toEqual(['$ok$']);

    // Non-link `](...)` prose (spaces, missing whitespace before title) and HTML-like prose with quotes outside attr values still render math.
    expect(extractMarkdownMath('See [1](where $x + 1$ holds).').entries.map(e => e.raw)).toEqual([
      '$x + 1$',
    ]);
    expect(
      extractMarkdownMath("See [A](it's $x$ and that's $y$).").entries.map(e => e.raw),
    ).toEqual(['$x$', '$y$']);
    expect(extractMarkdownMath('[a](<https://example.com>"$x$")').entries.map(e => e.raw)).toEqual([
      '$x$',
    ]);
    expect(
      extractMarkdownMath('For x <y where "a = $z$" and w > 0').entries.map(e => e.raw),
    ).toEqual(['$z$']);

    // Escaped backslash before `$` and both distinct-name and same-name nested LaTeX environments.
    expect(
      extractMarkdownMath(
        '\\\\$z$ and \\begin{equation}\\begin{aligned}x &= 1\\end{aligned}\\end{equation}',
      ).entries.map(e => e.raw),
    ).toEqual(['$z$', '\\begin{equation}\\begin{aligned}x &= 1\\end{aligned}\\end{equation}']);
    expect(
      extractMarkdownMath(
        '\\begin{aligned}a \\\\ \\begin{aligned}b\\end{aligned}\\end{aligned}',
      ).entries.map(e => e.raw),
    ).toEqual(['\\begin{aligned}a \\\\ \\begin{aligned}b\\end{aligned}\\end{aligned}']);

    // Unbalanced brace fallback rewinds skipCursor (never leaking code spans) and resumes at EOF too.
    expect(extractMarkdownMath('Val ${a$ tail\n\nnext').entries.map(e => e.raw)).toEqual(['${a$']);
    expect(extractMarkdownMath('Val ${a$ and `$b$` then\n\nnext').entries.map(e => e.raw)).toEqual([
      '${a$',
    ]);
    expect(extractMarkdownMath('$${a$$ `$b$`\n\nnext').entries.map(e => e.raw)).toEqual(['$${a$$']);
    expect(extractMarkdownMath('Val ${a$ and $$y$$').entries.map(e => e.raw)).toEqual([
      '${a$',
      '$$y$$',
    ]);
    expect(extractMarkdownMath('Val ${a$ and `$b$` and $$y$$').entries.map(e => e.raw)).toEqual([
      '${a$',
      '$$y$$',
    ]);

    // Stray backtick stops at code fences, blockquote blank lines, and interrupting headings.
    for (const strayCase of [
      ['Use a stray ` backtick', '```js', 'const s = `hi`;', '```', 'Formula $y$ and `code`'].join(
        '\n',
      ),
      ['> Use a stray ` backtick', '>', '> Formula $y$ and `code`'].join('\n'),
      ['Use a stray ` backtick', '## Section', 'Formula $y$ and `code`'].join('\n'),
    ]) {
      expect(
        extractMarkdownMath(strayCase).entries.map(e => e.raw),
        strayCase,
      ).toEqual(['$y$']);
    }

    // Indented code blocks after start, blank lines, headings, thematic breaks, and list exits do not bleed `$$`;
    // indented paragraph/list continuation lines still render math.
    for (const codeCase of [
      '    const a = "$$";\nNormal **bold** and $$',
      '    const a = "$$";\n\n    const b = "$$";\nNormal $$',
      '1. List\n\nNormal\n\n    const a = "$$";\nAfter $$',
      '## Example\n    const a = "$$";\nNormal **bold** and $$',
      '---\n    const a = "$$";\nNormal and $$',
      '> - item 1\n\n    const a = "$$";\nNormal and $$',
    ]) {
      expect(extractMarkdownMath(codeCase).entries, codeCase).toEqual([]);
    }
    expect(extractMarkdownMath('Normal line\n    indented $x$').entries.map(e => e.raw)).toEqual([
      '$x$',
    ]);
    expect(
      extractMarkdownMath('1. First para\n\n    Second para $x + 1$').entries.map(e => e.raw),
    ).toEqual(['$x + 1$']);

    // Reference link definitions (including consecutive defs and escaped `]` in label) skip `$` in URLs,
    // while paragraph continuations and invalid destinations still render math.
    const refLinks = [
      '[1]: ./dir/$a/$b.md',
      '[2]: ./dir/$c/$d.md',
      '[a\\]b]: ./dir/$e/$f.md',
      '[img]: attachment:fig$g$h.png "title $i$"',
      '',
      'First line of paragraph',
      '[a]: $x$',
      '',
      '[note]: foo) $y$',
    ].join('\n');
    expect(extractMarkdownMath(refLinks).entries.map(e => e.raw)).toEqual(['$x$', '$y$']);

    // `$$$` resets an earlier unclosed `$`.
    expect(extractMarkdownMath('Price $10 $$$ $y$').entries.map(e => e.raw)).toEqual(['$y$']);
  });

  /** Math ranges as the rendered Markdown scan sees them (code skips, links and HTML skipped). */
  function scan(src: string) {
    return findMathRanges(src, collectMarkdownCodeSkips(src), 0, src.length, {
      allowLatexDelimiters: true,
      skipInlineMarkup: true,
    }).map(m => ({ from: m.from, to: m.to, raw: m.raw }));
  }

  /** The `$tex$` span for `needle` inside `src`. */
  function inline(src: string, needle: string) {
    const from = src.indexOf(needle);
    expect(from, needle).toBeGreaterThanOrEqual(0);
    return { from, to: from + needle.length, raw: needle };
  }

  describe('backslash escapes inside links, titles and reference definitions', () => {
    // `\\` + ASCII punctuation is an escape (CommonMark §2.4), so the escaped
    // terminator does not end the construct and the `$...$` inside stays link text.

    it('does not end an angle-bracket link destination at an escaped `>`', () => {
      const src = '[q](<a\\>b $x$ c>) then $y$';
      expect(scan(src)).toEqual([inline(src, '$y$')]);
    });

    it('treats a backslash before a non-punctuation character as literal in an angle destination', () => {
      // `\` + newline is not an escape, so the newline still ends the destination: not a link.
      const src = '[q](<a\\\nb $x$>) end';
      expect(scan(src)).toEqual([inline(src, '$x$')]);
    });

    it('does not end a bare link destination at an escaped `)`', () => {
      const src = '[q](a\\)$x$) then $y$';
      expect(scan(src)).toEqual([inline(src, '$y$')]);
    });

    it('treats a backslash before a space as literal in a bare destination', () => {
      // `\ ` is not an escape, so the space ends the destination and `$x$)` is no title: not a link.
      const src = '[q](a\\ $x$) end';
      expect(scan(src)).toEqual([inline(src, '$x$')]);
    });

    it('does not end a link title at an escaped quote', () => {
      const src = '[t](u "a\\" $x$") then $y$';
      expect(scan(src)).toEqual([inline(src, '$y$')]);
      const parens = '[t](u (a\\) $x$)) then $y$';
      expect(scan(parens)).toEqual([inline(parens, '$y$')]);
    });

    it('treats a backslash before a newline as literal in a link title', () => {
      // `\` + `\n\n` is not an escape, so the blank line still ends the title: not a link.
      const src = '[t](u "a\\\n\n$x$")';
      expect(scan(src)).toEqual([inline(src, '$x$')]);
    });

    it('does not end a reference definition label at an escaped `]`', () => {
      const src = '[a\\]$x$]: ./u';
      expect(collectMarkdownCodeSkips(src)).toEqual([{ from: 0, to: src.length }]);
      expect(scan(src)).toEqual([]);
    });

    it('treats a backslash before a newline as literal in a reference definition label', () => {
      // `\` + `\n\n` is not an escape, so the blank line still ends the label: not a definition.
      const src = '[a\\\n\nb]: ./u/$x$/$y$';
      expect(collectMarkdownCodeSkips(src)).toEqual([]);
      expect(scan(src)).toEqual([inline(src, '$x$'), inline(src, '$y$')]);
    });

    it('has no escape rule inside HTML tags or autolinks', () => {
      // No `isAsciiPunctuation` check exists in `skipHtmlOrAutolinkAt` to cover: CommonMark
      // autolinks take no backslash escapes, so `\>` closes `<http://x/\>` and `$y$` is math.
      const src = '<http://x/\\>$y$>';
      expect(scan(src)).toEqual([inline(src, '$y$')]);
    });
  });

  describe('collectMarkdownCodeSkips block state resets', () => {
    // Each fixture runs state A (the stale value), a boundary, then state B, where
    // a 4-space indented line is code only if the boundary reset the state.
    const code = '    code $x$';
    const lastLine = (src: string) => ({ from: src.lastIndexOf('\n') + 1, to: src.length });

    it('starts the first block as indented code, and a paragraph line blocks it', () => {
      expect(collectMarkdownCodeSkips(code)).toEqual([{ from: 0, to: code.length }]);
      const paragraph = `para\n${code}`;
      expect(collectMarkdownCodeSkips(paragraph)).toEqual([]);
    });

    it('lets a blank line end a paragraph before indented code', () => {
      const src = `para\n\n${code}`;
      expect(collectMarkdownCodeSkips(src)).toEqual([lastLine(src)]);
    });

    it('lets indented code follow a code fence that interrupted a paragraph', () => {
      const src = `para\n\`\`\`\nx\n\`\`\`\n${code}`;
      expect(collectMarkdownCodeSkips(src)).toEqual([{ from: 5, to: 15 }, lastLine(src)]);
    });

    it('ends a list at a code fence', () => {
      const src = `- item\n\`\`\`\nx\n\`\`\`\n\n${code}`;
      expect(collectMarkdownCodeSkips(src)).toEqual([{ from: 7, to: 17 }, lastLine(src)]);
    });

    it('starts a new block when the blockquote depth changes', () => {
      const quoted = '>     code $x$';
      const afterParagraph = `para\n${quoted}`;
      expect(collectMarkdownCodeSkips(afterParagraph)).toEqual([lastLine(afterParagraph)]);
      // Leaving the list also ends it at the deeper line.
      const afterList = `- item\n${quoted}`;
      expect(collectMarkdownCodeSkips(afterList)).toEqual([lastLine(afterList)]);
    });

    it('remembers the blockquote depth so a quoted paragraph continuation is not code', () => {
      const src = '> para\n>     continued $x$';
      expect(collectMarkdownCodeSkips(src)).toEqual([]);
    });

    it('keeps indented text inside a list item continuation out of code', () => {
      expect(collectMarkdownCodeSkips(`- item\n\n${code}`)).toEqual([]);
      // Text indented under the item (2+ spaces) keeps the list going too.
      expect(collectMarkdownCodeSkips(`- item\n\n  text\n\n${code}`)).toEqual([]);
    });

    it('ends a list at an unindented paragraph line', () => {
      const src = `- item\n\ntext\n\n${code}`;
      expect(collectMarkdownCodeSkips(src)).toEqual([lastLine(src)]);
    });

    it('does not start a link reference definition inside a list item paragraph', () => {
      // A list marker line blocks block starts, so the next line is a continuation.
      const src = '- item\n[a]: /u/$x$/$y$';
      expect(collectMarkdownCodeSkips(src)).toEqual([]);
      expect(scan(src)).toEqual([inline(src, '$x$'), inline(src, '$y$')]);
    });

    it('lets a link reference definition end a list before indented code', () => {
      const src = `- item\n\n[a]: /u\n\n${code}`;
      expect(collectMarkdownCodeSkips(src)).toEqual([{ from: 8, to: 16 }, lastLine(src)]);
    });

    it('lets an ATX heading or thematic break end a paragraph and a list before indented code', () => {
      for (const boundary of ['# H', '***', '---']) {
        const afterParagraph = `para\n${boundary}\n${code}`;
        expect(collectMarkdownCodeSkips(afterParagraph), `para ${boundary}`).toEqual([
          lastLine(afterParagraph),
        ]);
        const afterList = `- item\n${boundary}\n${code}`;
        expect(collectMarkdownCodeSkips(afterList), `list ${boundary}`).toEqual([
          lastLine(afterList),
        ]);
      }
    });

    // Unobservable, so no test: `prevQuoteDepth = fence.openDepth` after a fence (the
    // next line's depth change only re-applies `canStartBlock = true; inListBlock = false`,
    // which the fence already set), and `canStartBlock = true` after an indented code block
    // or a link reference definition (both branches are entered only when it is already true).
  });

  describe('ATX headings end inline spans at their own line end', () => {
    it('does not let an unclosed `$` in a heading close in the next paragraph line', () => {
      expect(scan('## Price $10\nNormal cost$')).toEqual([]);
      expect(scan('# Price $10\nNormal cost$ and $y$ here')).toEqual([
        inline('# Price $10\nNormal cost$ and $y$ here', '$y$'),
      ]);
      // A restarted candidate (`$x` after the abandoned `$10`) is just as bound to the heading.
      expect(scan('## $10 and $x\ncost$')).toEqual([]);
    });

    it('applies to headings inside blockquotes', () => {
      expect(scan('> ## Price $10\n> cost$')).toEqual([]);
      const src = '> ## Price $10\n> Formula $y$';
      expect(scan(src)).toEqual([inline(src, '$y$')]);
    });

    it('does not let a stray backtick in a heading pair with a backtick on the next line', () => {
      const src = '## Heading with stray ` backtick\nFormula $y$ and `code`';
      expect(scan(src)).toEqual([inline(src, '$y$')]);
      const code = src.indexOf('`code`');
      expect(collectMarkdownCodeSkips(src)).toEqual([{ from: code, to: code + 6 }]);

      const quoted = '> ## Heading with stray ` backtick\n> Formula $y$ and `code`';
      const quotedCode = quoted.indexOf('`code`');
      expect(collectMarkdownCodeSkips(quoted)).toEqual([{ from: quotedCode, to: quotedCode + 6 }]);
      expect(scan(quoted)).toEqual([inline(quoted, '$y$')]);
    });

    it('recognises headings inside list items, with or without a blockquote', () => {
      for (const src of [
        '- ## Price $10\n  Normal cost$',
        '1. ## Price $10\n   Normal cost$',
        '> - ## Price $10\n>   Normal cost$',
      ]) {
        expect(scan(src), src).toEqual([]);
      }
      for (const src of [
        '- ## Stray ` tick\n  Formula $y$ and `code`',
        '1. ## Stray ` tick\n   Formula $y$ and `code`',
        '> - ## Stray ` tick\n>   Formula $y$ and `code`',
      ]) {
        const code = src.indexOf('`code`');
        expect(collectMarkdownCodeSkips(src), src).toEqual([{ from: code, to: code + 6 }]);
        expect(scan(src), src).toEqual([inline(src, '$y$')]);
      }
      // A list item that is not a heading still lets math and code spans cross its soft break.
      const item = '- Sum $a +\n  b$ done';
      expect(scan(item)).toEqual([inline(item, '$a +\n  b$')]);
      expect(collectMarkdownCodeSkips('- Use `a\n  b` here')).toEqual([{ from: 6, to: 13 }]);
    });

    it('ends every kind of math opened on a heading line at the heading end', () => {
      for (const src of [
        '## Price $$10\nNormal cost$$ x',
        '## a \\\\(x\nb\\\\) c',
        '## a \\\\[x\nb\\\\] c',
        '## a \\begin{aligned}x\ny\\end{aligned}',
      ]) {
        expect(scan(src), src).toEqual([]);
      }
      const display = '## Energy $$E=mc^2$$ here\nNormal';
      expect(scan(display)).toEqual([inline(display, '$$E=mc^2$$')]);
      const paren = '## Energy \\\\(x\\\\) here';
      expect(scan(paren).map(m => paren.slice(m.from, m.to))).toEqual(['\\\\(x\\\\)']);
      // Outside a heading the same spans still cross a soft break.
      const para = 'Price $$a\nb$$ x';
      expect(scan(para)).toEqual([inline(para, '$$a\nb$$')]);
    });

    it('treats a setext `=` underline as a block boundary', () => {
      expect(scan('Price $10\n===\nNormal cost$')).toEqual([]);
      expect(scan('Price $10\n  ===  \nNormal cost$')).toEqual([]);
      const tick = 'Stray ` tick\n===\nUse `d` here';
      const d = tick.indexOf('`d`');
      expect(collectMarkdownCodeSkips(tick)).toEqual([{ from: d, to: d + 3 }]);
      // Lines that merely contain `=` are not underlines.
      for (const src of ['Price $a\n= b$ done', 'Solve $x =\n y$ now', 'Price $a\n4 === b$']) {
        const from = src.indexOf('$');
        expect(scan(src), src).toEqual([
          {
            from,
            to: src.indexOf('$', from + 1) + 1,
            raw: src.slice(from, src.indexOf('$', from + 1) + 1),
          },
        ]);
      }
      const code = 'Use `a\n= b` here';
      expect(collectMarkdownCodeSkips(code)).toEqual([{ from: 4, to: 11 }]);
    });

    it('treats a setext `--` underline as a block boundary (#1116)', () => {
      expect(scan('Price $10\n--\nNormal cost$')).toEqual([]);
      expect(scan('Price $10\n   --  \nNormal cost$')).toEqual([]);
      const tick = 'Title `a\n--\nb` and $y$';
      const y = tick.indexOf('$y$');
      expect(collectMarkdownCodeSkips(tick)).toEqual([]);
      expect(scan(tick)).toEqual([{ from: y, to: y + 3, raw: '$y$' }]);
      // `--` inside a line, or followed by other text, is not an underline; nor is a mixed `-=` line.
      for (const src of [
        'Price $a -- b\nc$ done',
        'Price $a\n-- b$ done',
        'Price $a\n-=\nb$ done',
      ]) {
        const from = src.indexOf('$');
        const to = src.indexOf('$', from + 1) + 1;
        expect(scan(src), src).toEqual([{ from, to, raw: src.slice(from, to) }]);
      }
      const code = 'Use `a\n-- b` here';
      expect(collectMarkdownCodeSkips(code)).toEqual([{ from: 4, to: 12 }]);
    });

    it('still renders math that closes on the heading line, and math across a paragraph soft break', () => {
      const heading = '## Energy $E=mc^2$ and `c`\nNormal text';
      expect(scan(heading)).toEqual([inline(heading, '$E=mc^2$')]);
      const code = heading.indexOf('`c`');
      expect(collectMarkdownCodeSkips(heading)).toEqual([{ from: code, to: code + 3 }]);

      const paragraph = 'Sum $a +\nb$ done';
      expect(scan(paragraph)).toEqual([inline(paragraph, '$a +\nb$')]);
      const spanning = 'Use `a\nb` here';
      expect(collectMarkdownCodeSkips(spanning)).toEqual([{ from: 4, to: 9 }]);
    });
  });
});
