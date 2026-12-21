/**
 * JupyterLab's notebook, used as a library.
 *
 * Inside JupyterLab these pieces come from plugins (rendermime, the
 * CodeMirror registries, the notebook commands and their shortcuts). The app
 * has no plugin system, so they're built here once and shared by every open
 * notebook. Only what a notebook needs: no file browser, launcher, menus,
 * settings registry or document manager.
 *
 * `attachEditing` adds what the completer, tooltip, document search and cell
 * toolbar extensions would: Tab completion and Shift+Tab inspection from the
 * kernel, find in notebook, and the active cell's toolbar.
 */
import { LanguageDescription } from '@codemirror/language';
import { fillColor } from '@jupyter/web-components';
import type { IYText } from '@jupyter/ydoc';
import type { ISessionContext } from '@jupyterlab/apputils';
import { CellToolbarTracker } from '@jupyterlab/cell-toolbar';
import type { Cell } from '@jupyterlab/cells';
import type { CodeEditor } from '@jupyterlab/codeeditor';
import {
  CodeMirrorEditorFactory,
  CodeMirrorMimeTypeService,
  EditorExtensionRegistry,
} from '@jupyterlab/codemirror';
import {
  CompletionProviderManager,
  ContextCompleterProvider,
  KernelCompleterProvider,
} from '@jupyterlab/completer';
import { PathExt, Text } from '@jupyterlab/coreutils';
import { SearchDocumentModel, SearchDocumentView } from '@jupyterlab/documentsearch';
import {
  Notebook,
  NotebookActions,
  type NotebookMode,
  NotebookPanel,
  NotebookSearchProvider,
  StaticNotebook,
  runCell,
  setCellExecutor,
} from '@jupyterlab/notebook';
import {
  type IRenderMimeRegistry,
  RenderMimeRegistry,
  standardRendererFactories,
} from '@jupyterlab/rendermime';
import type { IRenderMime } from '@jupyterlab/rendermime-interfaces';
import type { Contents } from '@jupyterlab/services';
import { createMarkdownParser } from '@jupyterlab/markedparser-extension';
import { MathJaxTypesetter } from '@jupyterlab/mathjax-extension';
import javascriptExtension from '@jupyterlab/javascript-extension';
import jsonExtension from '@jupyterlab/json-extension';
import { Tooltip } from '@jupyterlab/tooltip';
import { ObservableList } from '@jupyterlab/observables';
import {
  type LabIcon,
  ToolbarButton,
  duplicateIcon,
  ellipsesIcon,
  moveDownIcon,
  moveUpIcon,
} from '@jupyterlab/ui-components';
import { CommandRegistry } from '@lumino/commands';
import type { JSONObject } from '@lumino/coreutils';
import { type Message, MessageLoop } from '@lumino/messaging';
import { DisposableDelegate, DisposableSet, type IDisposable } from '@lumino/disposable';
import { Widget } from '@lumino/widgets';
import { canCollapse, expandAll } from './code-collapse';
import { installOutputFrames } from './output-frames';
import { installTableOutput } from './table-output';
import { installVegaOutput } from './vega-output';
import { bindShortcuts, SHOW_SHORTCUTS_EVENT } from './shortcuts';
import { dismissSignatureHelp, SIGNATURE_OPEN } from './language-editor';

// JupyterLab's own stylesheets for the notebook and everything it pulls in
// (cells, output area, CodeMirror, Lumino). Theme variables are injected
// separately; see `src/lib/theme.ts`.
import '@jupyterlab/notebook/style/index.js';
// Not mathjax-extension's style/index.js: that pulls in JupyterLab's whole
// application stylesheet, Font Awesome included.
import '@jupyterlab/mathjax-extension/style/base.css';
import '@jupyterlab/javascript-extension/style/index.js';
import '@jupyterlab/json-extension/style/index.js';
import '@jupyterlab/completer/style/index.js';
import '@jupyterlab/tooltip/style/index.js';
import '@jupyterlab/documentsearch/style/index.js';
import '@jupyterlab/cell-toolbar/style/index.js';

