// Docs for a feature the latest release doesn't have carry the standard
// note (CLAUDE.md, #408):
//
//   > [!NOTE]
//   > **Unreleased.** Available only from a build of `main` (HEAD), ...
//
// The release finds these notes by grepping for "Unreleased\." and removes
// them, so any other way of saying it, such as an inline "(unreleased)",
// ships still saying so. This fails on any "unreleased" outside such a
// note. releasing.md is skipped: it describes the notes.
//
// The apps (apps/) release with Ganymede (#1191), so their docs use the
// same note, and the same release removes it. In site/index.html a note
// may sit in an HTML comment, as a marker that renders nothing.
// apps/web/scripts/check-unreleased.mjs checks the apps' files by the
// same rule when the web app's own `npm run check` runs.
import { readdirSync, readFileSync, existsSync } from 'node:fs';

const root = new URL('../../', import.meta.url);
// The pages the release checks (scripts/release.sh, CLAUDE.md): the docs
// site's, the landing page, the apps' READMEs, docs and packages', and the
// Python client's README.
const markdown = (dir) => (existsSync(new URL(dir, root)) ? readdirSync(new URL(dir, root)).filter((f) => f.endsWith('.md') && f !== 'releasing.md').map((f) => `${dir}${f}`) : []);
const packages = existsSync(new URL('apps/web/packages/', root)) ? readdirSync(new URL('apps/web/packages/', root)) : [];
const files = [
  'README.md',
  ...markdown('docs/'),
  'site/index.html',
  'apps/web/README.md',
  'apps/apple/README.md',
  'clients/python/README.md',
  ...markdown('apps/web/docs/'),
  ...packages.flatMap((p) => [`apps/web/packages/${p}/README.md`, ...markdown(`apps/web/packages/${p}/docs/`)]),
].filter((f) => existsSync(new URL(f, root)));
const problems = [];

for (const file of files) {
  let fenced = false;
  readFileSync(new URL(file, root), 'utf8')
    .split('\n')
    .forEach((line, i) => {
      if (/^\s*(```|~~~)/.test(line)) fenced = !fenced;
      if (fenced) return;
      // Code spans quote the note's words rather than make a note.
      const text = line.replace(/`[^`]*`/g, '');
      if (!/unreleased/i.test(text)) return;
      const where = `${file}:${i + 1}`;
      if (!text.includes('**Unreleased.**')) {
        problems.push(`${where}: say "unreleased" with the standard note, not inline`);
      } else if (file.endsWith('.md') && !/^\s*>/.test(text)) {
        problems.push(`${where}: put the note in a "> [!NOTE]" block`);
      }
    });
}

if (problems.length > 0) {
  console.error(`Unreleased notes (CLAUDE.md, "Documenting unreleased features"):\n  ${problems.join('\n  ')}`);
  process.exit(1);
}
