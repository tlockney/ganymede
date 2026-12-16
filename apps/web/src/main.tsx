// First: Lumino reads the platform when a key binding is made (#1378).
import './lib/apple-keys';
import React from 'react';
import ReactDOM from 'react-dom/client';
import { registerSW } from 'virtual:pwa-register';
import { App } from './App';
import { ShortcutsSheet } from './components/ShortcutsSheet';
import { startTheme } from './lib/app-theme';
import { startCodeFont } from './lib/code-font';
import { startCrashReports } from './lib/crash-reports';
import { startHardwareKeys } from './lib/hardware-keys';
import { untrackRequestStatuses } from './lib/kernel-status';
import { isNativeApp } from './lib/native';
import { startShortcutsPage } from './lib/shortcuts-page';

import './styles/app.css';
import './styles/jupyter.css';

registerSW({ immediate: true });
// Before any kernel connects: a debug or interrupt request's statuses
// aren't the kernel's (#485).
untrackRequestStatuses();
// The UI theme and appearance (#856): the app's choice, or this browser's.
startTheme();
// The code font (#354): the app's choice, or this browser's.
startCodeFont();
// Only when the user turned reports on (#319); otherwise the SDK isn't loaded.
void startCrashReports();
// The iPad app hands the page the hardware keys WebKit doesn't (#1347).
if (isNativeApp()) startHardwareKeys();

// The Apple apps' Settings › Shortcuts (#332) shows only the shortcuts.
const shortcutsOnly = new URLSearchParams(window.location.search).get('view') === 'shortcuts';
if (shortcutsOnly) {
  document.documentElement.classList.add('shortcuts-only');
  // The app lists its own commands here too, so their keys can be set (#1169).
  startShortcutsPage();
}

ReactDOM.createRoot(document.getElementById('root') as HTMLElement).render(
  <React.StrictMode>
    {shortcutsOnly ? <ShortcutsSheet embedded onClose={() => {}} /> : <App />}
  </React.StrictMode>,
);