import {
  createEditorExtensions,
  editorLanguages,
  editorThemes,
  sharedModelBinding,
} from './editor-setup';
import { liveMarkdownPreview, liveMarkdownResolver } from './markdown-preview';
import { wrapCode } from './wrap-code';

const languages = editorLanguages;
const themes = editorThemes;

const latexTypesetter = new MathJaxTypesetter();

const findCodeLanguage = (info: string): LanguageDescription | null => {
  const found = languages.findBest(info, false);
  return found instanceof LanguageDescription ? found : null;
};

const extensions = createEditorExtensions(registry => {
  // Bind each editor to its cell's shared model, as JupyterLab's
  // codemirror-extension plugin does; without it edits never reach the model.
  registry.addExtension({
    name: 'shared-model-binding',
    factory: options => {
      const shared = options.model.sharedModel as IYText;
      return EditorExtensionRegistry.createImmutableExtension(sharedModelBinding(shared));
    },
  });

  // Live Markdown preview (#672, #673): only Markdown cells' editors, and only while
  // its switch is on (the extension itself follows the switch).
  registry.addExtension({
    name: 'live-markdown-preview',
    factory: options => {
      const shared = options.model.sharedModel as {
        cell_type?: string;
        getAttachments?: () => unknown;
        changed?: {
          connect: (fn: (_sender: unknown, args: { attachmentsChange?: unknown }) => void) => void;
          disconnect: (
            fn: (_sender: unknown, args: { attachmentsChange?: unknown }) => void,
          ) => void;
        };
      };
      if (shared.cell_type !== 'markdown') return null;
      return EditorExtensionRegistry.createImmutableExtension(
        liveMarkdownPreview({
          codeLanguages: findCodeLanguage,
          latexTypesetter,
          attachments: () => shared.getAttachments?.(),
          onAttachmentsChange: listener => {
            const slot = shared.changed;
            if (!slot) return () => {};
            const onChange = (_: unknown, args: { attachmentsChange?: unknown }) => {
              if (args.attachmentsChange) listener();
            };
            slot.connect(onChange);
            return () => slot.disconnect(onChange);
          },
        }),
      );
    },
  });

  // Wrap Code (#813): every editor follows the switch.
  registry.addExtension({
    name: 'wrap-code',
    factory: () => EditorExtensionRegistry.createImmutableExtension(wrapCode()),
  });
});

// Keep `themes` referenced in case any future setup reads it directly.
void themes;

const editorServices = {
  factory: new CodeMirrorEditorFactory({ extensions, languages }),
  mimeTypes: new CodeMirrorMimeTypeService(languages),
};

// One executor for every notebook; JupyterLab sets it from a plugin and
// warns on each run when nothing has.
setCellExecutor({ runCell });

/** The default renderers plus JupyterLab's default MIME extensions. */
const mimeExtensions: IRenderMime.IExtension[] = [javascriptExtension, jsonExtension].flatMap(
  e => (Array.isArray(e) ? e : [e]) as IRenderMime.IExtension[],
);

const baseRendermime = new RenderMimeRegistry({
  initialFactories: standardRendererFactories,
  markdownParser: createMarkdownParser(languages),
  latexTypesetter,
});
for (const extension of mimeExtensions) {
  baseRendermime.addFactory(extension.rendererFactory, extension.rank);
}
// HTML and JavaScript outputs in sandboxed frames, not the app's document.
installOutputFrames(baseRendermime);
// Tables from jupyter.table and jupyter.sql (ganymede#747).
installTableOutput(baseRendermime);
// Vega-Lite and Vega charts, from altair and other kernels (ganymede#1096).
installVegaOutput(baseRendermime);

/**
 * JupyterLab's resolver, with `resolveUrl` that doesn't read Node's `process`.
 * Upstream calls `PathExt.resolve`, which asks `process.cwd()` for a relative
 * path; JupyterLab's webpack build provides `process`, this Vite build doesn't
 * (#704). Joining onto '/' and normalizing gives what upstream returns with a
 * cwd of '/': `..` clamped at the root, no trailing slash.
 */
