// Skills bundled with the built-in agent (#1149).
//
// A skill is a Markdown file with `name` and `description` front matter,
// imported here as text (`?raw`) so Vite puts it in the lazy `agent-*`
// chunks. The preamble lists each skill; the agent reads one in full with
// `skill_read` when a task calls for it. The journal skill is an in-app
// copy of Ganymede's plugin skill, and scripts/check-agent-skills.mjs
// checks it against upstream.

import { obj, opt, str } from '@earendil-works/pi-schema';
import { defineTool } from '@earendil-works/pi-durable';
import journalSkill from '../skills/journal/SKILL.md?raw';
import journalPython from '../skills/journal/python.md?raw';
import journalTypescript from '../skills/journal/typescript.md?raw';
import notebookPrograms from '../skills/notebook-programs/SKILL.md?raw';
import typescriptNotebooks from '../skills/typescript-notebooks/SKILL.md?raw';

export interface Skill {
  name: string;
  description: string;
  /** The Markdown body, with the front matter stripped. */
  body: string;
  /** Other files the skill links to, by name, read with `skill_read(name, file)`. */
  files: Record<string, string>;
}

const FRONT_MATTER = /^---\r?\n([\s\S]*?)\r?\n---\r?\n?/;

/** Parses front matter (name, description); throws on a missing field. */
export function parseSkill(text: string, files: Record<string, string> = {}): Skill {
  const match = FRONT_MATTER.exec(text);
  if (!match) {
    throw new Error('Skill text has no YAML front matter (--- ... ---).');
  }

  const fields: Record<string, string> = {};
  for (const line of match[1]!.split(/\r?\n/)) {
    if (!line.trim() || line.trim().startsWith('#')) continue;
    const at = line.indexOf(':');
    if (at < 0) continue;
    const key = line.slice(0, at).trim();
    if (!key) continue;
    let value = line.slice(at + 1).trim();
    if (
      value.length >= 2 &&
      ((value.startsWith('"') && value.endsWith('"')) ||
        (value.startsWith("'") && value.endsWith("'")))
    ) {
      value = value.slice(1, -1);
    }
    fields[key] = value;
  }

  const name = fields.name?.trim();
  const description = fields.description?.trim();
  if (!name) throw new Error('Skill front matter is missing "name".');
  if (!description) throw new Error('Skill front matter is missing "description".');

  return {
    name,
    description,
    body: text
      .slice(match[0].length)
      .replace(/^\r?\n/, '')
      .trimEnd(),
    files,
  };
}

/** The skills the built-in agent carries, in the order the preamble lists them. */
export const SKILLS: readonly Skill[] = [
  parseSkill(journalSkill, {
    'typescript.md': journalTypescript,
    'python.md': journalPython,
  }),
  parseSkill(typescriptNotebooks),
  parseSkill(notebookPrograms),
];

/** The preamble's list of skills. */
export function skillIndex(skills: readonly Skill[] = SKILLS): string {
  return [
    'Skills: read one with skill_read before work its description covers.',
    ...skills.map(skill => `- ${skill.name}: ${skill.description}`),
  ].join('\n');
}

/** The read-only `skill_read` tool. */
export function createSkillTool(skills: readonly Skill[] = SKILLS) {
  return defineTool({
    name: 'skill_read',
    description:
      'Read a bundled skill: Markdown instructions for a recurring kind of work, listed in this preamble. ' +
      'Call it with the skill name before work its description covers; pass `file` for one of the extra files the skill lists.',
    parameters: obj({ name: str(), file: opt(str()) }),
    replay: 'safe',
    execute: async args => {
      const skill = skills.find(candidate => candidate.name === args.name);
      if (!skill) {
        return fail(
          `No skill named "${args.name}". Skills: ${skills.map(s => s.name).join(', ')}.`,
        );
      }

      if (args.file === undefined) {
        const names = Object.keys(skill.files);
        const files = names.length
          ? `\n\nFiles: ${names.join(', ')} (read with skill_read(name, file))`
          : '';
        return text(`${skill.body}${files}`);
      }

      const file = Object.hasOwn(skill.files, args.file) ? skill.files[args.file] : undefined;
      if (file === undefined) {
        const names = Object.keys(skill.files);
        return fail(
          names.length
            ? `No file "${args.file}" in skill "${skill.name}". Files: ${names.join(', ')}.`
            : `Skill "${skill.name}" has no files.`,
        );
      }
      return text(file.trimEnd());
    },
  });
}

function text(value: string) {
  return { output: [{ type: 'text' as const, text: value }] };
}

function fail(message: string) {
  return { ...text(message), isError: true };
}
