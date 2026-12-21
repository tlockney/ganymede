#!/usr/bin/env node
// Checks the built-in agent's in-app copy of Ganymede's journal skill
// against the plugin files in this tree, plugins/ganymede-journal/skills/
// journal/ at the repository root (#1149, #1187).
//
//   node scripts/check-agent-skills.mjs           # check, exit 1 on a change
//   node scripts/check-agent-skills.mjs --update  # write UPSTREAM.json
//
// The copy in packages/agent/skills/journal/ is adapted for the built-in
// agent, so it can't be copied in; this only says when the plugin's files
// moved so the copy can be brought up to date.
import { createHash } from 'node:crypto';
import { readFileSync, writeFileSync } from 'node:fs';

const root = new URL('../', import.meta.url);
const upstreamUrl = new URL('packages/agent/skills/journal/UPSTREAM.json', root);
const files = ['SKILL.md', 'typescript.md', 'python.md'];
// apps/web/ is two levels below the repository root.
const sourceDir = new URL('../../plugins/ganymede-journal/skills/journal/', root);

const hashes = {};
for (const file of files) {
  let bytes;
  try {
    bytes = readFileSync(new URL(file, sourceDir));
  } catch (error) {
    console.error(`check-agent-skills: couldn't read ${file} in the plugin: ${error.message}`);
    process.exit(1);
  }
  hashes[file] = createHash('sha256').update(bytes).digest('hex');
}

if (process.argv.includes('--update')) {
  writeFileSync(upstreamUrl, `${JSON.stringify({ files: hashes }, null, 2)}\n`);
  console.log('check-agent-skills: wrote UPSTREAM.json.');
  process.exit(0);
}

const upstream = JSON.parse(readFileSync(upstreamUrl, 'utf8'));
const changed = files.filter(file => upstream.files?.[file] !== hashes[file]);
if (changed.length > 0) {
  console.error('check-agent-skills: the journal plugin skill changed:');
  for (const file of changed) {
    console.error(`  ${file}: ${upstream.files?.[file] ?? '(missing)'} -> ${hashes[file]}`);
  }
  console.error(
    'The journal plugin skill changed. Update packages/agent/skills/journal to match, ' +
      'then set UPSTREAM.json to the new hashes (node scripts/check-agent-skills.mjs --update writes them).',
  );
  process.exit(1);
}

console.log('check-agent-skills: journal skill matches the plugin in this tree.');
