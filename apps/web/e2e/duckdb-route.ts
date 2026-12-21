// Serves DuckDB's wasm and worker from the package instead of jsDelivr, so a
// spec runs without the network.
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import type { Page } from '@playwright/test';

const DIST = join(process.cwd(), 'node_modules/@duckdb/duckdb-wasm/dist');
export const JSDELIVR =
  /^https:\/\/cdn\.jsdelivr\.net\/npm\/@duckdb\/duckdb-wasm@[\d.]+\/dist\/([\w.-]+)$/;

/** DuckDB's wasm and worker come from the package, not jsDelivr. */
export async function serveDuckdb(page: Page) {
  await page.context().route(JSDELIVR, route => {
    const file = JSDELIVR.exec(route.request().url())![1];
    return route.fulfill({
      body: readFileSync(join(DIST, file)),
      contentType: file.endsWith('.wasm') ? 'application/wasm' : 'text/javascript',
      headers: {
        'access-control-allow-origin': '*',
        'cross-origin-resource-policy': 'cross-origin',
      },
    });
  });
}
