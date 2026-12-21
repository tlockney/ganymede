import { UPDATE_COMMAND } from '../lib/update-notice';

type Props = {
  running: string;
  latest: string;
  onDismiss(): void;
};

/**
 * Unobtrusive notice in the web UI when `GET /api/update` reports a newer
 * `ganymede` release (#826). Names the running and new versions, tells the
 * user to run `ganymede update`, and is dismissible per target version.
 */
export function UpdateNotice({ running, latest, onDismiss }: Props) {
  return (
    <div className="update-notice" role="status" aria-label="Server update available">
      <span className="update-notice-dot" aria-hidden="true" />
      <span className="update-notice-text">
        Ganymede <strong>{latest}</strong> is available (running {running}). Run{' '}
        <code className="update-notice-cmd">{UPDATE_COMMAND}</code>.
      </span>
      <button
        type="button"
        className="update-notice-dismiss"
        aria-label="Dismiss"
        title="Dismiss"
        onClick={onDismiss}
      >
        ×
      </button>
    </div>
  );
}
