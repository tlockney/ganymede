// Fails if the production bundle in dist/ contains the e2e test hook (#1174).
// `npm run build:e2e` adds `window.__ganymedeE2E` (src/lib/e2e-hooks.ts); a
// plain `npm run build` must not. Run after `npm run build`.
import { readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';

const dir = process.argv[2] ?? 'dist';
const MARKER = '__ganymedeE2E';

function* files(d) {
  for (const e of readdirSync(d, { withFileTypes: true })) {
    const p = join(d, e.name);
    if (e.isDirectory()) yield* files(p);
    else yield p;
  }
}

let found = [];
let count = 0;
for (const f of files(dir)) {
  count++;
  if (readFileSync(f).includes(MARKER)) found.push(f);
}
if (count === 0) {
  console.error(`check-no-e2e-hooks: ${dir}/ has no files; run npm run build first.`);
  process.exit(1);
}
if (found.length > 0) {
  console.error(
    `check-no-e2e-hooks: ${MARKER} found in the build (an e2e build, or a hook call outside if (E2E_HOOKS)):\n  ${found.join('\n  ')}`,
  );
  process.exit(1);
}
console.log(`check-no-e2e-hooks: no ${MARKER} in ${count} files in ${dir}/.`);
