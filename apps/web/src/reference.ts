/**
 * reference.html: offline cell API reference (#423).
 *
 * Loads the reference Markdown bundled at build time from `virtual:reference-docs`
 * and renders it with JupyterLab's Markdown parser, CodeMirror highlighting and
 * sanitizer, following Ganymede's light/dark theme.
 */
import light from '@jupyterlab/theme-light-extension/style/variables.css?inline';
import dark from '@jupyterlab/theme-dark-extension/style/variables.css?inline';
import pages from 'virtual:reference-docs';
import { installReferenceTheme, mountReferenceApp } from './lib/reference';

import './styles/app.css';
import './styles/reference.css';

installReferenceTheme(document, window, { light, dark });

const root = document.getElementById('reference-root');
if (root) {
  mountReferenceApp(root, pages);
}
