/**
 * Offline cell API reference renderer and page controller (#423).
 *
 * Uses the notebook's own Markdown stack (`@jupyterlab/markedparser-extension`,
 * `@jupyterlab/codemirror` for syntax highlighting, and `@jupyterlab/apputils`'s
 * `Sanitizer`) with VitePress-compatible heading anchors so every in-page and
 * cross-page method link in the generated `device`, `jupyter` and `widgets`
 * reference docs resolves offline.
 */
import { Sanitizer } from '@jupyterlab/apputils';
import { EditorLanguageRegistry, type IEditorLanguage } from '@jupyterlab/codemirror';
import { createMarkdownParser } from '@jupyterlab/markedparser-extension';
import {
  highlightCodeRuns,
  mountSyntaxHighlightStyles,
  notebookLanguageRegistry,
} from './code-highlight';
import {
  extractMarkdownHeadings,
  preprocessReferenceMarkdown,
  uniqueSlug,
  type ReferenceHeading,
} from './reference-headings';
import {
  DEFAULT_THEME_ID,
  PAGE_TOKEN_CSS_VARS,
  THEME_STORAGE_KEY as APP_THEME_STORAGE_KEY,
  catalogTheme,
  normalizeThemeSetting,
  resolveColorScheme,
  themePageVariables,
  type ThemeSetting,
} from './app-theme';

import { REFERENCE_EXAMPLE_MESSAGE, REFERENCE_PAGE_MESSAGE } from './reference-frame';

export {
  extractMarkdownHeadings,
  preprocessReferenceMarkdown,
  slugify,
  type ReferenceHeading,
} from './reference-headings';

export interface ReferencePage {
  readonly id: string;
  readonly label: string;
  readonly title: string;
  readonly packageName: string;
  readonly packageVersion: string;
  readonly markdown: string;
}

export type ThemeChoice = 'light' | 'dark' | 'auto';
export type ResolvedTheme = 'light' | 'dark';

export type ClassifiedHref =
  | { readonly kind: 'hash'; readonly hash: string }
  | { readonly kind: 'page'; readonly pageId: string; readonly hash: string }
  | { readonly kind: 'external'; readonly url: string }
  | { readonly kind: 'mailto'; readonly url: string }
  | { readonly kind: 'relative'; readonly url: string };

const EXPLICIT_SCHEME_RE = /^[a-zA-Z][a-zA-Z\d+.-]*:/;
const PROTOCOL_RELATIVE_RE = /^[/\\]{2}/;
const SENTINEL_ORIGIN = 'https://reference.invalid';
// eslint-disable-next-line no-control-regex -- intentionally rejects ASCII control bytes
const CONTROL_CHARS_RE = /[\x00-\x1f\x7f]/;
const SAFE_DATA_IMAGE_RE = /^data:image\/(?:png|jpeg|gif|webp);base64,[A-Za-z0-9+/=\s]+$/i;

const CALLOUT_LABELS: Readonly<Record<string, string>> = {
  note: 'Note',
  tip: 'Tip',
  important: 'Important',
  warning: 'Warning',
  caution: 'Caution',
};

const CALLOUT_RE = /^\s*\[!(NOTE|TIP|IMPORTANT|WARNING|CAUTION)\](?:[ \t]*\r?\n|[ \t]*$)/i;

const FORBIDDEN_ELEMENTS =
  'script, iframe, object, embed, form, style, link, meta, base, audio, video, source, track, input, button, select, textarea, area, map, canvas';

const FORBIDDEN_ATTRS = new Set([
  'data-jupyter-id',
  'srcset',
  'poster',
  'formaction',
  'xlink:href',
  'ping',
]);

const THEME_STORAGE_KEY = 'ganymede-theme';

function isSameOriginRelative(trimmed: string): boolean {
  if (PROTOCOL_RELATIVE_RE.test(trimmed) || trimmed.includes('\\')) return false;
  try {
    return new URL(trimmed, `${SENTINEL_ORIGIN}/`).origin === SENTINEL_ORIGIN;
  } catch {
    return false;
  }
}

/** Classifies and validates an `<a href>` inside rendered reference Markdown. */
export function classifyReferenceHref(raw: string): ClassifiedHref | null {
  const trimmed = raw.trim();
  if (!trimmed || CONTROL_CHARS_RE.test(trimmed)) return null;
  if (PROTOCOL_RELATIVE_RE.test(trimmed)) return null;

  if (trimmed.startsWith('#')) {
    return { kind: 'hash', hash: decodeHash(trimmed.slice(1)) };
  }

  if (trimmed.startsWith('?')) {
    const hashIdx = trimmed.indexOf('#');
    const query = hashIdx >= 0 ? trimmed.slice(0, hashIdx) : trimmed;
    const hash = hashIdx >= 0 ? decodeHash(trimmed.slice(hashIdx + 1)) : '';
    const pageId = new URLSearchParams(query).get('page')?.trim() ?? '';
    if (pageId) {
      return { kind: 'page', pageId, hash };
    }
    return isSameOriginRelative(trimmed) ? { kind: 'relative', url: trimmed } : null;
  }

  if (EXPLICIT_SCHEME_RE.test(trimmed)) {
    try {
      const parsed = new URL(trimmed);
      if (parsed.protocol === 'http:' || parsed.protocol === 'https:') {
        return { kind: 'external', url: trimmed };
      }
      if (parsed.protocol === 'mailto:') {
        return { kind: 'mailto', url: trimmed };
      }
      return null;
    } catch {
      return null;
    }
  }

  return isSameOriginRelative(trimmed) ? { kind: 'relative', url: trimmed } : null;
}

/** Validates an `<img src>` inside rendered reference Markdown. */
export function isSafeReferenceImageSrc(raw: string): boolean {
  const trimmed = raw.trim();
  if (!trimmed || CONTROL_CHARS_RE.test(trimmed) || PROTOCOL_RELATIVE_RE.test(trimmed)) {
    return false;
  }
  if (/^data:/i.test(trimmed)) {
    return SAFE_DATA_IMAGE_RE.test(trimmed);
  }
  if (EXPLICIT_SCHEME_RE.test(trimmed)) {
    try {
      const parsed = new URL(trimmed);
      return parsed.protocol === 'http:' || parsed.protocol === 'https:';
    } catch {
      return false;
    }
  }
  return isSameOriginRelative(trimmed);
}

