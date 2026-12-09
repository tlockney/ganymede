import '../test/notebook-env';
import { render } from '@testing-library/react';
import { describe, expect, it } from 'vitest';
import { MAX_HIGHLIGHTED_CODE_LENGTH } from '../lib/highlight-limits';
import { VariableRawText } from './VariableRawText';

const E = '\u001b';

function text(container: HTMLElement): string {
  return container.textContent ?? '';
}

describe('VariableRawText (#1196)', () => {
  it('shows ANSI colors as spans for plain text and the text itself when it has none', () => {
    const colored = render(<VariableRawText text={`${E}[31mred${E}[0m ok`} kind="plain" />);
    expect(text(colored.container)).toBe('red ok');
    expect(colored.container.querySelector('span')?.className).toBe('gn-ansi-fg-1');
    const plain = render(<VariableRawText text="just text" kind="plain" />);
    expect(plain.container.querySelector('span')).toBeNull();
  });

  it('gives bold, dim, italic and underline their classes', () => {
    const { container } = render(<VariableRawText text={`${E}[1;2;3;4m x`} kind="plain" />);
    const span = container.querySelector('span');
    expect(span?.className).toBe('gn-ansi-bold gn-ansi-dim gn-ansi-italic gn-ansi-underline');
    expect(span?.textContent).toBe(' x');
  });

  it('gives a background without a foreground a readable text class', () => {
    const { container } = render(
      <VariableRawText text={`${E}[41ma${E}[0m${E}[43mb${E}[0m${E}[41;37mc${E}[0m`} kind="plain" />,
    );
    const classes = Array.from(container.querySelectorAll('span')).map(s => s.className);
    expect(classes).toEqual([
      'gn-ansi-bg-1 gn-ansi-on-dark',
      'gn-ansi-bg-3 gn-ansi-on-light',
      'gn-ansi-fg-7 gn-ansi-bg-1',
    ]);
  });

  it('gives an rgb background without a foreground a black or white text color', () => {
    const { container } = render(
      <VariableRawText
        text={`${E}[48;2;250;250;250ma${E}[0m${E}[48;2;10;10;10mb${E}[0m`}
        kind="plain"
      />,
    );
    const spans = Array.from(container.querySelectorAll('span')) as HTMLElement[];
    expect(spans.map(s => s.style.color)).toEqual(['rgb(0, 0, 0)', 'rgb(255, 255, 255)']);
  });

  it('renders colored text above the highlight limit as plain text, with no spans', () => {
    const body = 'x'.repeat(MAX_HIGHLIGHTED_CODE_LENGTH);
    const big = `${E}[32m${body}${E}[0m!`;
    const { container } = render(<VariableRawText text={big} kind="plain" />);
    expect(text(container)).toBe(`${body}!`);
    expect(container.querySelector('span')).toBeNull();
    expect(text(container)).not.toContain(E);
  });

  it('renders JSON above the highlight limit as plain text, with no spans', async () => {
    const big = `[${'1,'.repeat(MAX_HIGHLIGHTED_CODE_LENGTH)}1]`;
    const { container } = render(<VariableRawText text={big} kind="json" />);
    await new Promise(resolve => setTimeout(resolve, 100));
    expect(text(container)).toBe(big);
    expect(container.querySelector('span')).toBeNull();
  });
});