export class UrlResolver extends RenderMimeRegistry.UrlResolver {
  override resolveUrl(url: string): Promise<string> {
    if (!this.isLocal(url)) return Promise.resolve(url);
    const joined = PathExt.normalize(PathExt.join('/', encodeURI(PathExt.dirname(this.path)), url));
    // `resolve` drops a trailing slash; `join` keeps it.
    return Promise.resolve(joined.replace(/\/$/, ''));
  }
}

/**
 * A rendermime registry for one notebook: relative links and images in
 * Markdown and HTML resolve against the notebook's folder.
 */
export function createRendermime(path: string, contents: Contents.IManager): IRenderMimeRegistry {
  return baseRendermime.clone({
    resolver: new UrlResolver({ path, contents }),
  });
}

/**
 * A rendermime registry with no server behind it, for the Quick Look
 * preview (#135): relative links and images in Markdown don't resolve.
 */
export function createStaticRendermime(): IRenderMimeRegistry {
  return baseRendermime.clone();
}

let notebookCount = 0;

/** `Notebook` with `setMode` public so callers can change mode without taking focus (#897). */
export class GanymedeNotebook extends Notebook {
  override setMode(newValue: NotebookMode, options?: { focus?: boolean }): void {
    super.setMode(newValue, options);
  }
}

/** A notebook widget with no model yet, with an id safe in selectors. */
export function createNotebook(rendermime: IRenderMimeRegistry): GanymedeNotebook {
  const resolverExt = rendermime.resolver ? liveMarkdownResolver.of(rendermime.resolver) : null;
  const baseFactory = editorServices.factory.newInlineEditor;
  const notebook = new GanymedeNotebook({
    rendermime,
    contentFactory: new NotebookPanel.ContentFactory({
      editorFactory: options =>
        resolverExt &&
        (options.model.sharedModel as { cell_type?: string }).cell_type === 'markdown'
          ? baseFactory({
              ...options,
              extensions: [...(options.extensions ?? []), resolverExt],
            })
          : baseFactory(options),
    }),
    mimeTypeService: editorServices.mimeTypes,
    notebookConfig: {
      ...StaticNotebook.defaultNotebookConfig,
      // Render every cell. The pane is small, and windowing would keep cells
      // out of the DOM (and out of reach of find-in-page and tests).
      windowingMode: 'none',
      scrollPastEnd: false,
    },
  });
  notebook.id = `notebook-${++notebookCount}`;
  return notebook;
}

/**
 * The notebook commands and the keyboard shortcuts JupyterLab binds to them
 * (from `@jupyterlab/notebook-extension`'s defaults): run, modes, moving,
 * inserting, deleting and changing cells. Bound to one notebook.
 */
