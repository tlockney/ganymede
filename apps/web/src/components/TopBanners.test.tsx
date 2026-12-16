import { render } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { TOP_BANNERS_HEIGHT, TopBanners } from './TopBanners';

afterEach(() => vi.unstubAllGlobals());

describe('TopBanners', () => {
  it('publishes its height on its parent, and clears it when it goes', () => {
    vi.spyOn(HTMLElement.prototype, 'offsetHeight', 'get').mockReturnValue(72);
    const { container, unmount } = render(
      <TopBanners>
        <div>banner</div>
      </TopBanners>,
    );
    const parent = container;
    expect(parent.style.getPropertyValue(TOP_BANNERS_HEIGHT)).toBe('72px');
    unmount();
    expect(parent.style.getPropertyValue(TOP_BANNERS_HEIGHT)).toBe('');
  });

  it('follows the height as the banners change', () => {
    let height = 30;
    vi.spyOn(HTMLElement.prototype, 'offsetHeight', 'get').mockImplementation(() => height);
    let notify: () => void = () => {};
    vi.stubGlobal(
      'ResizeObserver',
      class {
        constructor(cb: () => void) {
          notify = cb;
        }
        observe() {}
        disconnect() {}
      },
    );
    const { container } = render(
      <TopBanners>
        <div>banner</div>
      </TopBanners>,
    );
    expect(container.style.getPropertyValue(TOP_BANNERS_HEIGHT)).toBe('30px');
    height = 90;
    notify();
    expect(container.style.getPropertyValue(TOP_BANNERS_HEIGHT)).toBe('90px');
  });
});
