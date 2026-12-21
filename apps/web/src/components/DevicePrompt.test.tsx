import { render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { describe, expect, it, vi } from 'vitest';
import type { DevicePromptState } from '../lib/device-remote';
import { DevicePrompt } from './DevicePrompt';

function prompt(extra: Partial<DevicePromptState> = {}): DevicePromptState {
  return { label: 'Copy to clipboard', accept: vi.fn(), dismiss: vi.fn(), ...extra };
}

describe('DevicePrompt', () => {
  it('offers to mute the host for the session (#1222), which neither runs nor dismisses the call', async () => {
    const mute = vi.fn();
    const p = prompt({ asker: 'Io.ipynb', mute: { name: 'mini:8888', mute } });
    render(<DevicePrompt prompt={p} />);
    await userEvent.click(screen.getByRole('button', { name: 'Mute mini:8888 for this session' }));
    expect(mute).toHaveBeenCalledOnce();
    expect(p.accept).not.toHaveBeenCalled();
    expect(p.dismiss).not.toHaveBeenCalled();
  });

  it('has no mute button without one', () => {
    render(<DevicePrompt prompt={prompt()} />);
    expect(screen.getByRole('button', { name: 'Copy to clipboard' })).toBeTruthy();
    expect(screen.queryByRole('button', { name: /^Mute / })).toBeNull();
  });
});