export function createCommands(
  notebook: Notebook,
  session: ISessionContext,
  /**
   * Runs before each run command, for the selected cells or `all` (to start
   * the kernel); false skips the run.
   */
  beforeRun: (all: boolean) => Promise<boolean> = async () => true,
  /** Where a run command's failure goes: the keyboard has no caller to tell. */
  onError: (e: unknown) => void = e => console.error(e),
  /** False while the notebook may not be edited or run (a machine that is away, #701). */
  canEdit: () => boolean = () => true,
): CommandRegistry {
  const commands = new CommandRegistry();
  const add = (id: string, execute: () => unknown) =>
    commands.addCommand(id, { execute: () => void execute() });
  // A command that changes the notebook or runs it.
  const mutating = (id: string, execute: () => unknown) =>
    commands.addCommand(id, {
      isEnabled: canEdit,
      execute: () => (canEdit() ? void execute() : undefined),
    });
  const run =
    (action: () => Promise<unknown>, all = false) =>
    async () => {
      if (!canEdit()) return;
      try {
        if (await beforeRun(all)) await action();
      } catch (e) {
        onError(e);
      }
    };
  const addRun = (id: string, action: () => Promise<unknown>, all = false) =>
    commands.addCommand(id, { isEnabled: canEdit, execute: run(action, all) });

  addRun('run-cell', () => NotebookActions.run(notebook, session));
  addRun('run-and-advance', () => NotebookActions.runAndAdvance(notebook, session));
  addRun('run-and-insert', () => NotebookActions.runAndInsert(notebook, session));
  addRun('run-all', () => NotebookActions.runAll(notebook, session), true);
  add('command-mode', () => {
    notebook.mode = 'command';
    notebook.node.focus();
  });
  mutating('edit-mode', () => (notebook.mode = 'edit'));
  add('select-above', () => NotebookActions.selectAbove(notebook));
  add('select-below', () => NotebookActions.selectBelow(notebook));
  add('extend-above', () => NotebookActions.extendSelectionAbove(notebook));
  add('extend-below', () => NotebookActions.extendSelectionBelow(notebook));
  mutating('insert-above', () => NotebookActions.insertAbove(notebook));
  mutating('insert-below', () => NotebookActions.insertBelow(notebook));
  mutating('delete', () => NotebookActions.deleteCells(notebook));
  mutating('cut', () => NotebookActions.cut(notebook));
  add('copy', () => NotebookActions.copy(notebook));
  mutating('paste', () => NotebookActions.paste(notebook, 'below'));
  mutating('undo', () => NotebookActions.undo(notebook));
  mutating('redo', () => NotebookActions.redo(notebook));
  mutating('to-code', () => NotebookActions.changeCellType(notebook, 'code'));
  mutating('to-markdown', () => NotebookActions.changeCellType(notebook, 'markdown'));
  mutating('to-raw', () => NotebookActions.changeCellType(notebook, 'raw'));
  // Collapsing code (#564): the selected cells, or every code cell.
  // Collapsing the edited code cell takes the notebook to command mode,
  // since its editor goes; expanding covers any type, since a collapsed
  // code cell changed to Markdown stays collapsed.
  const collapse = (action: (n: Notebook) => void) => () => {
    const active = notebook.activeCell;
    if (active && canCollapse(active)) notebook.mode = 'command';
    action(notebook);
  };
  mutating('collapse-code', collapse(NotebookActions.hideCode));
  mutating('expand-code', () =>
    expandAll(notebook.widgets.filter(c => notebook.isSelectedOrActive(c))),
  );
  mutating('collapse-all-code', collapse(NotebookActions.hideAllCode));
  mutating('expand-all-code', () => expandAll(notebook.widgets));
  mutating('move-up', () => NotebookActions.moveUp(notebook));
  mutating('move-down', () => NotebookActions.moveDown(notebook));
  add('select-all', () => NotebookActions.selectAll(notebook));
  add('show-shortcuts', () => window.dispatchEvent(new Event(SHOW_SHORTCUTS_EVENT)));

  const id = notebook.id;
  const edit = `#${id}.jp-mod-editMode`;
  const command = `#${id}.jp-mod-commandMode :focus`;
  const both = [edit, command];
  const cell = `#${id}.jp-mod-commandMode .jp-Cell:focus`;
  // Keys from the shortcuts table, rebound when the user changes them.
  const bindings = bindShortcuts(commands, [
    ['run-and-advance', both],
    ['run-cell', both],
    ['run-and-insert', both],
    ['command-mode', [edit]],
    ['edit-mode', [cell]],
    ...[
      'select-above',
      'select-below',
      'extend-above',
      'extend-below',
      'insert-above',
      'insert-below',
      'delete',
      'cut',
      'copy',
      'paste',
      'undo',
      'redo',
      'to-code',
      'to-markdown',
      'to-raw',
      'collapse-code',
      'expand-code',
      'collapse-all-code',
      'expand-all-code',
      'move-up',
      'move-down',
      'select-all',
      'show-shortcuts',
    ].map(cmd => [cmd, [command]] as const),
  ]);
  notebook.disposed.connect(() => bindings.dispose());
  return commands;
}

/**
 * Completion providers, shared by every notebook, as completer-extension
 * sets them up: the kernel's `complete_request`, and words from the
 * notebook's own text.
 */
const completion = new CompletionProviderManager();
completion.registerProvider(new KernelCompleterProvider());
completion.registerProvider(new ContextCompleterProvider());
// completer-extension's default `providerTimeout`.
completion.setTimeout(1000);

