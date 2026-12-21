import { useState } from 'react';
import { notificationAccess, requestBrowserPermission } from '../lib/journal-notify-deliver';

export const ALLOW_NOTIFICATIONS_LABEL = 'Allow notifications';

/**
 * Journal notifications need the browser's permission, which only a click
 * can ask for (#1391). Shown in a browser that hasn't been asked; the apps
 * ask the system when the first one is shown, and a browser that decided
 * needs nothing here.
 */
export function AllowNotifications() {
  const [access, setAccess] = useState(notificationAccess);
  if (access !== 'default') return null;
  return (
    <button
      type="button"
      className="journal-notify-allow"
      onClick={() => {
        void requestBrowserPermission().finally(() => setAccess(notificationAccess()));
      }}
    >
      {ALLOW_NOTIFICATIONS_LABEL}
    </button>
  );
}