function decodeHash(raw: string): string {
  const stripped = raw.startsWith('#') ? raw.slice(1) : raw;
  try {
    return decodeURIComponent(stripped);
  } catch {
    return stripped;
  }
}

let cachedParser: ReturnType<typeof createMarkdownParser> | undefined;
let cachedSanitizer: Sanitizer | undefined;

class NoHighlightLanguageRegistry extends EditorLanguageRegistry {
  override findBest(): null {
    return null;
  }
}

function getMarkdownParser() {
  // Disable markedparser-extension's built-in highlighter so it doesn't populate
  // its 128-entry LRU cache (which evicts earlier blocks in long reference docs)
  // or feed thousands of highlight spans through Sanitizer. Code blocks are
  // highlighted post-sanitization in `highlightCodeBlocks`.
  cachedParser ??= createMarkdownParser(new NoHighlightLanguageRegistry());
  return cachedParser;
}

function getSanitizer(): Sanitizer {
  cachedSanitizer ??= new Sanitizer();
  return cachedSanitizer;
}

/** A message the API reference's examples post to the app (#1186). */
export interface ReferenceExampleMessage {
  readonly action: 'copy' | 'insert';
  readonly code: string;
  readonly language: string;
  /** Which Insert click this is, for the app's refusal to name (#1211). */
  readonly request?: number;
}

export type ReferenceExamplePost = (message: ReferenceExampleMessage) => void;

type MessageHandler = { postMessage(message: unknown): void };

/**
 * The app's `referenceExample` handler, which copies an example or inserts it
 * into the app's notebook (#1186). Undefined in a plain browser.
 */
export function referenceExampleHandler(): ReferenceExamplePost | undefined {
  const webkit = (globalThis as { webkit?: { messageHandlers?: Record<string, MessageHandler> } })
    .webkit;
  const handler = webkit?.messageHandlers?.referenceExample;
  return handler ? message => handler.postMessage(message) : undefined;
}

/**
 * The page that frames this one, when it is same-origin: the browser web
 * app's API Reference view (#1178). Undefined for a top-level page, and for
 * a parent on another origin, which the page never posts to.
 */
function sameOriginParent(win: Window): Window | undefined {
  try {
    const parent = win.parent;
    if (!parent || parent === win) return undefined;
    // Reading a cross-origin parent's location throws.
    return parent.location.origin === win.location.origin ? parent : undefined;
  } catch {
    return undefined;
  }
}

/**
 * Posts to the browser web app that frames this page (#1178), or nothing
 * when there is none. Only to this page's own origin.
 */
export function postToFrameParent(message: Record<string, unknown>, win: Window = window): void {
  const parent = sameOriginParent(win);
  if (!parent) return;
  try {
    parent.postMessage(message, win.location.origin);
  } catch {
    // A parent that has gone away has nobody to tell.
  }
}

/**
 * Where a framed page's Insert goes: its same-origin parent, which inserts
 * into its open TypeScript notebook (#1178). Undefined when the page isn't
 * framed (or the app's own `referenceExample` handler takes its place).
 * Copy doesn't use it: a framed page copies to the clipboard itself.
 */
export function frameExamplePost(win: Window = window): ReferenceExamplePost | undefined {
  if (!sameOriginParent(win)) return undefined;
  return message =>
    postToFrameParent(
      { type: REFERENCE_EXAMPLE_MESSAGE, ...message } as Record<string, unknown>,
      win,
    );
}

interface ReferenceExampleBridge {
  /**
   * Whether the app has a notebook that can take an Insert (#1186). `reason`
   * says why it can't, where the host knows better than the default (an
   * iPhone has no notebook to insert into at all).
   */
  setInsertEnabled(enabled: boolean, reason?: string): void;
  /**
   * The app's notebook refused the Insert numbered `request` (#1211): the
   * journal view, a room that didn't come back in time, or no notebook open
   * by the time a waking tab loaded. Without `request`, the last Insert.
   */
  insertRefused?(request?: number): void;
}

declare global {
  interface Window {
    __ganymedeReference?: ReferenceExampleBridge;
  }
}

const INSERT_DISABLED_TITLE = 'Open a TypeScript notebook to insert';
/** How long a Copy button reads "Copied" or "Copy failed" before "Copy". */
export const COPY_RESET_MS = 1500;

/** The `language-…` class of a rendered code block, if it has one. */
function codeBlockLanguage(codeEl: HTMLElement): string | null {
  return /\blanguage-([^\s]+)/.exec(codeEl.className)?.[1] ?? null;
}

/**
 * The one language name an example posts to the app (#1186): some fences use
 * `ts` and `js` for the TypeScript and JavaScript their code is written in.
 */
export function normalizeExampleLanguage(language: string): string {
  const lower = language.toLowerCase();
  if (lower === 'ts') return 'typescript';
  if (lower === 'js') return 'javascript';
  return language;
}

/** Whether the app's notebook can take an Insert; false until it says so. */
let insertEnabled = false;
/** Why Insert is disabled, when the app said; else INSERT_DISABLED_TITLE. */
let insertReason: string | undefined;
/** Each Insert button, with the visible line saying why it is disabled. */
const insertButtons = new Map<HTMLButtonElement, HTMLElement>();
let nextHintId = 0;

/**
 * Shows one Insert button's state. The reason it is disabled is the button's
 * title for a pointer, and a line beside it for touch, which has no tooltip
 * (#1211); screen readers get it from `aria-describedby`.
 */
function showInsertState(button: HTMLButtonElement, hint: HTMLElement, enabled: boolean): void {
  button.disabled = !enabled;
  hint.hidden = enabled;
  if (enabled) {
    button.removeAttribute('title');
    button.removeAttribute('aria-describedby');
  } else {
    const reason = insertReason ?? INSERT_DISABLED_TITLE;
    button.title = reason;
    hint.textContent = reason;
    button.setAttribute('aria-describedby', hint.id);
  }
}

/**
 * The Insert clicks the app may still answer, by request number (#1211):
 * with two in flight, a refusal names the click it is about. The oldest go
 * past `MAX_INSERT_REQUESTS`, as an answered click is never told so.
 */
const insertRequests = new Map<number, { button: HTMLButtonElement; win: Window }>();
const MAX_INSERT_REQUESTS = 20;
let nextInsertRequest = 1;
/**
 * Each Insert button's pending reset from "Couldn't insert" (#1375): one
 * timer per button, so a refusal of another button can't cancel it.
 */
const refusedTimers = new WeakMap<HTMLButtonElement, number>();