/**
 * Check the cell toolbar against a Markdown cell's content again once the
 * Markdown has rendered.
 *
 * The tracker hides the toolbar when the cell's first line runs under it,
 * checking when the cell becomes active (in a `requestIdleCallback`) and on
 * the cell's `displayChanged`. Markdown renders asynchronously, and WebKit
 * runs idle callbacks sooner than Chromium: when a notebook opens, the check
 * on its first cell can run before the Markdown is there, find no first
 * line, and leave the toolbar over a long heading. The cell is rendered the
 * whole time, so nothing emits `displayChanged` afterwards. Send the cell a
 * resize message, which emits it, whenever the active Markdown cell's input
 * area changes size, as it does when the Markdown renders, is edited by
 * someone else, or rewraps.
 */
export function recheckToolbarOverlap(notebook: Notebook): IDisposable {
  let observed: Element | null = null;
  const isMarkdown = (cell: Cell | null): cell is Cell =>
    !!cell && !cell.isDisposed && cell.model.type === 'markdown';
  const observer = new ResizeObserver(entries => {
    // A parked (hidden) notebook's cell has no size; the check would find
    // no toolbar to measure and leave it showing (#553).
    const { width, height } = entries[entries.length - 1]!.contentRect;
    const cell = notebook.activeCell;
    if (width === 0 || height === 0 || !isMarkdown(cell)) return;
    // Through the cell's own resize handling, which emits `displayChanged`.
    MessageLoop.sendMessage(cell, Widget.ResizeMessage.UnknownSize);
  });
  const follow = () => {
    const cell = notebook.activeCell;
    const node = isMarkdown(cell) ? (cell.inputArea?.node ?? null) : null;
    if (node === observed) return;
    if (observed) observer.unobserve(observed);
    observed = node;
    if (node) observer.observe(node);
  };
  follow();
  notebook.activeCellChanged.connect(follow);
  return new DisposableDelegate(() => {
    notebook.activeCellChanged.disconnect(follow);
    observer.disconnect();
  });
}

type CellAction = (notebook: Notebook) => void;

/**
 * The buttons on the active cell (#852): the capsule moves, duplicates and
 * offers ⋯. Delete and Cell Type live in the ⋯ menu (CellMenu), so a slip
 * can't delete a cell from the capsule.
 */
const CELL_TOOLBAR: [name: string, icon: LabIcon, tooltip: string, action?: CellAction][] = [
  ['move-cell-up', moveUpIcon, 'Move cell up', n => NotebookActions.moveUp(n)],
  ['move-cell-down', moveDownIcon, 'Move cell down', n => NotebookActions.moveDown(n)],
  [
    'duplicate-cell',
    duplicateIcon,
    'Duplicate cell',
    n => NotebookActions.duplicate(n, 'belowSelected'),
  ],
  ['cell-actions', ellipsesIcon, 'Cell actions'],
];

/** What `attachEditing` adds beyond JupyterLab's own extensions. */
export type EditingOptions = {
  /** The ⋯ toolbar button: open a cell's menu under `anchor`. */
  onCellMenu?(cell: Cell, anchor: HTMLElement): void;
  /** False while the notebook is read-only: mutating cell toolbar buttons do nothing. */
  canEdit?(): boolean;
};

/**
 * documentsearch's find bar, rendered only while it is in the page. The
 * stock view re-renders on every search-state change, closed or not, into
 * a fresh React root on its detached node; one such render, pending when
 * the notebook closes, then runs against the disposed (null) model.
 */
class FindBar extends SearchDocumentView {
  protected onUpdateRequest(msg: Message): void {
    if (this.isAttached && this.model) super.onUpdateRequest(msg);
  }
}

/**
 * The parts of a `NotebookPanel` that the search provider and the cell
 * toolbar read: the notebook (`content`), its model, id and `revealed`. The
 * app shows a bare `Notebook`; a real panel needs a document context.
 */
function panelOf(notebook: Notebook): NotebookPanel {
  return {
    id: notebook.id,
    content: notebook,
    revealed: Promise.resolve(),
    get model() {
      return notebook.model;
    },
    get isDisposed() {
      return notebook.isDisposed;
    },
  } as unknown as NotebookPanel;
}

