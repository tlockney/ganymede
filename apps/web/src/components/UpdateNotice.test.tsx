import { render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { describe, expect, it, vi } from 'vitest';
import { UpdateNotice } from './UpdateNotice';

describe('UpdateNotice (#826)', () => {
  it('names the running version, new version, and ganymede update command as a polite status', () => {
    render(<UpdateNotice running="0.18.0" latest="0.19.0" onDismiss={vi.fn()} />);
    const notice = screen.getByRole('status', { name: 'Server update available' });
    expect(notice).toHaveTextContent(
      'Ganymede 0.19.0 is available (running 0.18.0). Run ganymede update.',
    );
    expect(screen.queryByRole('alert')).not.toBeInTheDocument();
  });

  it('calls onDismiss when Dismiss is clicked', async () => {
    const onDismiss = vi.fn();
    render(<UpdateNotice running="0.18.0" latest="0.19.0" onDismiss={onDismiss} />);
    await userEvent.click(screen.getByRole('button', { name: 'Dismiss' }));
    expect(onDismiss).toHaveBeenCalledOnce();
  });
});
