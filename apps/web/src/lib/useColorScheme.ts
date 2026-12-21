import { useEffect, useState } from 'react';
import { activeThemeSetting, onThemeChange, resolveColorScheme, type Scheme } from './app-theme';

export type { Scheme };

const query = () => window.matchMedia('(prefers-color-scheme: dark)');

/** The effective light/dark scheme, respecting forced Light/Dark overrides and OS changes (#856). */
export function useColorScheme(): Scheme {
  const [scheme, setScheme] = useState<Scheme>(() =>
    resolveColorScheme(activeThemeSetting().appearance, query().matches),
  );
  useEffect(() => {
    const mq = query();
    const sync = () => setScheme(resolveColorScheme(activeThemeSetting().appearance, mq.matches));
    sync();
    mq.addEventListener('change', sync);
    const stopTheme = onThemeChange(applied => setScheme(applied.scheme));
    return () => {
      mq.removeEventListener('change', sync);
      stopTheme();
    };
  }, []);
  return scheme;
}