/**
 * What JupyterLab's completer, tooltip, document search and cell toolbar
 * extensions add to a notebook, wired by hand onto its command registry:
 *
 * - Tab in edit mode completes from the kernel (`complete_request`); Enter
 *   picks the highlighted item.
 * - Shift+Tab shows the kernel's inspection of the name at the cursor
 *   (`inspect_request`) in a tooltip; Escape dismisses it.
 * - Accel+F opens the find bar over the notebook, Accel+G and Shift+Accel+G
 *   step through the matches (as do Enter and Shift+Enter in the bar),
 *   Escape closes it.
 * - The active cell gets its capsule (#852): move up and down, duplicate,
 *   and ⋯ for the cell menu (CellMenu), where Delete lives.
 */
export function attachEditing(
  notebook: Notebook,
  session: ISessionContext,
  rendermime: IRenderMimeRegistry,
  commands: CommandRegistry,
  options: EditingOptions = {},
): IDisposable {
  const disposables = new DisposableSet();
  const id = notebook.id;

  // Completion. The manager keeps one completer per notebook (by widget id)
  // and disposes it with the notebook; point it at the active cell's editor
  // and the current session, as completer-extension's notebook plugin does.
  const updateCompleter = async () => {
    const cell = notebook.activeCell;
    if (cell) await cell.ready;
    if (notebook.isDisposed || cell !== notebook.activeCell) return;
    await completion.updateCompleter({
      widget: notebook,
      editor: cell?.editor ?? null,
      session: session.session,
      sanitizer: rendermime.sanitizer,
    });
  };
  const onCompleterContext = () => void updateCompleter();
  notebook.activeCellChanged.connect(onCompleterContext);
  session.sessionChanged.connect(onCompleterContext);
  onCompleterContext();
  disposables.add(
    new DisposableDelegate(() => {
      notebook.activeCellChanged.disconnect(onCompleterContext);
      session.sessionChanged.disconnect(onCompleterContext);
    }),
  );
  commands.addCommand('completer:invoke', { execute: () => completion.invoke(id) });
  commands.addCommand('completer:select', { execute: () => completion.select(id) });

  // Inspection tooltip, as tooltip-extension does it.
  let tooltip: Tooltip | undefined;
  const dismissTooltip = () => {
    tooltip?.dispose();
    tooltip = undefined;
  };
  commands.addCommand('tooltip:launch', {
    execute: async () => {
      dismissTooltip();
      const editor: CodeEditor.IEditor | null | undefined = notebook.activeCell?.editor;
      const kernel = session.session?.kernel;
      if (!editor || !kernel) return;
      const code = editor.model.sharedModel.getSource();
      const offset = Text.jsIndexToCharIndex(editor.getOffsetAt(editor.getCursorPosition()), code);
      const reply = await kernel.requestInspect({ code, cursor_pos: offset, detail_level: 0 });
      const content = reply.content;
      if (content.status !== 'ok' || !content.found) return;
      // Give up if the user moved to another cell while the kernel answered.
      if (notebook.isDisposed || notebook.activeCell?.editor !== editor) return;
      dismissTooltip();
      tooltip = new Tooltip({
        anchor: notebook,
        bundle: content.data as JSONObject,
        editor,
        rendermime,
      });
      Widget.attach(tooltip, document.body);
    },
  });
  commands.addCommand('tooltip:dismiss', { execute: dismissTooltip });
  commands.addCommand('signature-help:dismiss', {
    execute: () => void dismissSignatureHelp(notebook.node),
  });
  disposables.add(new DisposableDelegate(dismissTooltip));

  // Find: documentsearch's bar over the notebook's own search provider,
  // built on first use.
  let search: { view: SearchDocumentView; model: SearchDocumentModel } | undefined;
  const openSearch = async () => {
    if (!search) {
      const provider = new NotebookSearchProvider(panelOf(notebook));
      const model = new SearchDocumentModel(provider, 500);
      const view = new FindBar(model, undefined, {
        next: commands.keyBindings.find(b => b.command === 'find-next'),
        previous: commands.keyBindings.find(b => b.command === 'find-previous'),
      });
      view.id = `${id}-search`;
      view.closed.connect(() => {
        if (!notebook.isDisposed) notebook.activate();
      });
      search = { view, model };
      disposables.add(
        new DisposableDelegate(() => {
          view.dispose();
          model.dispose();
          provider.dispose();
        }),
      );
    }
    const { view, model } = search;
    view.setSearchText(model.suggestedInitialQuery);
    // Next to the notebook rather than in it: the notebook scrolls itself.
    const host = notebook.node.parentElement;
    if (!view.isAttached && host) Widget.attach(view, host);
    await view.renderPromise;
    view.focusSearchInput();
  };
  const searching = () => !!search?.view.isAttached;
  commands.addCommand('find', { execute: openSearch });
  // Accel+G with the bar closed opens it, as in a browser.
  commands.addCommand('find-next', {
    execute: () => (searching() ? search?.model.highlightNext() : openSearch()),
  });
  commands.addCommand('find-previous', {
    execute: () => (searching() ? search?.model.highlightPrevious() : openSearch()),
  });
  commands.addCommand('find-close', {
    isEnabled: searching,
    execute: () => search?.view.close(),
  });

  // The active cell's toolbar. Without the settings registry, the items are
  // built here instead of from the "Cell" toolbar setting.
  const cellToolbar = new CellToolbarTracker(panelOf(notebook), undefined, (cell: Cell) => {
    // The toolbar is a `jp-toolbar`, which derives its fill color from its
    // parent's when it connects. If the parent (the cell's input area) has
    // no design-token node yet, FAST creates one mid-derivation and recurses
    // until the stack overflows (with JupyterLab's theme applied, any parent
    // below <body>). Resolve the parent's first; the tracker attaches the
    // toolbar after `cell.ready`, so this runs before.
    void cell.ready.then(() => {
      if (cell.inputArea) fillColor.getValueFor(cell.inputArea.node);
    });
    const items = new ObservableList<{ name: string; widget: Widget }>();
    for (const [name, icon, tooltip, action] of CELL_TOOLBAR) {
      const act = action;
      const widget = new ToolbarButton({
        icon,
        tooltip,
        // cell-toolbar's stylesheet only shows buttons marked for the
        // cell's type.
        className: 'jp-cell-all',
        onClick: act
          ? () => (options.canEdit?.() === false ? undefined : act(notebook))
          : undefined,
      });
      if (name === 'cell-actions') {
        widget.onClick = () => {
          const cell = notebook.activeCell;
          if (cell) options.onCellMenu?.(cell, widget.node);
        };
      }
      items.push({ name, widget });
    }
    return items;
  });
  disposables.add(cellToolbar);
  disposables.add(recheckToolbarOverlap(notebook));

  const edit = `#${id}.jp-mod-editMode`;
  const searchBar = `#${id}-search`;
  const bindKeys = (keys: readonly string[], command: string, selector: string) =>
    disposables.add(commands.addKeyBinding({ keys: [...keys], command, selector }));
  // Customizable ones take their keys from the shortcuts table.
  const all = [`#${id}`, searchBar];
  disposables.add(
    bindShortcuts(commands, [
      ['completer:invoke', [`${edit} .jp-mod-completer-enabled`]],
      [
        'tooltip:launch',
        [
          `${edit} .jp-InputArea-editor:not(.jp-mod-has-primary-selection)` +
            ':not(.jp-mod-in-leading-whitespace):not(.jp-mod-completer-active)',
        ],
      ],
      ['find', all],
      ['find-next', all],
      ['find-previous', all],
    ]),
  );
  bindKeys(['Enter'], 'completer:select', `#${id} .jp-mod-completer-active`);
  bindKeys(['Escape'], 'tooltip:dismiss', `body.jp-mod-tooltip #${id}`);
  bindKeys(['Escape'], 'signature-help:dismiss', `#${id} .${SIGNATURE_OPEN}`);
  bindKeys(['Escape'], 'find-close', searchBar);
  return disposables;
}
