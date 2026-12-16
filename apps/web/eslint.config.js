import js from '@eslint/js';
import prettier from 'eslint-config-prettier';
import reactHooks from 'eslint-plugin-react-hooks';
import reactRefresh from 'eslint-plugin-react-refresh';
import globals from 'globals';
import tseslint from 'typescript-eslint';

export default tseslint.config(
  {
    ignores: [
      '.claude',
      'dist',
      'dist-quicklook',
      'dist-runner',
      'packages/*/dist',
      'coverage',
      'playwright-report',
      'test-results',
      'dev-dist',
      'apple/build',
      '.ganymede',
      // Imported from tlockney/ganymede-device in its own style (#560);
      // checked by its own tsc and tests until it moves to this config.
      'packages/device',
      // The JupyterLab extension's build output (#1221).
      'packages/jupyterlab-device/lib',
      'packages/jupyterlab-device/labextension',
      'packages/jupyterlab-device/test-results',
      'packages/jupyterlab-device/playwright-report',
    ],
  },
  js.configs.recommended,
  ...tseslint.configs.recommended,
  {
    files: ['src/**/*.{ts,tsx}'],
    languageOptions: { globals: globals.browser },
    plugins: { 'react-hooks': reactHooks, 'react-refresh': reactRefresh },
    rules: {
      // The classic hook rules. The React Compiler rules in the plugin's
      // recommended set flag the imperative Lumino code this app is built
      // on, and the app doesn't use the compiler.
      'react-hooks/rules-of-hooks': 'error',
      'react-hooks/exhaustive-deps': 'warn',
      'react-refresh/only-export-components': ['warn', { allowConstantExport: true }],
    },
  },
  {
    files: [
      'e2e/**/*.ts',
      'scripts/**/*.{js,mjs}',
      'apple/scripts/**/*.mjs',
      '*.config.{js,ts}',
      'packages/*/*.config.ts',
      'packages/*/src/**/*.ts',
    ],
    languageOptions: { globals: globals.node },
  },
  {
    files: ['public/**/*.js'],
    languageOptions: { globals: globals.serviceworker },
  },
  {
    rules: {
      '@typescript-eslint/no-unused-vars': [
        'error',
        { argsIgnorePattern: '^_', varsIgnorePattern: '^_' },
      ],
    },
  },
  prettier,
);
