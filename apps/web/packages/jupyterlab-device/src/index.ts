/**
 * A JupyterLab extension that answers `connectDevice(jupyter.comm)` from
 * cdp-kernel cells (ganymede-device's remote transport, docs/protocol.md
 * "Over a Jupyter comm") with the browser fallback: web APIs behind a
 * click-through prompt, and `ui.*` as JupyterLab dialogs (ganymede-ui#1221).
 *
 * Each open notebook answers only the cells it ran (`attachDevice`), and
 * only the browser column of the support table, the remote subset that
 * needs no permission (`browserForward`).
 */
import type { JupyterFrontEnd, JupyterFrontEndPlugin } from '@jupyterlab/application';
import { INotebookTracker, type NotebookPanel } from '@jupyterlab/notebook';
import { browserForward } from '@tlockney/ganymede-device/browser';
import { answerDevice } from '@tlockney/ganymede-device/frontend';
import { shareDevice } from './attach.ts';
import { clickPrompt, dialogPrompt } from './dialogs.ts';
import { watchAll } from './track.ts';

/**
 * Starts answering for `panel`'s kernel until the panel closes. Every view
 * of one notebook shares its session context, and one attachment.
 */
function watch(panel: NotebookPanel): void {
  const session = panel.sessionContext;
  // The session's name is the notebook's file name, and follows a rename;
  // unlike a panel's title, it outlives the view that attached.
  const asker = () => session.name || undefined;
  const attached = shareDevice(session, kernel =>
    answerDevice(kernel, {
      forward: browserForward({ click: clickPrompt(asker), dialog: dialogPrompt(asker) }),
    }),
  );
  panel.disposed.connect(() => attached.dispose());
}

const plugin: JupyterFrontEndPlugin<void> = {
  id: '@tlockney/jupyterlab-ganymede-device:plugin',
  description: 'Answers device calls from cdp-kernel cells with web APIs.',
  autoStart: true,
  requires: [INotebookTracker],
  activate: (_app: JupyterFrontEnd, tracker: INotebookTracker) => {
    watchAll(tracker, watch);
  },
};

export default plugin;
