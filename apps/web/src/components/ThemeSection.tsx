import {
  APPEARANCES,
  THEMES,
  resolveColorScheme,
  systemPrefersDark,
  type Appearance,
  type ThemeSetting,
} from '../lib/app-theme';

type Props = {
  value: ThemeSetting;
  onChange(next: ThemeSetting): void;
};

/**
 * The browser's theme and appearance settings (#856): curated themes with
 * light/dark swatch previews plus a System / Light / Dark appearance override.
 * The Apple apps show their own picker in native Settings › Appearance.
 */
export function ThemeSection({ value, onChange }: Props) {
  const previewScheme = resolveColorScheme(value.appearance, systemPrefersDark());
  const update = (patch: Partial<ThemeSetting>) => onChange({ ...value, ...patch });

  return (
    <section>
      <h3>Appearance</h3>
      <div className="form-rows">
        <div className="theme-row">
          <span className="theme-row-label" id="theme-appearance-label">
            Mode
          </span>
          <div
            className="theme-appearance-group"
            role="radiogroup"
            aria-labelledby="theme-appearance-label"
          >
            {APPEARANCES.map(option => {
              const selected = value.appearance === option.id;
              return (
                <button
                  key={option.id}
                  type="button"
                  role="radio"
                  aria-checked={selected}
                  className={`theme-appearance-option${selected ? ' selected' : ''}`}
                  onClick={() => update({ appearance: option.id as Appearance })}
                >
                  {option.name}
                </button>
              );
            })}
          </div>
        </div>
        <div className="theme-grid" role="radiogroup" aria-label="Theme">
          {THEMES.map(theme => {
            const selected = value.theme === theme.id;
            const swatches = theme.swatches[previewScheme];
            return (
              <button
                key={theme.id}
                type="button"
                role="radio"
                aria-checked={selected}
                className={`theme-card${selected ? ' selected' : ''}`}
                data-theme-choice={theme.id}
                onClick={() => update({ theme: theme.id })}
              >
                <span className="theme-swatches" aria-hidden="true">
                  {swatches.map((hex, index) => (
                    <span key={index} className="theme-swatch" style={{ backgroundColor: hex }} />
                  ))}
                </span>
                <span className="theme-card-name">{theme.name}</span>
                <span className="theme-card-desc">{theme.description}</span>
              </button>
            );
          })}
        </div>
      </div>
    </section>
  );
}
