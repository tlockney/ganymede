#!/usr/bin/env node
// Checks the built-in agent's in-app copy of Ganymede's journal skill
// against the plugin files at the GANYMEDE_REF pin (#1149).
//
//   node scripts/check-agent-skills.mjs           # check, exit 1 on a change
//   node scripts/check-agent-skills.mjs --update  # write UPSTREAM.json
//
// The copy in packages/agent/skills/journal/ is adapted for the built-in
// agent, so it can't be fetched and dropped in; this only says when upstream
// moved so the copy can be brought up to date.
import { createHash } from 'node:crypto';
import { readFileSync, writeFileSync } from 'node:fs';

const root = new URL('../', import.meta.url);
const upstreamUrl = new URL('packages/agent/skills/journal/UPSTREAM.json', root);
const files = ['SKILL.md', 'typescript.md', 'python.md'];
const sourceDir = 'plugins/ganymede-journal/skills/journal';

const ci = readFileSync(new URL('.github/workflows/ci.yml', root), 'utf8');
const refs = [...ci.matchAll(/^\s*GANYMEDE_REF:\s*(\S+)\s*$/gm)].map(match => match[1]);
if (refs.length !== 1) {
  console.error(
    `check-agent-skills: expected one GANYMEDE_REF line in .github/workflows/ci.yml, found ${refs.length}.`,
  );
  process.exit(1);
}
const ref = refs[0];

const hashes = {};
for (const file of files) {
  const url = `https://raw.githubusercontent.com/tlockney/ganymede/${ref}/${sourceDir}/${file}`;
  let bytes;
  try {
    const response = await fetch(url);
    if (!response.ok) throw new Error(`HTTP ${response.status}`);
    bytes = Buffer.from(await response.arrayBuffer());
  } catch (error) {
    console.error(`check-agent-skills: couldn't fetch ${file} at ${ref}: ${error.message}`);
    process.exit(1);
  }
  hashes[file] = createHash('sha256').update(bytes).digest('hex');
}

if (process.argv.includes('--update')) {
  writeFileSync(upstreamUrl, `${JSON.stringify({ ganymede_ref: ref, files: hashes }, null, 2)}\n`);
  console.log(`check-agent-skills: wrote UPSTREAM.json for ${ref}.`);
  process.exit(0);
}

const upstream = JSON.parse(readFileSync(upstreamUrl, 'utf8'));
const changed = files.filter(file => upstream.files?.[file] !== hashes[file]);
if (changed.length > 0) {
  console.error('check-agent-skills: the journal plugin skill changed upstream:');
  for (const file of changed) {
    console.error(`  ${file}: ${upstream.files?.[file] ?? '(missing)'} -> ${hashes[file]}`);
  }
  console.error(
    'The journal plugin skill changed in Ganymede. Update packages/agent/skills/journal to match, ' +
      'then set UPSTREAM.json to the new commit and hashes (node scripts/check-agent-skills.mjs --update writes them).',
  );
  process.exit(1);
}

console.log(`check-agent-skills: journal skill matches Ganymede ${ref}.`);
