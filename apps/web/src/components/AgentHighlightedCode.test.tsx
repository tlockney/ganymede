import '../test/notebook-env';
import { render, waitFor } from '@testing-library/react';
import { describe, expect, it } from 'vitest';
import { AgentHighlightedCode } from './AgentHighlightedCode';

describe('AgentHighlightedCode', () => {
  it('starts as plain text and then colors a known language', async () => {
    const code = 'const answer = 42;';
    const { container } = render(<AgentHighlightedCode code={code} info="ts" />);

    // Plain text immediately, before the lazy grammar has loaded.
    expect(container.querySelectorAll('code span')).toHaveLength(0);
    expect(container.querySelector('code')?.textContent).toBe(code);

    // The first test loads the TypeScript grammar cold, which can take over
    // waitFor's default second.
    await waitFor(
      () => {
        expect(container.querySelectorAll('code span').length).toBeGreaterThan(0);
      },
      { timeout: 5000 },
    );
    expect(container.querySelector('code')?.textContent).toBe(code);
  });

  it('leaves unknown languages and plain-text labels as one text node', async () => {
    for (const info of ['definitely-not-a-language', 'text', '']) {
      const { container, unmount } = render(<AgentHighlightedCode code="hello" info={info} />);
      await Promise.resolve();
      expect(container.querySelectorAll('code span')).toHaveLength(0);
      expect(container.querySelector('code')?.textContent).toBe('hello');
      unmount();
    }
  });

  it('leaves very long fences plain', async () => {
    const long = 'const x = 1;'.repeat(2000);
    const { container } = render(
      <>
        <AgentHighlightedCode code="const x = 1;" info="ts" />
        <AgentHighlightedCode code={long} info="ts" />
      </>,
    );
    const [short, big] = Array.from(container.querySelectorAll('code'));
    // Once the grammar has colored the short fence, the long one has had its
    // turn too: it is over the limit, so it stays one text node.
    await waitFor(() => {
      expect(short?.querySelectorAll('span').length).toBeGreaterThan(0);
    });
    await new Promise(resolve => setTimeout(resolve, 0));
    expect(big?.querySelectorAll('span')).toHaveLength(0);
    expect(big?.textContent).toBe(long);
  });

  it('never renders HTML from the fence', async () => {
    const code = '<img src=x onerror="alert(1)">\nconst x = 1;';
    const { container } = render(<AgentHighlightedCode code={code} info="ts" />);
    await waitFor(() => {
      expect(container.querySelectorAll('code span').length).toBeGreaterThan(0);
    });
    expect(container.querySelector('img')).toBeNull();
    expect(container.querySelector('code')?.textContent).toBe(code);
  });
});
