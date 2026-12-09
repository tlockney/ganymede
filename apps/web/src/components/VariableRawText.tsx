import { useEffect, useState, type CSSProperties, type ReactNode } from 'react';
import {
  ansiRunClass,
  hasAnsi,
  parseAnsi,
  stripAnsi,
  type AnsiColor,
  type AnsiRun,
} from '../lib/ansi';
import type { HighlightRun } from '../lib/code-highlight';
import { MAX_HIGHLIGHTED_CODE_LENGTH } from '../lib/highlight-limits';

type Props = {
  readonly text: string;
  /** `json` text is syntax highlighted; anything else shows its ANSI colors, if it has any. */
  readonly kind: 'json' | 'plain' | 'fallback';
};

type Highlighted = { readonly text: string; readonly runs: readonly HighlightRun[] | null };

/** Black or white, whichever reads better on `#rrggbb`. */
function textOn(rgb: string): string {
  const lin = (offset: number) => {
    const v = parseInt(rgb.slice(offset, offset + 2), 16) / 255;
    return v <= 0.03928 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4;
  };
  const luminance = 0.2126 * lin(1) + 0.7152 * lin(3) + 0.0722 * lin(5);
  return luminance > 0.179 ? '#000000' : '#ffffff';
}

function rgbOf(color: AnsiColor | undefined): string | undefined {
  return color && 'rgb' in color ? color.rgb : undefined;
}

function runStyle(run: AnsiRun): CSSProperties | undefined {
  const background = rgbOf(run.bg);
  const color = rgbOf(run.fg) ?? (!run.fg && background ? textOn(background) : undefined);
  if (!color && !background) return undefined;
  return { ...(color ? { color } : {}), ...(background ? { backgroundColor: background } : {}) };
}

/** `text` with its SGR colors and styles as spans: text and elements, never `innerHTML`. */
export function AnsiText({ text }: { readonly text: string }): ReactNode {
  return parseAnsi(text).map((run, index) => {
    const className = ansiRunClass(run);
    const style = runStyle(run);
    return className || style ? (
      <span key={index} className={className} style={style}>
        {run.text}
      </span>
    ) : (
      run.text
    );
  });
}

/**
 * The Raw view's text (#1196). JSON is highlighted with the notebook's own highlighter, as
 * agent code fences are (#1139): plain until the lazy grammar arrives, and plain above
 * `MAX_HIGHLIGHTED_CODE_LENGTH`. Other text shows the terminal colors a kernel put in it.
 * Text without either renders as it is.
 */
export function VariableRawText({ text, kind }: Props): ReactNode {
  const highlight =
    kind === 'json' && text.length > 0 && text.length <= MAX_HIGHLIGHTED_CODE_LENGTH;
  const [result, setResult] = useState<Highlighted | null>(null);

  useEffect(() => {
    if (!highlight) return;
    // A later text or an unmount makes this result stale; it is dropped, not shown.
    let cancelled = false;
    import('../lib/code-highlight')
      .then(({ highlightCodeRuns, mountSyntaxHighlightStyles, resolveCodeLanguage }) => {
        mountSyntaxHighlightStyles();
        const spec = resolveCodeLanguage('json');
        return spec ? highlightCodeRuns(text, spec) : null;
      })
      .then(runs => {
        if (!cancelled) setResult({ text, runs });
      })
      .catch(() => {
        if (!cancelled) setResult({ text, runs: null });
      });
    return () => {
      cancelled = true;
    };
  }, [highlight, text]);

  if (text.length > MAX_HIGHLIGHTED_CODE_LENGTH) {
    // Thousands of spans cost more than the colors are worth: plain text, escapes gone.
    return stripAnsi(text);
  }
  if (highlight) {
    if (result && result.text === text && result.runs) {
      return result.runs.map((run, index) =>
        run.className ? (
          <span key={index} className={run.className}>
            {run.text}
          </span>
        ) : (
          run.text
        ),
      );
    }
    return text;
  }
  return hasAnsi(text) ? <AnsiText text={text} /> : text;
}