/** Numbers an Insert click on `button`, for a refusal to name. */
function insertRequest(button: HTMLButtonElement, win: Window): number {
  const request = nextInsertRequest++;
  insertRequests.set(request, { button, win });
  for (const old of insertRequests.keys()) {
    if (insertRequests.size <= MAX_INSERT_REQUESTS) break;
    insertRequests.delete(old);
  }
  return request;
}

/**
 * Says on the Insert button of click `request` (the last one, without it)
 * that the app's notebook refused it, for as long as Copy shows "Copied"
 * (#1211).
 */
function insertRefused(request?: number): void {
  const key = request ?? Array.from(insertRequests.keys()).pop();
  const clicked = key === undefined ? undefined : insertRequests.get(key);
  if (key !== undefined) insertRequests.delete(key);
  if (!clicked?.button.isConnected) return;
  const { button, win } = clicked;
  button.textContent = 'Couldn’t insert';
  // A second refusal of the same button restarts its wait.
  win.clearTimeout(refusedTimers.get(button));
  refusedTimers.set(
    button,
    win.setTimeout(() => {
      refusedTimers.delete(button);
      button.textContent = 'Insert into notebook';
    }, COPY_RESET_MS),
  );
}

function setInsertEnabled(enabled: boolean, reason?: string): void {
  insertEnabled = enabled;
  insertReason = typeof reason === 'string' && reason !== '' ? reason : undefined;
  for (const [button, hint] of insertButtons) {
    // Buttons of a page that has since been replaced are gone with it.
    if (!button.isConnected) {
      insertButtons.delete(button);
      continue;
    }
    showInsertState(button, hint, enabled);
  }
}

/**
 * Adds Copy and Insert into notebook buttons to every `pre > code` example
 * (#1186). Copy posts to `post`, or the app's `referenceExample` handler; in
 * a plain browser it writes to the clipboard. Insert exists with the app's
 * handler, or in the browser web app's frame, where it posts to the page
 * around it (#1178); it stays disabled until that page calls
 * `window.__ganymedeReference`'s `setInsertEnabled(true)`. A top-level page
 * in a browser has no Insert.
 */
export function exampleActions(container: ParentNode & Node, post?: ReferenceExamplePost): void {
  const doc = container.ownerDocument ?? document;
  const win = doc.defaultView ?? window;
  const appPost = post ?? referenceExampleHandler();
  // In the browser web app's frame, Insert goes to the page around it and
  // Copy stays on the clipboard (#1178).
  const insertPost = appPost ?? frameExamplePost(win);
  win.__ganymedeReference = { setInsertEnabled, insertRefused };

  for (const codeEl of Array.from(container.querySelectorAll<HTMLElement>('pre > code'))) {
    const pre = codeEl.parentElement;
    if (!pre || pre.parentElement?.classList.contains('ref-example')) continue;

    const code = (codeEl.textContent ?? '').replace(/\n$/, '');
    // An empty block has nothing to copy or insert (the app refuses it).
    if (!code.trim()) continue;
    const language = normalizeExampleLanguage(codeBlockLanguage(codeEl) ?? 'typescript');

    const wrap = doc.createElement('div');
    wrap.className = 'ref-example';
    pre.replaceWith(wrap);
    wrap.append(pre);

    const actions = doc.createElement('div');
    actions.className = 'ref-example-actions';
    actions.setAttribute('role', 'group');
    actions.setAttribute('aria-label', 'Example actions');

    const copy = doc.createElement('button');
    copy.type = 'button';
    copy.className = 'ref-example-button';
    copy.textContent = 'Copy';
    let resetTimer: number | undefined;
    copy.addEventListener('click', () => {
      const show = (text: string) => {
        copy.textContent = text;
        // A second click restarts the wait, so an earlier one can't cut it short.
        win.clearTimeout(resetTimer);
        resetTimer = win.setTimeout(() => {
          copy.textContent = 'Copy';
        }, COPY_RESET_MS);
      };
      if (appPost) {
        appPost({ action: 'copy', code, language });
        show('Copied');
        return;
      }
      const clipboard: Clipboard | undefined = win.navigator?.clipboard;
      if (typeof clipboard?.writeText !== 'function') {
        show('Copy failed');
        return;
      }
      clipboard.writeText(code).then(
        () => show('Copied'),
        () => show('Copy failed'),
      );
    });
    actions.append(copy);

    if (insertPost) {
      const insert = doc.createElement('button');
      insert.type = 'button';
      insert.className = 'ref-example-button';
      insert.textContent = 'Insert into notebook';
      const hint = doc.createElement('span');
      hint.className = 'ref-example-hint';
      hint.id = `ref-example-hint-${nextHintId++}`;
      showInsertState(insert, hint, insertEnabled);
      insertButtons.set(insert, hint);
      insert.addEventListener('click', () => {
        const request = insertRequest(insert, win);
        insertPost({ action: 'insert', code, language, request });
      });
      actions.append(hint, insert);
    }

    wrap.append(actions);
  }
}

async function highlightCodeBlocks(container: ParentNode, doc: Document): Promise<void> {
  const languages = notebookLanguageRegistry();
  const blocks = Array.from(container.querySelectorAll<HTMLElement>('pre > code'));
  const specsByName = new Map<string, IEditorLanguage | null>();
  const pending: Array<{ el: HTMLElement; spec: IEditorLanguage; source: string }> = [];
  const uniqueSpecs = new Set<IEditorLanguage>();

  for (const codeEl of blocks) {
    const lang = codeBlockLanguage(codeEl);
    if (!lang) continue;
    let spec = specsByName.get(lang);
    if (spec === undefined) {
      spec = languages.findBest(lang, false);
      specsByName.set(lang, spec);
    }
    if (!spec) continue;
    const source = codeEl.textContent ?? '';
    if (!source) continue;
    pending.push({ el: codeEl, spec, source });
    uniqueSpecs.add(spec);
  }

  if (uniqueSpecs.size === 0) return;
  await Promise.allSettled(Array.from(uniqueSpecs, spec => languages.getLanguage(spec)));

  for (const { el, spec, source } of pending) {
    const runs = await highlightCodeRuns(source, spec, { maxLength: Infinity });
    if (!runs) continue;
    const frag = doc.createDocumentFragment();
    for (const run of runs) {
      if (run.className) {
        const span = doc.createElement('span');
        span.className = run.className;
        span.textContent = run.text;
        frag.append(span);
      } else {
        frag.append(doc.createTextNode(run.text));
      }
    }
    el.replaceChildren(frag);
  }
}

