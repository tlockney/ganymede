import { markdownLanguage } from '@codemirror/lang-markdown';
import type { SyntaxNode } from '@lezer/common';
import { Fragment, useMemo, type CSSProperties, type ReactNode } from 'react';
import { AgentHighlightedCode } from './AgentHighlightedCode';

type TableAlign = 'left' | 'center' | 'right' | undefined;

interface RenderContext {
  readonly linkDefs: ReadonlyMap<string, string>;
  readonly inLink: boolean;
  readonly inTableCell: boolean;
}

// eslint-disable-next-line no-control-regex -- intentionally rejects ASCII control bytes
const CONTROL_CHARS_RE = /[\x00-\x1f\x7f]/;
const BR_TAG_RE = /^<\s*br\s*\/?\s*>$/i;

const NAMED_ENTITIES: Record<string, string> = {
  amp: '&',
  lt: '<',
  gt: '>',
  quot: '"',
  apos: "'",
  nbsp: '\u00a0',
  mdash: '\u2014',
  ndash: '\u2013',
  hellip: '\u2026',
  copy: '\u00a9',
  reg: '\u00ae',
  trade: '\u2122',
  times: '\u00d7',
  middot: '\u00b7',
  larr: '\u2190',
  rarr: '\u2192',
};

const EMAIL_AUTOLINK_RE = /^[a-zA-Z0-9.!#$%&'*+=?^_`{|}~-]+@[a-zA-Z0-9-]+(?:\.[a-zA-Z0-9-]+)+$/;

/**
 * Validate a link target URL inside an assistant reply.
 * Only permits explicit `http://`, `https://`, and non-empty `mailto:` URLs
 * (plus `www.` autolinks normalized to `https://`), rejecting `javascript:`,
 * `data:`, `file:`, `ganymede:`, protocol-relative `//...`, same-scheme
 * path-only `http:/...` / `http:foo` URLs, and relative paths.
 */
function isSafeAgentLinkUrl(raw: string): string | null {
  const trimmed = raw.trim();
  if (!trimmed || CONTROL_CHARS_RE.test(trimmed) || trimmed.startsWith('//')) return null;
  const candidate = /^www\./i.test(trimmed) ? `https://${trimmed}` : trimmed;
  try {
    const parsed = new URL(candidate);
    if (parsed.protocol === 'http:' || parsed.protocol === 'https:') {
      if (!/^https?:\/\//i.test(candidate) || !parsed.hostname) return null;
      return parsed.href;
    }
    if (parsed.protocol === 'mailto:') {
      if (!parsed.pathname.trim()) return null;
      return parsed.href;
    }
    return null;
  } catch {
    return null;
  }
}

function decodeHtmlEntity(raw: string): string {
  const inner = raw.slice(1, raw.endsWith(';') ? -1 : raw.length);
  if (inner.startsWith('#')) {
    const isHex = inner[1] === 'x' || inner[1] === 'X';
    const numStr = isHex ? inner.slice(2) : inner.slice(1);
    const code = Number.parseInt(numStr, isHex ? 16 : 10);
    if (
      !Number.isFinite(code) ||
      code <= 0 ||
      code > 0x10ffff ||
      (code >= 0xd800 && code <= 0xdfff)
    ) {
      return '\uFFFD';
    }
    return String.fromCodePoint(code);
  }
  return NAMED_ENTITIES[inner.toLowerCase()] ?? raw;
}

function normalizeLinkLabel(raw: string): string {
  return raw.trim().replace(/\s+/g, ' ').toLowerCase();
}

function stripAngleBrackets(url: string): string {
  const trimmed = url.trim();
  return trimmed.startsWith('<') && trimmed.endsWith('>') ? trimmed.slice(1, -1) : trimmed;
}

function collectLinkDefinitions(root: SyntaxNode, src: string): Map<string, string> {
  const defs = new Map<string, string>();
  const walk = (node: SyntaxNode) => {
    if (node.name === 'LinkReference') {
      const labelNode = node.getChild('LinkLabel');
      const urlNode = node.getChild('URL');
      if (labelNode && urlNode) {
        const rawLabel = src.slice(
          labelNode.from + 1,
          Math.max(labelNode.from + 1, labelNode.to - 1),
        );
        const key = normalizeLinkLabel(rawLabel);
        const safe = isSafeAgentLinkUrl(stripAngleBrackets(src.slice(urlNode.from, urlNode.to)));
        if (key && safe && !defs.has(key)) {
          defs.set(key, safe);
        }
      }
      return;
    }
    for (let c = node.firstChild; c; c = c.nextSibling) {
      walk(c);
    }
  };
  walk(root);
  return defs;
}

function renderTextWithLineBreaks(text: string, keyPrefix: string): ReactNode[] {
  if (!text) return [];
  const parts = text.split('\n');
  if (parts.length === 1) return [text];
  const out: ReactNode[] = [];
  for (let i = 0; i < parts.length; i++) {
    if (i > 0) out.push(<br key={`${keyPrefix}-br-${i}`} />);
    if (parts[i]) out.push(parts[i]);
  }
  return out;
}

function extractInlineCode(node: SyntaxNode, src: string, inTableCell: boolean): string {
  let innerFrom = node.from;
  let innerTo = node.to;
  for (let m = node.firstChild; m; m = m.nextSibling) {
    if (m.name === 'CodeMark') {
      if (m.from === node.from) innerFrom = m.to;
      else if (m.to === node.to) innerTo = m.from;
    }
  }
  const parts: string[] = [];
  let cursor = innerFrom;
  for (let m = node.firstChild; m; m = m.nextSibling) {
    if (m.name !== 'QuoteMark' || m.to <= innerFrom || m.from >= innerTo) continue;
    if (m.from > cursor) parts.push(src.slice(cursor, m.from));
    let next = Math.min(innerTo, Math.max(cursor, m.to));
    if (next < innerTo && src[next] === ' ') next++;
    cursor = next;
  }
  if (cursor < innerTo) {
    parts.push(src.slice(cursor, innerTo));
  }
  let code = parts.join('').replace(/\r?\n/g, ' ');
  if (code.length >= 2 && code.startsWith(' ') && code.endsWith(' ') && /[^ ]/.test(code)) {
    code = code.slice(1, -1);
  }
  if (inTableCell) {
    code = code.replace(/\\\|/g, '|');
  }
  return code;
}

function extractBracketedLabelRange(
  node: SyntaxNode,
  src: string,
  openToken: '[' | '![',
): { from: number; to: number } {
  let labelStart = node.from;
  let labelEnd = node.to;
  for (let m = node.firstChild; m; m = m.nextSibling) {
    if (m.name !== 'LinkMark') continue;
    const tok = src.slice(m.from, m.to);
    if (tok === openToken && m.from === node.from) {
      labelStart = m.to;
    } else if (tok === ']' && m.from >= labelStart) {
      labelEnd = m.from;
      break;
    }
  }
  return { from: labelStart, to: Math.max(labelStart, labelEnd) };
}

function renderInlineRange(
  parent: SyntaxNode,
  src: string,
  rangeFrom: number,
  rangeTo: number,
  ctx: RenderContext,
  keyPrefix: string,
): ReactNode[] {
  const out: ReactNode[] = [];
  let cursor = rangeFrom;
  let idx = 0;

  const pushPlain = (from: number, to: number) => {
    if (to <= from) return;
    out.push(...renderTextWithLineBreaks(src.slice(from, to), `${keyPrefix}-t-${idx++}`));
  };

  for (let c = parent.firstChild; c; c = c.nextSibling) {
    if (c.to <= rangeFrom) continue;
    if (c.from >= rangeTo) break;

    if (c.from > cursor) {
      pushPlain(cursor, c.from);
    }

    const { name, from, to } = c;
    const key = `${keyPrefix}-${idx++}`;

    if (name === 'QuoteMark') {
      let next = Math.max(cursor, to);
      if (next < rangeTo && src[next] === ' ') next++;
      cursor = next;
      continue;
    }

    if (
      name === 'EmphasisMark' ||
      name === 'StrikethroughMark' ||
      name === 'CodeMark' ||
      name === 'HeaderMark' ||
      name === 'TaskMarker'
    ) {
      cursor = Math.max(cursor, to);
      continue;
    }

    if (name === 'StrongEmphasis') {
      out.push(<strong key={key}>{renderInlineRange(c, src, from, to, ctx, key)}</strong>);
    } else if (name === 'Emphasis') {
      out.push(<em key={key}>{renderInlineRange(c, src, from, to, ctx, key)}</em>);
    } else if (name === 'Strikethrough') {
      out.push(<del key={key}>{renderInlineRange(c, src, from, to, ctx, key)}</del>);
    } else if (name === 'InlineCode') {
      out.push(<code key={key}>{extractInlineCode(c, src, ctx.inTableCell)}</code>);
    } else if (name === 'Escape') {
      out.push(src.slice(from + 1, to));
    } else if (name === 'Entity') {
      out.push(decodeHtmlEntity(src.slice(from, to)));
    } else if (name === 'HardBreak') {
      out.push(<br key={key} />);
    } else if (name === 'HTMLTag') {
      const raw = src.slice(from, to);
      if (BR_TAG_RE.test(raw)) {
        out.push(<br key={key} />);
      } else {
        out.push(raw);
      }
    } else if (name === 'Link') {
      const label = extractBracketedLabelRange(c, src, '[');
      const urlNode = c.getChild('URL');
      const refLabelNode = c.getChild('LinkLabel');
      let safeHref: string | null;
      let hasExplicitDestination = false;

      if (urlNode) {
        hasExplicitDestination = true;
        safeHref = isSafeAgentLinkUrl(stripAngleBrackets(src.slice(urlNode.from, urlNode.to)));
      } else if (refLabelNode) {
        const refText = src.slice(
          refLabelNode.from + 1,
          Math.max(refLabelNode.from + 1, refLabelNode.to - 1),
        );
        const refKey =
          normalizeLinkLabel(refText) || normalizeLinkLabel(src.slice(label.from, label.to));
        safeHref = ctx.linkDefs.get(refKey) ?? null;
      } else {
        const shortcutKey = normalizeLinkLabel(src.slice(label.from, label.to));
        safeHref = ctx.linkDefs.get(shortcutKey) ?? null;
      }

      if (safeHref && !ctx.inLink) {
        const linkCtx: RenderContext = { ...ctx, inLink: true };
        out.push(
          <a key={key} href={safeHref} target="_blank" rel="noopener noreferrer">
            {renderInlineRange(c, src, label.from, label.to, linkCtx, key)}
          </a>,
        );
      } else if (hasExplicitDestination) {
        // Unsafe scheme (e.g. javascript:): keep readable label without linking.
        out.push(
          <Fragment key={key}>
            {renderInlineRange(c, src, label.from, label.to, ctx, key)}
          </Fragment>,
        );
      } else {
        pushPlain(from, to);
      }
    } else if (name === 'Autolink' || name === 'URL') {
      const urlNode = name === 'URL' ? c : c.getChild('URL');
      const rawUrl = urlNode ? src.slice(urlNode.from, urlNode.to) : '';
      const candidate =
        name === 'Autolink' && EMAIL_AUTOLINK_RE.test(rawUrl) ? `mailto:${rawUrl}` : rawUrl;
      const safeHref = isSafeAgentLinkUrl(candidate);
      if (safeHref && !ctx.inLink) {
        out.push(
          <a key={key} href={safeHref} target="_blank" rel="noopener noreferrer">
            {rawUrl}
          </a>,
        );
      } else {
        pushPlain(from, to);
      }
    } else if (name === 'Image') {
      // Never auto-load untrusted remote images in agent chat output.
      const alt = extractBracketedLabelRange(c, src, '![');
      const altText = src.slice(alt.from, alt.to).trim();
      out.push(altText || '[image]');
    } else {
      // Render Subscript, Superscript, Emoji, and unknown inline nodes verbatim.
      pushPlain(from, to);
    }

    cursor = Math.max(cursor, to);
  }

  if (cursor < rangeTo) {
    pushPlain(cursor, rangeTo);
  }

  return out;
}

function parseTableAlignments(src: string, delimiterNode: SyntaxNode): TableAlign[] {
  let raw = src.slice(delimiterNode.from, delimiterNode.to).trim();
  if (raw.startsWith('|')) raw = raw.slice(1);
  if (raw.endsWith('|')) raw = raw.slice(0, -1);
  return raw.split('|').map(part => {
    const s = part.trim();
    const left = s.startsWith(':');
    const right = s.endsWith(':');
    if (left && right) return 'center';
    if (right) return 'right';
    if (left) return 'left';
    return undefined;
  });
}

function extractTableRowCells(rowNode: SyntaxNode): Array<SyntaxNode | null> {
  const children: SyntaxNode[] = [];
  for (let c = rowNode.firstChild; c; c = c.nextSibling) {
    if (c.name === 'TableCell' || c.name === 'TableDelimiter') {
      children.push(c);
    }
  }
  let start = 0;
  let end = children.length;
  if (start < end && children[start]!.name === 'TableDelimiter') start++;
  if (end > start && children[end - 1]!.name === 'TableDelimiter') end--;

  const slots: Array<SyntaxNode | null> = [];
  let expectCell = true;
  let sawDelimiter = false;
  for (let i = start; i < end; i++) {
    const child = children[i]!;
    if (child.name === 'TableCell') {
      slots.push(child);
      expectCell = false;
    } else {
      sawDelimiter = true;
      if (expectCell) slots.push(null);
      expectCell = true;
    }
  }
  if (expectCell && (slots.length > 0 || sawDelimiter)) {
    slots.push(null);
  }
  return slots;
}

function renderHeadingContent(
  node: SyntaxNode,
  src: string,
  ctx: RenderContext,
  keyPrefix: string,
): ReactNode[] {
  let start = node.from;
  let end = node.to;
  for (let c = node.firstChild; c; c = c.nextSibling) {
    if (c.name === 'HeaderMark') {
      if (c.from === node.from) {
        start = c.to;
        while (start < end && (src[start] === ' ' || src[start] === '\t')) start++;
      } else if (c.to === node.to) {
        end = c.from;
        while (
          end > start &&
          (src[end - 1] === ' ' ||
            src[end - 1] === '\t' ||
            src[end - 1] === '\n' ||
            src[end - 1] === '\r')
        ) {
          end--;
        }
      }
    }
  }
  return renderInlineRange(node, src, start, end, ctx, keyPrefix);
}

function renderHeading(
  level: number,
  node: SyntaxNode,
  src: string,
  ctx: RenderContext,
  key: string,
): ReactNode {
  const children = renderHeadingContent(node, src, ctx, key);
  switch (level) {
    case 1:
      return <h1 key={key}>{children}</h1>;
    case 2:
      return <h2 key={key}>{children}</h2>;
    case 3:
      return <h3 key={key}>{children}</h3>;
    case 4:
      return <h4 key={key}>{children}</h4>;
    case 5:
      return <h5 key={key}>{children}</h5>;
    default:
      return <h6 key={key}>{children}</h6>;
  }
}

function renderListItem(
  itemNode: SyntaxNode,
  src: string,
  ctx: RenderContext,
  key: string,
): ReactNode {
  const blocks: ReactNode[] = [];
  let isTask = false;
  let idx = 0;

  for (let c = itemNode.firstChild; c; c = c.nextSibling) {
    if (c.name === 'ListMark') continue;
    const childKey = `${key}-${idx++}`;
    if (c.name === 'Task') {
      isTask = true;
      const marker = c.getChild('TaskMarker');
      const markerText = marker ? src.slice(marker.from, marker.to) : '[ ]';
      const checked = markerText === '[x]' || markerText === '[X]';
      let contentFrom = marker ? marker.to : c.from;
      while (contentFrom < c.to && (src[contentFrom] === ' ' || src[contentFrom] === '\t')) {
        contentFrom++;
      }
      blocks.push(
        <div key={childKey} className="agent-md-task">
          <input
            type="checkbox"
            className="agent-md-checkbox"
            checked={checked}
            disabled
            aria-label={checked ? 'Completed task' : 'Incomplete task'}
          />
          <span className="agent-md-task-text">
            {renderInlineRange(c, src, contentFrom, c.to, ctx, childKey)}
          </span>
        </div>,
      );
    } else {
      const rendered = renderBlock(c, src, ctx, childKey);
      if (rendered !== null) blocks.push(rendered);
    }
  }

  return (
    <li key={key} className={isTask ? 'agent-md-task-item' : undefined}>
      {blocks}
    </li>
  );
}

function renderTable(
  tableNode: SyntaxNode,
  src: string,
  ctx: RenderContext,
  key: string,
): ReactNode {
  let alignments: TableAlign[] = [];
  let headerCells: Array<SyntaxNode | null> = [];
  const bodyRows: Array<Array<SyntaxNode | null>> = [];

  for (let c = tableNode.firstChild; c; c = c.nextSibling) {
    if (c.name === 'TableDelimiter') {
      alignments = parseTableAlignments(src, c);
    } else if (c.name === 'TableHeader') {
      headerCells = extractTableRowCells(c);
    } else if (c.name === 'TableRow') {
      bodyRows.push(extractTableRowCells(c));
    }
  }

  const colCount = Math.max(headerCells.length, alignments.length);
  if (colCount === 0) return null;

  const cellCtx: RenderContext = { ...ctx, inTableCell: true };
  const alignStyle = (col: number): CSSProperties | undefined => {
    const align = alignments[col];
    return align ? { textAlign: align } : undefined;
  };

  return (
    <div key={key} className="agent-md-table-wrap">
      <table>
        <thead>
          <tr>
            {Array.from({ length: colCount }, (_, col) => {
              const cell = headerCells[col] ?? null;
              const cellKey = `${key}-h-${col}`;
              return (
                <th key={cellKey} style={alignStyle(col)}>
                  {cell ? renderInlineRange(cell, src, cell.from, cell.to, cellCtx, cellKey) : null}
                </th>
              );
            })}
          </tr>
        </thead>
        {bodyRows.length > 0 && (
          <tbody>
            {bodyRows.map((row, rowIdx) => (
              <tr key={`${key}-r-${rowIdx}`}>
                {Array.from({ length: colCount }, (_, col) => {
                  const cell = row[col] ?? null;
                  const cellKey = `${key}-r-${rowIdx}-c-${col}`;
                  return (
                    <td key={cellKey} style={alignStyle(col)}>
                      {cell
                        ? renderInlineRange(cell, src, cell.from, cell.to, cellCtx, cellKey)
                        : null}
                    </td>
                  );
                })}
              </tr>
            ))}
          </tbody>
        )}
      </table>
    </div>
  );
}

function renderBlock(node: SyntaxNode, src: string, ctx: RenderContext, key: string): ReactNode {
  const { name } = node;

  if (name === 'LinkReference') return null;

  if (name === 'Paragraph') {
    return <p key={key}>{renderInlineRange(node, src, node.from, node.to, ctx, key)}</p>;
  }

  const atxMatch = /^ATXHeading([1-6])$/.exec(name);
  if (atxMatch) {
    return renderHeading(Number(atxMatch[1]), node, src, ctx, key);
  }

  const setextMatch = /^SetextHeading([12])$/.exec(name);
  if (setextMatch) {
    return renderHeading(Number(setextMatch[1]), node, src, ctx, key);
  }

  if (name === 'FencedCode') {
    const infoNode = node.getChild('CodeInfo');
    const info = infoNode ? src.slice(infoNode.from, infoNode.to).trim() : '';
    const lang = info.split(/\s+/)[0] ?? '';
    const codeParts: string[] = [];
    for (let c = node.firstChild; c; c = c.nextSibling) {
      if (c.name === 'CodeText') codeParts.push(src.slice(c.from, c.to));
    }
    const code = codeParts.join('').replace(/\r?\n$/, '');
    return (
      <div key={key} className="agent-md-code-wrap">
        {lang && <div className="agent-md-code-lang">{lang}</div>}
        <pre className="agent-md-pre">
          <AgentHighlightedCode code={code} info={info} />
        </pre>
      </div>
    );
  }

  if (name === 'CodeBlock') {
    const parts: string[] = [];
    for (let c = node.firstChild; c; c = c.nextSibling) {
      if (c.name === 'CodeText') parts.push(src.slice(c.from, c.to));
    }
    const code = (parts.length > 0 ? parts.join('') : src.slice(node.from, node.to)).replace(
      /\r?\n$/,
      '',
    );
    return (
      <div key={key} className="agent-md-code-wrap">
        <pre className="agent-md-pre">
          <code>{code}</code>
        </pre>
      </div>
    );
  }

  if (name === 'Table') {
    return renderTable(node, src, ctx, key);
  }

  if (name === 'BulletList') {
    const items: ReactNode[] = [];
    let idx = 0;
    for (let c = node.firstChild; c; c = c.nextSibling) {
      if (c.name === 'ListItem') items.push(renderListItem(c, src, ctx, `${key}-i-${idx++}`));
    }
    return <ul key={key}>{items}</ul>;
  }

  if (name === 'OrderedList') {
    const items: ReactNode[] = [];
    let start: number | undefined;
    let idx = 0;
    for (let c = node.firstChild; c; c = c.nextSibling) {
      if (c.name !== 'ListItem') continue;
      if (start === undefined) {
        const mark = c.getChild('ListMark');
        const num = mark ? Number.parseInt(src.slice(mark.from, mark.to), 10) : 1;
        start = Number.isFinite(num) ? num : 1;
      }
      items.push(renderListItem(c, src, ctx, `${key}-i-${idx++}`));
    }
    return (
      <ol key={key} start={start !== undefined && start !== 1 ? start : undefined}>
        {items}
      </ol>
    );
  }

  if (name === 'Blockquote') {
    const children: ReactNode[] = [];
    let idx = 0;
    for (let c = node.firstChild; c; c = c.nextSibling) {
      if (c.name === 'QuoteMark') continue;
      const rendered = renderBlock(c, src, ctx, `${key}-q-${idx++}`);
      if (rendered !== null) children.push(rendered);
    }
    return <blockquote key={key}>{children}</blockquote>;
  }

  if (name === 'HorizontalRule') {
    return <hr key={key} />;
  }

  if (name === 'HTMLBlock') {
    const raw = src.slice(node.from, node.to).trim();
    if (!raw) return null;
    return <p key={key}>{renderTextWithLineBreaks(raw, key)}</p>;
  }

  const fallback = src.slice(node.from, node.to).trim();
  if (!fallback) return null;
  return <p key={key}>{renderTextWithLineBreaks(fallback, key)}</p>;
}

/**
 * Renders an assistant Markdown reply synchronously into safe React elements
 * using `@codemirror/lang-markdown`'s Lezer GFM parser (zero `innerHTML`).
 */
export function AgentMarkdown({ text }: { text: string }) {
  const nodes = useMemo(() => {
    const normalized = text.replace(/\r\n?/g, '\n');
    const tree = markdownLanguage.parser.parse(normalized);
    const root = tree.topNode;
    const ctx: RenderContext = {
      linkDefs: collectLinkDefinitions(root, normalized),
      inLink: false,
      inTableCell: false,
    };
    const blocks: ReactNode[] = [];
    let idx = 0;
    for (let c = root.firstChild; c; c = c.nextSibling) {
      const rendered = renderBlock(c, normalized, ctx, `b-${idx++}`);
      if (rendered !== null) blocks.push(rendered);
    }
    return blocks;
  }, [text]);

  return <div className="agent-md">{nodes}</div>;
}
