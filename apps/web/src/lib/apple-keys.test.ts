import { afterEach, describe, expect, it, vi } from 'vitest';
import { CommandRegistry } from '@lumino/commands';
import { Platform } from '@lumino/domutils';

describe('apple-keys (#1378)', () => {
  const wasMac = Platform.IS_MAC;

  afterEach(() => {
    Reflect.set(Platform, 'IS_MAC', wasMac);
    vi.restoreAllMocks();
    vi.resetModules();
  });

  /** Imports a fresh copy of the module with `navigator.platform` as given. */
  async function load(platform: string) {
    Reflect.set(Platform, 'IS_MAC', false);
    vi.spyOn(navigator, 'platform', 'get').mockReturnValue(platform);
    vi.resetModules();
    const { Platform: fresh } = await import('@lumino/domutils');
    const apple = await import('./apple-keys');
    return { apple, fresh };
  }

  it.each(['iPhone', 'iPad', 'iPod', 'MacIntel'])('makes %s a Mac for Lumino', async platform => {
    const { apple, fresh } = await load(platform);
    expect(apple.IS_APPLE).toBe(true);
    expect(fresh.IS_MAC).toBe(true);
    // Accel is ⌘ and a binding formats as Mac glyphs.
    const { CommandRegistry: Registry } = await import('@lumino/commands');
    expect(Registry.formatKeystroke('Accel Alt /')).toBe('⌥ ⌘ /');
  });

  it('leaves Linux alone', async () => {
    const { apple, fresh } = await load('Linux x86_64');
    expect(apple.IS_APPLE).toBe(false);
    expect(fresh.IS_MAC).toBe(false);
    expect(CommandRegistry.formatKeystroke('Accel Alt /')).toBe('Ctrl+Alt+/');
  });

  it('is what shortcuts.ts imports, so its IS_MAC agrees', async () => {
    const { fresh } = await load('iPhone');
    const shortcuts = await import('./shortcuts');
    expect(shortcuts.IS_MAC).toBe(true);
    expect(fresh.IS_MAC).toBe(true);
  });
});