function decorateCallouts(root: ParentNode, doc: Document): void {
  for (const quote of Array.from(root.querySelectorAll('blockquote'))) {
    const first = quote.firstElementChild;
    if (!first || first.tagName !== 'P') continue;
    const firstNode = first.firstChild;
    if (!firstNode || firstNode.nodeType !== Node.TEXT_NODE) continue;
    const text = firstNode.textContent ?? '';
    const match = CALLOUT_RE.exec(text);
    if (!match) continue;

    const kind = match[1]!.toLowerCase();
    const label = CALLOUT_LABELS[kind];
    if (!label) continue;

    quote.classList.add('ref-callout', `ref-callout-${kind}`);
    const remainder = text.slice(match[0].length);
    if (remainder) {
      firstNode.textContent = remainder;
    } else {
      firstNode.remove();
      if (first.firstChild?.nodeName === 'BR') first.firstChild.remove();
      if (first.childNodes.length === 0) first.remove();
    }

    const title = doc.createElement('p');
    title.className = 'ref-callout-title';
    title.textContent = label;
    quote.prepend(title);
  }
}

function hardenRenderedDom(container: DocumentFragment, doc: Document): ReferenceHeading[] {
  // Defense in depth on top of JupyterLab's Sanitizer, operating on an inert
  // <template> fragment before any node enters the live document.
  for (const bad of Array.from(container.querySelectorAll(FORBIDDEN_ELEMENTS))) {
    bad.remove();
  }
  const walker = doc.createTreeWalker(container, NodeFilter.SHOW_ELEMENT);
  for (let node = walker.nextNode(); node; node = walker.nextNode()) {
    const el = node as Element;
    for (const attr of Array.from(el.attributes)) {
      const lower = attr.name.toLowerCase();
      if (lower.startsWith('on') || FORBIDDEN_ATTRS.has(lower)) {
        el.removeAttribute(attr.name);
      }
    }
  }

  // Assign VitePress-compatible IDs to headings and add subtle anchor links.
  const headings: ReferenceHeading[] = [];
  const seen = new Map<string, number>();
  for (const heading of Array.from(container.querySelectorAll('h1, h2, h3, h4, h5, h6'))) {
    const level = Number(heading.tagName.slice(1));
    const text = (heading.textContent ?? '').trim();
    if (!text) continue;
    const id = uniqueSlug(text, seen);
    heading.id = id;
    headings.push({ id, level, text });

    if (level >= 2) {
      const anchor = doc.createElement('a');
      anchor.className = 'ref-heading-anchor';
      anchor.href = `#${encodeURIComponent(id)}`;
      anchor.setAttribute('aria-label', `Link to ${text}`);
      anchor.textContent = '#';
      heading.append(' ', anchor);
    }
  }

  decorateCallouts(container, doc);

  // Harden all links.
  for (const link of Array.from(container.querySelectorAll('a'))) {
    const rawHref = link.getAttribute('href');
    if (rawHref === null) continue;
    const classified = classifyReferenceHref(rawHref);
    if (!classified) {
      link.removeAttribute('href');
      link.removeAttribute('target');
      link.removeAttribute('rel');
      continue;
    }
    if (classified.kind === 'external') {
      link.setAttribute('href', classified.url);
      link.setAttribute('target', '_blank');
      link.setAttribute('rel', 'noopener noreferrer');
    } else if (classified.kind === 'mailto') {
      link.setAttribute('href', classified.url);
      link.removeAttribute('target');
      link.setAttribute('rel', 'noopener noreferrer');
    } else if (classified.kind === 'page') {
      link.dataset.refPage = classified.pageId;
      if (classified.hash) link.dataset.refHash = classified.hash;
      link.removeAttribute('target');
      link.removeAttribute('rel');
    } else if (classified.kind === 'hash') {
      link.setAttribute('href', `#${encodeURIComponent(classified.hash)}`);
      link.removeAttribute('target');
      link.removeAttribute('rel');
    } else {
      link.setAttribute('href', classified.url);
      link.removeAttribute('target');
      link.setAttribute('rel', 'noopener noreferrer');
    }
  }

  // Harden images.
  for (const img of Array.from(container.querySelectorAll('img'))) {
    const src = img.getAttribute('src') ?? '';
    if (!isSafeReferenceImageSrc(src)) {
      img.removeAttribute('src');
    } else {
      img.setAttribute('loading', 'lazy');
      img.setAttribute('decoding', 'async');
    }
  }

  // Wrap tables so wide parameter/availability tables scroll horizontally on narrow screens.
  for (const table of Array.from(container.querySelectorAll('table'))) {
    if (table.parentElement?.classList.contains('ref-table-wrap')) continue;
    const wrap = doc.createElement('div');
    wrap.className = 'ref-table-wrap';
    table.replaceWith(wrap);
    wrap.append(table);
  }

  return headings;
}

export interface RenderedReferenceFragment {
  readonly fragment: DocumentFragment;
  readonly headings: ReferenceHeading[];
}

/**
 * Renders reference Markdown into an inert, detached `DocumentFragment` using
 * JupyterLab's marked parser, `Sanitizer`, DOM hardening, and CodeMirror syntax
 * highlighting, without mutating the live DOM.
 */
export async function renderReferenceFragment(
  doc: Document,
  markdown: string,
): Promise<RenderedReferenceFragment> {
  const preprocessed = preprocessReferenceMarkdown(markdown);
  const rawHtml = await getMarkdownParser().render(preprocessed);
  const sanitized = getSanitizer().sanitize(rawHtml);

  const tpl = doc.createElement('template');
  tpl.innerHTML = sanitized;
  const fragDoc = tpl.content.ownerDocument;
  const headings = hardenRenderedDom(tpl.content, fragDoc);
  await highlightCodeBlocks(tpl.content, fragDoc);
  exampleActions(tpl.content);

  return { fragment: tpl.content, headings };
}

/**
 * Renders reference Markdown into `host` using JupyterLab's marked parser,
 * CodeMirror syntax highlighter, and `Sanitizer`, then applies VitePress heading
 * anchors and link/image hardening.
 */
export async function renderReferenceMarkdown(
  host: HTMLElement,
  markdown: string,
): Promise<{ headings: ReferenceHeading[] }> {
  const { fragment, headings } = await renderReferenceFragment(host.ownerDocument, markdown);
  host.replaceChildren(fragment);
  return { headings };
}

