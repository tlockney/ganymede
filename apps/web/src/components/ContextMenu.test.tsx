import { render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { describe, expect, it, vi } from 'vitest';
import { ContextMenu } from './ContextMenu';

describe('ContextMenu', () => {
  it('portals into document.body so ancestor backdrop-filter cannot clip or offset it (#927)', () => {
    const { container } = render(
      <div className="toolbar" style={{ backdropFilter: 'blur(24px)' }}>
        <ContextMenu
          at={{ x: 120, y: 40 }}
          label="More"
          items={[{ label: 'Save', onSelect: vi.fn() }]}
          onClose={vi.fn()}
        />
      </div>,
    );

    expect(container.querySelector('.popup-menu-backdrop')).toBeNull();
    const menu = screen.getByRole('menu', { name: 'More' });
    expect(menu.closest('.toolbar')).toBeNull();
    expect(menu.parentElement).toHaveClass('popup-menu-backdrop');
    expect(menu.parentElement?.parentElement).toBe(document.body);
  });

  it('positions under an anchor element in viewport coordinates and clamps to window bounds', () => {
    const anchor = document.createElement('button');
    document.body.appendChild(anchor);
    vi.spyOn(anchor, 'getBoundingClientRect').mockReturnValue({
      top: 10,
      right: 1260,
      bottom: 42,
      left: 1220,
      width: 40,
      height: 32,
      x: 1220,
      y: 10,
      toJSON: () => ({}),
    });

    const originalWidth = window.innerWidth;
    const originalHeight = window.innerHeight;
    Object.defineProperty(window, 'innerWidth', { value: 1280, configurable: true });
    Object.defineProperty(window, 'innerHeight', { value: 820, configurable: true });
    vi.spyOn(HTMLElement.prototype, 'getBoundingClientRect').mockImplementation(function (
      this: HTMLElement,
    ) {
      if (this === anchor) {
        return {
          top: 10,
          right: 1260,
          bottom: 42,
          left: 1220,
          width: 40,
          height: 32,
          x: 1220,
          y: 10,
          toJSON: () => ({}),
        };
      }
      return {
        top: 0,
        right: 220,
        bottom: 180,
        left: 0,
        width: 220,
        height: 180,
        x: 0,
        y: 0,
        toJSON: () => ({}),
      };
    });

    try {
      render(
        <ContextMenu
          at={anchor}
          label="Share"
          items={[{ label: 'Download Notebook', onSelect: vi.fn() }]}
          onClose={vi.fn()}
        />,
      );
      const menu = screen.getByRole('menu', { name: 'Share' });
      expect(menu.style.top).toBe('46px');
      expect(menu.style.left).toBe('1040px');
    } finally {
      vi.restoreAllMocks();
      Object.defineProperty(window, 'innerWidth', { value: originalWidth, configurable: true });
      Object.defineProperty(window, 'innerHeight', { value: originalHeight, configurable: true });
      anchor.remove();
    }
  });

  it('closes on Escape and backdrop pointerdown, restoring focus to the opener', async () => {
    const opener = document.createElement('button');
    document.body.appendChild(opener);
    opener.focus();

    const onClose = vi.fn();
    render(
      <ContextMenu
        at={{ x: 20, y: 20 }}
        label="File"
        items={[
          { label: 'Rename', onSelect: vi.fn() },
          { label: 'Delete', onSelect: vi.fn(), destructive: true },
        ]}
        onClose={onClose}
      />,
    );

    expect(screen.getByRole('menuitem', { name: 'Rename' })).toHaveFocus();
    await userEvent.keyboard('{Escape}');
    expect(onClose).toHaveBeenCalledTimes(1);
    expect(opener).toHaveFocus();

    await userEvent.pointer({
      keys: '[MouseLeft]',
      target: document.querySelector('.popup-menu-backdrop')!,
    });
    expect(onClose).toHaveBeenCalledTimes(2);
    opener.remove();
  });
});
