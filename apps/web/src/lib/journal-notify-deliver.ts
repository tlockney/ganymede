/**
 * Showing a journal notification (#1391).
 *
 * In the Apple apps the page posts it to the app's `notify` handler, which
 * uses UNUserNotificationCenter and asks permission the first time. In a
 * plain browser the Notification API is used only when permission is
 * already granted, which the person gives with the "Allow notifications"
 * control (`requestBrowserPermission`, a click); with it not granted
 * nothing is shown, the page never prompts by itself.
 */
import { canNotifyNatively, postNotification, type NativeNotification } from './native';

export type Delivery = 'native' | 'browser' | 'skipped';

type BrowserNotifications = {
  permission: NotificationPermission;
  requestPermission(): Promise<NotificationPermission>;
};

const browserApi = (): BrowserNotifications | undefined =>
  typeof Notification === 'undefined' ? undefined : Notification;

/** Show `notification`; clicking a browser one brings its window forward. */
export function deliverNotification(notification: NativeNotification): Delivery {
  if (postNotification(notification)) return 'native';
  if (browserApi()?.permission !== 'granted') return 'skipped';
  try {
    const shown = new Notification(notification.title, {
      body: notification.body,
      tag: notification.id,
    });
    shown.onclick = () => {
      window.focus();
      shown.close();
    };
    return 'browser';
  } catch {
    // Some browsers refuse `new Notification` (an Android page needs a service worker).
    return 'skipped';
  }
}

/**
 * What notifications can do here: `native` in the apps, which ask the
 * system themselves; otherwise the browser's permission, or `unsupported`.
 */
export type NotificationAccess = 'native' | NotificationPermission | 'unsupported';

export function notificationAccess(): NotificationAccess {
  if (canNotifyNatively()) return 'native';
  return browserApi()?.permission ?? 'unsupported';
}

/**
 * Called when the person turns the setting on in a browser: the one place
 * the page asks. False when the browser can't or the person said no.
 */
export async function requestBrowserPermission(): Promise<boolean> {
  // The apps ask through the system the first time one is shown.
  if (canNotifyNatively()) return false;
  const api = browserApi();
  if (!api) return false;
  if (api.permission === 'granted') return true;
  if (api.permission === 'denied') return false;
  try {
    return (await api.requestPermission()) === 'granted';
  } catch {
    return false;
  }
}