function parseThemeValue(value: string | null | undefined): ThemeChoice | null {
  const normalized = value?.trim().toLowerCase();
  if (normalized === 'light' || normalized === 'dark' || normalized === 'auto') {
    return normalized;
  }
  return null;
}

export function resolveReferenceTheme(options: {
  readonly search?: string;
  readonly stored?: string | null;
  readonly prefersDark: boolean;
}): { readonly choice: ThemeChoice; readonly resolved: ResolvedTheme } {
  const fromQuery = options.search
    ? parseThemeValue(new URLSearchParams(options.search).get('theme'))
    : null;
  const choice = fromQuery ?? parseThemeValue(options.stored) ?? 'auto';
  const resolved: ResolvedTheme =
    choice === 'auto' ? (options.prefersDark ? 'dark' : 'light') : choice;
  return { choice, resolved };
}

function readStoredTheme(win: Window): string | null {
  try {
    return win.localStorage.getItem(THEME_STORAGE_KEY);
  } catch {
    return null;
  }
}

function readStoredAppTheme(win: Window): ThemeSetting | null {
  try {
    const raw = win.localStorage.getItem(APP_THEME_STORAGE_KEY);
    if (!raw) return null;
    return normalizeThemeSetting(JSON.parse(raw));
  } catch {
    return null;
  }
}

/**
 * Keeps the reference page's JupyterLab and Ganymede theme variables in sync
 * with the Apple app's `window.ganymedeTheme` / `window.ganymedeSetTheme` bridge
 * (#856), browser `localStorage['ganymede-ui:theme']`, `?theme=`,
 * `localStorage['ganymede-theme']`, `ganymede-theme` events, and
 * `prefers-color-scheme`.
 */
export function installReferenceTheme(
  doc: Document,
  win: Window,
  stylesheets: { readonly light: string; readonly dark: string },
): { dispose(): void } {
  const mq =
    typeof win.matchMedia === 'function' ? win.matchMedia('(prefers-color-scheme: dark)') : null;
  const style = doc.createElement('style');
  style.dataset.referenceTheme = '';
  doc.head.prepend(style);

  let eventOverride: ThemeChoice | null = null;
  let eventThemeId: string | null = null;
  const previousSetTheme = win.ganymedeSetTheme;

  const apply = () => {
    const prefersDark = mq?.matches ?? false;
    const appTheme =
      win.ganymedeTheme !== undefined ? normalizeThemeSetting(win.ganymedeTheme) : null;
    const storedAppTheme = appTheme === null ? readStoredAppTheme(win) : null;

    let resolved: ResolvedTheme;
    let followsSystem: boolean;
    if (eventOverride !== null) {
      resolved = eventOverride === 'auto' ? (prefersDark ? 'dark' : 'light') : eventOverride;
      followsSystem = eventOverride === 'auto';
    } else if (appTheme !== null) {
      resolved = resolveColorScheme(appTheme.appearance, prefersDark);
      followsSystem = appTheme.appearance === 'system';
    } else {
      const fromQuery = win.location.search
        ? parseThemeValue(new URLSearchParams(win.location.search).get('theme'))
        : null;
      const fromLegacyStorage = parseThemeValue(readStoredTheme(win));
      if (fromQuery !== null || fromLegacyStorage !== null) {
        const legacy = resolveReferenceTheme({
          search: win.location.search,
          stored: readStoredTheme(win),
          prefersDark,
        });
        resolved = legacy.resolved;
        followsSystem = legacy.choice === 'auto';
      } else if (storedAppTheme !== null) {
        resolved = resolveColorScheme(storedAppTheme.appearance, prefersDark);
        followsSystem = storedAppTheme.appearance === 'system';
      } else {
        resolved = prefersDark ? 'dark' : 'light';
        followsSystem = true;
      }
    }

    const themeId = eventThemeId ?? appTheme?.theme ?? storedAppTheme?.theme ?? DEFAULT_THEME_ID;
    const root = doc.documentElement;
    style.textContent = resolved === 'dark' ? stylesheets.dark : stylesheets.light;
    root.dataset.theme = resolved;
    root.dataset.scheme = resolved;
    root.dataset.appTheme = themeId;
    root.style.colorScheme = resolved;

    const vars = themePageVariables(themeId, resolved);
    for (const [cssVar, val] of Object.entries(vars)) {
      root.style.setProperty(cssVar, val);
    }
    if (vars['--editor-number']) {
      root.style.setProperty('--jp-mirror-editor-number-color', vars['--editor-number']);
    }

    const entry = catalogTheme(themeId);
    if (entry) {
      const resolvedBg = entry[resolved].page.windowBg;
      for (const meta of Array.from(
        doc.head.querySelectorAll<HTMLMetaElement>('meta[name="theme-color"]'),
      )) {
        const media = meta.getAttribute('media') ?? '';
        if (followsSystem) {
          if (media.includes('dark')) meta.content = entry.dark.page.windowBg;
          else if (media.includes('light')) meta.content = entry.light.page.windowBg;
          else meta.content = resolvedBg;
        } else {
          meta.content = resolvedBg;
        }
      }
    }

    doc.body.dataset.jpThemeLight = String(resolved === 'light');
    doc.body.dataset.jpThemeName = resolved === 'dark' ? 'JupyterLab Dark' : 'JupyterLab Light';
  };

  const onSchemeChange = () => apply();
  const onThemeEvent = (event: Event) => {
    // A scheme, or, from the browser web app's pane (#1178), the scheme and
    // the theme id of the app around the frame.
    const detail = (event as CustomEvent<unknown>).detail;
    const scheme =
      typeof detail === 'string'
        ? detail
        : detail && typeof detail === 'object'
          ? (detail as { scheme?: unknown }).scheme
          : undefined;
    const parsed = typeof scheme === 'string' ? parseThemeValue(scheme) : null;
    if (!parsed) return;
    eventOverride = parsed;
    const id = detail && typeof detail === 'object' ? (detail as { theme?: unknown }).theme : null;
    if (typeof id === 'string' && catalogTheme(id)) eventThemeId = id;
    apply();
  };
  const onStorage = (event: StorageEvent) => {
    // Framed by the browser web app (#1178), the app is the source of truth:
    // it sends the scheme and the theme id, and another tab's change to the
    // stored theme is not the app's (the app does not follow it either).
    if (win.parent !== win) return;
    if (
      event.key === null ||
      event.key === THEME_STORAGE_KEY ||
      event.key === APP_THEME_STORAGE_KEY
    ) {
      eventOverride = null;
      apply();
    }
  };

  win.ganymedeSetTheme = value => {
    win.ganymedeTheme = value;
    eventOverride = null;
    eventThemeId = null;
    apply();
  };

  apply();
  mq?.addEventListener('change', onSchemeChange);
  win.addEventListener('ganymede-theme', onThemeEvent);
  win.addEventListener('storage', onStorage);

  return {
    dispose() {
      mq?.removeEventListener('change', onSchemeChange);
      win.removeEventListener('ganymede-theme', onThemeEvent);
      win.removeEventListener('storage', onStorage);
      if (previousSetTheme === undefined) delete win.ganymedeSetTheme;
      else win.ganymedeSetTheme = previousSetTheme;
      const root = doc.documentElement;
      delete root.dataset.appTheme;
      delete root.dataset.scheme;
      for (const [, cssVar] of PAGE_TOKEN_CSS_VARS) {
        root.style.removeProperty(cssVar);
      }
      root.style.removeProperty('--jp-mirror-editor-number-color');
      style.remove();
    },
  };
}

