import { appCommands, exposeHooks, requestAppCommands } from './native';
import { registerAppCommands } from './shortcuts';

/**
 * Starts the page the apps' Settings › Shortcuts loads (`view=shortcuts`,
 * #332) as far as the app's own commands go (#1169). It has no notebook, so
 * the app's list doesn't arrive as it does for a notebook page: this gives
 * the page the `app-commands` command the app calls, and asks the app for
 * the list (a browser has no app to ask). Returns the function that stops it.
 */
export function startShortcutsPage(): () => void {
  const stop = exposeHooks({
    save: async () => false,
    command: async (id, arg) => {
      if (id !== 'app-commands') return false;
      const list = appCommands(arg);
      if (!list) return false;
      registerAppCommands(list);
      return true;
    },
    call: async () => undefined,
  });
  requestAppCommands();
  return stop;
}
