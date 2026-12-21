// Docs for a feature the latest release doesn't have carry the standard
// note (CLAUDE.md, #338):
//
//   > [!NOTE]
//   > **Unreleased.** Available only from a build of `main` (HEAD), ...
//
// The release finds these notes by grepping for "Unreleased\." and removes
// them, so any other way of saying it, such as an inline "(unreleased)",
// ships still saying so. This fails on any "unreleased" outside such a
// note. releasing.md is skipped: it describes the notes.
//
// The apps release with Ganymede (#1191), so this is Ganymede's note and
// rule: docs/scripts/check-unreleased.mjs checks the same files and the
// docs site's. This one checks the apps' own, where `npm run check` runs.
import { readdirSync, readFileSync, existsSync } from 'node:fs';

const root = new URL('../', import.meta.url);
const markdown = dir =>
  existsSync(new URL(dir, root))
    ? readdirSync(new URL(dir, root))
        .filter(f => f.endsWith('.md') && f !== 'releasing.md')
        .map(f => `${dir}${f}`)
    : [];
const packages = existsSync(new URL('packages/', root))
  ? readdirSync(new URL('packages/', root))
  : [];
const files = [
  'README.md',
  '../apple/README.md',
  ...markdown('docs/'),
  ...packages.flatMap(p => [`packages/${p}/README.md`, ...markdown(`packages/${p}/docs/`)]),
].filter(f => existsSync(new URL(f, root)));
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
        problems.push(`${where}: put **Unreleased.** in a "> [!NOTE]" block`);
      }
    });
}

if (problems.length > 0) {
  console.error(
    `Unreleased notes (CLAUDE.md, "Documenting unreleased features"):\n  ${problems.join('\n  ')}`,
  );
  process.exit(1);
}