export interface ParsedReferenceLocation {
  readonly pageId: string;
  readonly hash: string;
}

/**
 * Resolves the target page and heading anchor from `location.search` and
 * `location.hash`. Supports `?page=device#anchor`, `#device`, `#device/anchor`,
 * and bare `#device-info-options` (auto-matched against bundled pages' headings).
 */
export function parseReferenceLocation(
  pages: readonly ReferencePage[],
  search: string,
  hash: string,
  headingsByPage?: ReadonlyMap<string, readonly ReferenceHeading[]>,
): ParsedReferenceLocation {
  const byId = new Map(pages.map(p => [p.id, p]));
  const rawHash = decodeHash(hash);

  const queryPage = new URLSearchParams(search).get('page')?.trim() ?? '';
  if (queryPage && byId.has(queryPage)) {
    return { pageId: queryPage, hash: rawHash };
  }

  if (rawHash) {
    if (byId.has(rawHash)) {
      return { pageId: rawHash, hash: '' };
    }
    const slash = rawHash.indexOf('/');
    if (slash > 0) {
      const candidatePage = rawHash.slice(0, slash);
      if (byId.has(candidatePage)) {
        return { pageId: candidatePage, hash: rawHash.slice(slash + 1) };
      }
    }
    if (headingsByPage) {
      for (const page of pages) {
        const list = headingsByPage.get(page.id);
        if (list?.some(h => h.id === rawHash)) {
          return { pageId: page.id, hash: rawHash };
        }
      }
    }
  }

  return { pageId: pages[0]?.id ?? '', hash: rawHash };
}

function buildLocationUrl(
  win: Window,
  pages: readonly ReferencePage[],
  pageId: string,
  hash: string,
): string {
  const params = new URLSearchParams(win.location.search);
  if (pages.length > 1 || params.has('page')) {
    params.set('page', pageId);
  }
  const query = params.toString();
  const base = win.location.pathname || 'reference.html';
  return `${base}${query ? `?${query}` : ''}${hash ? `#${encodeURIComponent(hash)}` : ''}`;
}

export interface MountedReferenceApp {
  /** Resolves once the initial page render completes. */
  readonly ready: Promise<void>;
  selectPage(pageId: string, hash?: string, options?: { pushHistory?: boolean }): Promise<void>;
  dispose(): void;
}

export interface MountReferenceAppOptions {
  readonly win?: Window;
  readonly doc?: Document;
  readonly renderMarkdown?: (doc: Document, markdown: string) => Promise<RenderedReferenceFragment>;
}

