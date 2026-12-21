// Text and date helpers for the page that draws the browser fallback's
// prompts and `ui.*` dialogs (src/browser.ts), shared by ganymede-ui's
// notebook page and the JupyterLab extension (packages/jupyterlab-device,
// ganymede-ui#1221), so both say and parse the same thing. Exported from
// `/browser`.

import type { DateMode } from "./device.ts";

/** "A cell in Io.ipynb (Python 3) asks to use this device." */
export function askMessage(asker?: string): string {
  return asker ? `A cell in ${asker} asks to use this device.` : "A cell asks to use this device.";
}

/** Longest preview a prompt shows, in characters. */
export const PREVIEW_LENGTH = 80;

// Control and format characters: they don't show, and the bidi ones
// reorder what follows them. The zero-width joiner stays, so joined
// emoji keep their shape.
const HIDDEN = /(?!\u200d)[\p{Cc}\p{Cf}]/gu;

/**
 * `detail` on one line, at most `max` characters, ending in "…" when
 * shortened. `undefined` for no detail; an empty text previews as "", and
 * a text of only spaces as " ". Control and format characters (bidi
 * overrides, zero-width and tag characters) are left out, so the preview
 * can't read differently from what is copied.
 */
export function previewText(detail: string | undefined, max = PREVIEW_LENGTH): string | undefined {
  if (detail === undefined) return undefined;
  // Whitespace becomes spaces before the hidden characters go, and runs
  // of spaces fold after, so a removed character leaves no double space.
  const line = detail.replace(/\s/g, " ").replace(HIDDEN, "").replace(/ +/g, " ").trim();
  if (line === "" && detail !== "") return " ";
  const chars = Array.from(line);
  return chars.length > max ? `${chars.slice(0, max - 1).join("").trimEnd()}…` : line;
}

const pad2 = (n: number) => String(n).padStart(2, "0");
const pad4 = (n: number) => String(n).padStart(4, "0");

/** The `<input>` type that picks a `DateMode`. */
export function dateInputType(mode: DateMode): "date" | "time" | "datetime-local" {
  return mode === "date" ? "date" : mode === "time" ? "time" : "datetime-local";
}

/** Formats a Date for `<input type="date"|"time"|"datetime-local">` in local time. */
export function formatDateInput(date: Date, mode: DateMode): string {
  const y = pad4(date.getFullYear());
  const m = pad2(date.getMonth() + 1);
  const d = pad2(date.getDate());
  const hh = pad2(date.getHours());
  const mm = pad2(date.getMinutes());
  if (mode === "date") return `${y}-${m}-${d}`;
  if (mode === "time") return `${hh}:${mm}`;
  return `${y}-${m}-${d}T${hh}:${mm}`;
}

/** Parses `<input type="date"|"time"|"datetime-local">` text back into a local Date; `null` when it isn't one. */
export function parseDateInput(value: string, mode: DateMode, base: Date): Date | null {
  if (!value) return null;
  if (mode === "date") {
    const match = /^(\d{4})-(\d{2})-(\d{2})$/.exec(value);
    if (!match) return null;
    return localDate(Number(match[1]), Number(match[2]), Number(match[3]), 0, 0, 0);
  }
  if (mode === "time") {
    const match = /^(\d{2}):(\d{2})(?::(\d{2}))?$/.exec(value);
    if (!match) return null;
    const hh = Number(match[1]);
    const mm = Number(match[2]);
    const ss = match[3] ? Number(match[3]) : 0;
    if (hh > 23 || mm > 59 || ss > 59) return null;
    const parsed = new Date(base.getTime());
    parsed.setHours(hh, mm, ss, 0);
    return parsed;
  }
  const match = /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2})(?::(\d{2}))?$/.exec(value);
  if (!match) return null;
  const hh = Number(match[4]);
  const mm = Number(match[5]);
  const ss = match[6] ? Number(match[6]) : 0;
  if (hh > 23 || mm > 59 || ss > 59) return null;
  return localDate(Number(match[1]), Number(match[2]), Number(match[3]), hh, mm, ss);
}

/** A local Date, or null when the day doesn't exist (February 30). */
function localDate(y: number, m: number, d: number, hh: number, mm: number, ss: number): Date | null {
  const parsed = new Date(0);
  parsed.setFullYear(y, m - 1, d);
  parsed.setHours(hh, mm, ss, 0);
  if (parsed.getFullYear() !== y || parsed.getMonth() !== m - 1 || parsed.getDate() !== d) return null;
  return parsed;
}

/** Clamps `date` into `[min, max]` when the bounds are ordered. */
export function clampDate(date: Date, min?: Date, max?: Date): Date {
  if (min && max && min.getTime() > max.getTime()) return date;
  let time = date.getTime();
  if (min && time < min.getTime()) time = min.getTime();
  if (max && time > max.getTime()) time = max.getTime();
  return new Date(time);
}

/**
 * The `min` and `max` attributes for a date picker's input, in its
 * format: none for bounds out of order, and for `time`, only a bound on
 * the same day as `base`, the day the picked time lands on.
 */
export function dateInputBounds(mode: DateMode, base: Date, min?: Date, max?: Date): { min?: string; max?: string } {
  if (min && max && min.getTime() > max.getTime()) return {};
  const fits = (bound: Date | undefined): bound is Date => bound !== undefined && (mode !== "time" || sameLocalDay(bound, base));
  return {
    ...(fits(min) && { min: formatDateInput(min, mode) }),
    ...(fits(max) && { max: formatDateInput(max, mode) }),
  };
}

function sameLocalDay(a: Date, b: Date): boolean {
  return a.getFullYear() === b.getFullYear() && a.getMonth() === b.getMonth() && a.getDate() === b.getDate();
}