/** Mounts the interactive offline API reference page inside `root`. */
export function mountReferenceApp(
  root: HTMLElement,
  pages: readonly ReferencePage[],
  options: MountReferenceAppOptions = {},
): MountedReferenceApp {
  const doc = options.doc ?? root.ownerDocument;
  const win = options.win ?? doc.defaultView ?? window;
  const renderMarkdown = options.renderMarkdown ?? renderReferenceFragment;
  const cleanupHighlight = mountSyntaxHighlightStyles(doc);

  // Pre-index headings from Markdown so bare `#anchor` links and cross-page search work immediately.
  const headingsByPage = new Map<string, ReferenceHeading[]>(
    pages.map(p => [p.id, extractMarkdownHeadings(p.markdown)]),
  );
  const pagesById = new Map(pages.map(p => [p.id, p]));

  let activePageId = '';
  let renderedPageId = '';
  let activeHash = '';
  let pendingHash = '';
  let filterQuery = '';
  let sidebarOpen = false;
  let renderSeq = 0;
  let inFlight: {
    readonly seq: number;
    readonly pageId: string;
    readonly promise: Promise<void>;
  } | null = null;
  let disposed = false;

  // Shell DOM (built with createElement/textContent, never raw innerHTML).
  const shell = doc.createElement('div');
  shell.className = 'ref-shell';

  const header = doc.createElement('header');
  header.className = 'ref-header';

  const headerLeft = doc.createElement('div');
  headerLeft.className = 'ref-header-left';

  const menuButton = doc.createElement('button');
  menuButton.type = 'button';
  menuButton.className = 'ref-menu-button';
  menuButton.setAttribute('aria-label', 'Toggle contents');
  menuButton.setAttribute('aria-controls', 'ref-app-sidebar');
  menuButton.setAttribute('aria-expanded', 'false');
  menuButton.textContent = 'Contents';

  const brand = doc.createElement('div');
  brand.className = 'ref-brand';
  const brandTitle = doc.createElement('span');
  brandTitle.className = 'ref-brand-title';
  brandTitle.textContent = 'API Reference';
  brand.append(brandTitle);

  headerLeft.append(menuButton, brand);

  const pageNav = doc.createElement('nav');
  pageNav.className = 'ref-pages';
  pageNav.setAttribute('aria-label', 'Reference pages');

  const pageLinks = new Map<string, HTMLAnchorElement>();
  for (const page of pages) {
    const link = doc.createElement('a');
    link.className = 'ref-page-tab';
    link.href = buildLocationUrl(win, pages, page.id, '');
    link.dataset.pageId = page.id;
    link.textContent = page.label;
    if (page.packageVersion && page.packageVersion !== '0.0.0') {
      const ver = doc.createElement('span');
      ver.className = 'ref-page-version';
      ver.textContent = `v${page.packageVersion}`;
      link.append(' ', ver);
    }
    pageNav.append(link);
    pageLinks.set(page.id, link);
  }

  const searchWrap = doc.createElement('div');
  searchWrap.className = 'ref-search-wrap';
  const searchInput = doc.createElement('input');
  searchInput.type = 'search';
  searchInput.className = 'ref-search';
  searchInput.placeholder = 'Filter API…';
  searchInput.setAttribute('aria-label', 'Filter API reference');
  searchInput.autocomplete = 'off';
  searchInput.spellcheck = false;
  searchWrap.append(searchInput);

  header.append(headerLeft, pageNav, searchWrap);

  const layout = doc.createElement('div');
  layout.className = 'ref-layout';

  const backdrop = doc.createElement('button');
  backdrop.type = 'button';
  backdrop.className = 'ref-backdrop';
  backdrop.setAttribute('aria-label', 'Close contents');
  backdrop.hidden = true;

  const sidebar = doc.createElement('aside');
  sidebar.id = 'ref-app-sidebar';
  sidebar.className = 'ref-sidebar';
  sidebar.setAttribute('aria-label', 'On this page');

  const tocStatus = doc.createElement('div');
  tocStatus.className = 'ref-toc-status';
  tocStatus.setAttribute('aria-live', 'polite');

  const tocNav = doc.createElement('nav');
  tocNav.className = 'ref-toc';

  sidebar.append(tocStatus, tocNav);

  const main = doc.createElement('main');
  main.className = 'ref-main';

  const article = doc.createElement('article');
  article.className = 'ref-content';
  main.append(article);

  layout.append(backdrop, sidebar, main);
  shell.append(header, layout);
  root.replaceChildren(shell);

  const setSidebarOpen = (open: boolean) => {
    sidebarOpen = open;
    shell.classList.toggle('ref-sidebar-open', open);
    menuButton.setAttribute('aria-expanded', String(open));
    backdrop.hidden = !open;
  };

  const updateUrl = (pageId: string, hash: string, push: boolean) => {
    const url = buildLocationUrl(win, pages, pageId, hash);
    // Framed by the browser web app (#1178): a page switch inside the frame
    // replaces its entry, so Back after Close leaves no hidden entries behind.
    const framed = win.parent !== win;
    try {
      if (push && !framed) win.history.pushState({ pageId, hash }, '', url);
      else win.history.replaceState({ pageId, hash }, '', url);
    } catch {
      // Restricted origins may disallow history updates.
    }
  };

  const highlightActiveToc = (hash: string) => {
    activeHash = hash;
    for (const a of Array.from(tocNav.querySelectorAll<HTMLAnchorElement>('a.ref-toc-link'))) {
      const matches =
        a.dataset.tocPage === activePageId && a.dataset.tocHash === hash && hash !== '';
      a.classList.toggle('active', matches);
      if (matches) a.setAttribute('aria-current', 'location');
      else a.removeAttribute('aria-current');
    }
  };

  const scrollToAnchor = (hash: string) => {
    highlightActiveToc(hash);
    if (!hash) {
      if (typeof main.scrollTo === 'function') main.scrollTo({ top: 0 });
      else main.scrollTop = 0;
      return;
    }
    const target = doc.getElementById(hash);
    if (target && article.contains(target)) {
      if (typeof target.scrollIntoView === 'function') {
        target.scrollIntoView({ block: 'start' });
      }
    }
  };

  const renderToc = () => {
    const query = filterQuery.trim().toLowerCase();
    const fragment = doc.createDocumentFragment();

    if (!query) {
      tocStatus.textContent = '';
      const list = headingsByPage.get(activePageId) ?? [];
      const entries = list.filter(h => h.level >= 2 && h.level <= 4);
      if (entries.length === 0) {
        tocNav.replaceChildren();
        return;
      }
      const ul = doc.createElement('ul');
      ul.className = 'ref-toc-list';
      for (const h of entries) {
        const li = doc.createElement('li');
        li.className = `ref-toc-item ref-toc-depth-${h.level}`;
        const a = doc.createElement('a');
        a.className = 'ref-toc-link';
        a.href = `#${encodeURIComponent(h.id)}`;
        a.dataset.tocPage = activePageId;
        a.dataset.tocHash = h.id;
        a.textContent = h.text;
        li.append(a);
        ul.append(li);
      }
      fragment.append(ul);
      tocNav.replaceChildren(fragment);
      highlightActiveToc(activeHash);
      return;
    }

    // Filter across all bundled pages (active page first) so any method is easy to find.
    const orderedPages = [
      ...pages.filter(p => p.id === activePageId),
      ...pages.filter(p => p.id !== activePageId),
    ];
    let totalMatches = 0;
    for (const page of orderedPages) {
      const matches = (headingsByPage.get(page.id) ?? []).filter(
        h => h.level >= 2 && h.text.toLowerCase().includes(query),
      );
      if (matches.length === 0) continue;
      totalMatches += matches.length;

      if (pages.length > 1) {
        const groupLabel = doc.createElement('div');
        groupLabel.className = 'ref-toc-group';
        groupLabel.textContent = page.label;
        fragment.append(groupLabel);
      }

      const ul = doc.createElement('ul');
      ul.className = 'ref-toc-list';
      for (const h of matches) {
        const li = doc.createElement('li');
        li.className = `ref-toc-item ref-toc-depth-${Math.min(h.level, 4)}`;
        const a = doc.createElement('a');
        a.className = 'ref-toc-link';
        a.href =
          page.id === activePageId
            ? `#${encodeURIComponent(h.id)}`
            : buildLocationUrl(win, pages, page.id, h.id);
        a.dataset.tocPage = page.id;
        a.dataset.tocHash = h.id;
        a.textContent = h.text;
        li.append(a);
        ul.append(li);
      }
      fragment.append(ul);
    }

    tocStatus.textContent =
      totalMatches === 0
        ? 'No matching sections'
        : `${totalMatches} ${totalMatches === 1 ? 'match' : 'matches'}`;
    tocNav.replaceChildren(fragment);
    highlightActiveToc(activeHash);
  };

  const selectPage = async (
    pageId: string,
    hash = '',
    navOptions: { pushHistory?: boolean } = {},
  ): Promise<void> => {
    if (disposed) return;
    if (pages.length === 0) {
      const empty = doc.createElement('p');
      empty.className = 'ref-empty';
      empty.textContent = 'No API reference pages are bundled in this build.';
      article.replaceChildren(empty);
      tocNav.replaceChildren();
      return;
    }

    const page = pagesById.get(pageId) ?? pages[0]!;

    for (const [id, link] of pageLinks) {
      const current = id === page.id;
      link.classList.toggle('active', current);
      if (current) link.setAttribute('aria-current', 'page');
      else link.removeAttribute('aria-current');
    }

    if (navOptions.pushHistory !== undefined) {
      updateUrl(page.id, hash, navOptions.pushHistory);
    }

    // Coalesce same-page navigations (such as popstate followed immediately by
    // hashchange during Back/Forward) onto the in-flight render instead of cancelling it.
    if (inFlight && inFlight.pageId === page.id) {
      pendingHash = hash;
      return inFlight.promise;
    }

    // Already rendered and committed on this page: cancel any other in-flight
    // render and scroll directly to the requested anchor.
    if (page.id === renderedPageId && article.childNodes.length > 0) {
      renderSeq++;
      inFlight = null;
      activePageId = page.id;
      pendingHash = hash;
      doc.title = `${page.title} — Ganymede`;
      renderToc();
      scrollToAnchor(hash);
      postToFrameParent({ type: REFERENCE_PAGE_MESSAGE, page: page.id }, win);
      return;
    }

    const seq = ++renderSeq;
    activePageId = page.id;
    pendingHash = hash;
    doc.title = `${page.title} — Ganymede`;
    renderToc();

    const promise = (async () => {
      try {
        const { fragment, headings } = await renderMarkdown(doc, page.markdown);
        if (disposed || seq !== renderSeq) return;
        renderedPageId = page.id;
        article.replaceChildren(fragment);
        headingsByPage.set(page.id, headings);
        renderToc();
        scrollToAnchor(pendingHash);
        postToFrameParent({ type: REFERENCE_PAGE_MESSAGE, page: page.id }, win);
      } finally {
        if (inFlight?.seq === seq) inFlight = null;
      }
    })();
    inFlight = { seq, pageId: page.id, promise };
    return promise;
  };

  // Event listeners.
  const onMenuClick = () => setSidebarOpen(!sidebarOpen);
  const onBackdropClick = () => setSidebarOpen(false);
  const onSearchInput = () => {
    filterQuery = searchInput.value;
    renderToc();
    if (filterQuery && !sidebarOpen) setSidebarOpen(true);
  };

  const onPageNavClick = (event: MouseEvent) => {
    if (event.defaultPrevented || event.button !== 0) return;
    if (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
    const target = (event.target as Element | null)?.closest<HTMLAnchorElement>('a[data-page-id]');
    if (!target) return;
    event.preventDefault();
    const id = target.dataset.pageId!;
    void selectPage(id, '', { pushHistory: true });
    setSidebarOpen(false);
  };

  const onTocClick = (event: MouseEvent) => {
    if (event.defaultPrevented || event.button !== 0) return;
    if (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
    const target = (event.target as Element | null)?.closest<HTMLAnchorElement>('a.ref-toc-link');
    if (!target) return;
    event.preventDefault();
    const targetPage = target.dataset.tocPage ?? activePageId;
    const targetHash = target.dataset.tocHash ?? '';
    void selectPage(targetPage, targetHash, { pushHistory: true });
    setSidebarOpen(false);
  };

  const onArticleClick = (event: MouseEvent) => {
    if (event.defaultPrevented || event.button !== 0) return;
    if (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
    const link = (event.target as Element | null)?.closest<HTMLAnchorElement>('a[href]');
    if (!link) return;

    if (link.dataset.refPage && pagesById.has(link.dataset.refPage)) {
      event.preventDefault();
      void selectPage(link.dataset.refPage, link.dataset.refHash ?? '', { pushHistory: true });
      return;
    }

    const rawHref = link.getAttribute('href') ?? '';
    if (rawHref.startsWith('#')) {
      event.preventDefault();
      const targetHash = decodeHash(rawHref.slice(1));
      updateUrl(activePageId, targetHash, true);
      scrollToAnchor(targetHash);
    }
  };

  const onKeyDown = (event: KeyboardEvent) => {
    if (event.key === 'Escape') {
      if (doc.activeElement === searchInput) {
        if (searchInput.value) {
          searchInput.value = '';
          filterQuery = '';
          renderToc();
        } else {
          searchInput.blur();
        }
        event.preventDefault();
      } else if (sidebarOpen) {
        setSidebarOpen(false);
        event.preventDefault();
      }
      return;
    }
    if (event.key === '/' && !event.metaKey && !event.ctrlKey && !event.altKey) {
      const active = doc.activeElement;
      const inEditable =
        active instanceof HTMLInputElement ||
        active instanceof HTMLTextAreaElement ||
        (active instanceof HTMLElement && active.isContentEditable);
      if (!inEditable) {
        event.preventDefault();
        searchInput.focus();
        searchInput.select();
      }
    }
  };

  const onLocationChange = () => {
    const next = parseReferenceLocation(
      pages,
      win.location.search,
      win.location.hash,
      headingsByPage,
    );
    void selectPage(next.pageId, next.hash);
  };

  menuButton.addEventListener('click', onMenuClick);
  backdrop.addEventListener('click', onBackdropClick);
  searchInput.addEventListener('input', onSearchInput);
  pageNav.addEventListener('click', onPageNavClick);
  tocNav.addEventListener('click', onTocClick);
  article.addEventListener('click', onArticleClick);
  doc.addEventListener('keydown', onKeyDown);
  win.addEventListener('hashchange', onLocationChange);
  win.addEventListener('popstate', onLocationChange);

  const initial = parseReferenceLocation(
    pages,
    win.location.search,
    win.location.hash,
    headingsByPage,
  );
  const ready = selectPage(initial.pageId, initial.hash);

  return {
    ready,
    selectPage,
    dispose() {
      disposed = true;
      renderSeq++;
      inFlight = null;
      menuButton.removeEventListener('click', onMenuClick);
      backdrop.removeEventListener('click', onBackdropClick);
      searchInput.removeEventListener('input', onSearchInput);
      pageNav.removeEventListener('click', onPageNavClick);
      tocNav.removeEventListener('click', onTocClick);
      article.removeEventListener('click', onArticleClick);
      doc.removeEventListener('keydown', onKeyDown);
      win.removeEventListener('hashchange', onLocationChange);
      win.removeEventListener('popstate', onLocationChange);
      cleanupHighlight();
    },
  };
}
