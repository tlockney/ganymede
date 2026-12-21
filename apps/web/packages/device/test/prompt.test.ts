// The page-side text and date helpers (src/prompt.ts), exported from
// `/browser` for ganymede-ui's page and the JupyterLab extension.
import { test } from "node:test";
import assert from "node:assert/strict";
import {
  askMessage,
  clampDate,
  dateInputBounds,
  dateInputType,
  formatDateInput,
  parseDateInput,
  PREVIEW_LENGTH,
  previewText,
} from "../src/browser.ts";

test("askMessage names the notebook when it knows it", () => {
  assert.equal(askMessage("Io.ipynb"), "A cell in Io.ipynb asks to use this device.");
  assert.equal(askMessage(), "A cell asks to use this device.");
});

test("previewText keeps one short line that reads as what is copied", () => {
  assert.equal(previewText(undefined), undefined);
  assert.equal(previewText(""), "");
  assert.equal(previewText("a\n  b"), "a b");
  assert.equal(previewText("x".repeat(PREVIEW_LENGTH)), "x".repeat(PREVIEW_LENGTH));
  const long = previewText("x".repeat(PREVIEW_LENGTH + 1))!;
  assert.equal(Array.from(long).length, PREVIEW_LENGTH);
  assert.ok(long.endsWith("…"));
  assert.equal(previewText("😀".repeat(10), 5), "😀😀😀😀…");
  assert.equal(previewText("  \n "), " ");
  assert.equal(previewText("pay \u202Eevil\u202C now\u0007"), "pay evil now");
  assert.equal(previewText("pay\u{E0041}\u{E0042}x \u200B\u2060y"), "payx y");
  assert.equal(previewText("👩\u200D💻"), "👩\u200D💻");
});

test("date inputs format and parse in local time, and refuse days that don't exist", () => {
  const base = new Date(2026, 10, 4, 14, 30);
  assert.equal(dateInputType("date"), "date");
  assert.equal(dateInputType("time"), "time");
  assert.equal(dateInputType("datetime"), "datetime-local");
  assert.equal(formatDateInput(base, "date"), "2026-11-04");
  assert.equal(formatDateInput(base, "time"), "14:30");
  assert.equal(formatDateInput(base, "datetime"), "2026-11-04T14:30");
  assert.equal(parseDateInput("2026-11-04", "date", base)?.getTime(), new Date(2026, 10, 4).getTime());
  assert.equal(parseDateInput("08:45", "time", base)?.getTime(), new Date(2026, 10, 4, 8, 45).getTime());
  assert.equal(parseDateInput("2026-12-25T09:15:30", "datetime", base)?.getTime(), new Date(2026, 11, 25, 9, 15, 30).getTime());
  assert.equal(parseDateInput("", "date", base), null);
  assert.equal(parseDateInput("2026-02-30", "date", base), null);
  assert.equal(parseDateInput("25:00", "time", base), null);
  assert.equal(parseDateInput("2026-02-30T10:00", "datetime", base), null);
});

test("clampDate and dateInputBounds use ordered bounds only", () => {
  const min = new Date(2026, 0, 10);
  const max = new Date(2026, 0, 20);
  assert.equal(clampDate(new Date(2026, 0, 1), min, max).getTime(), min.getTime());
  assert.equal(clampDate(new Date(2026, 0, 30), min, max).getTime(), max.getTime());
  const inverted = new Date(2026, 0, 15);
  assert.equal(clampDate(inverted, max, min).getTime(), inverted.getTime());
  assert.deepEqual(dateInputBounds("date", inverted, min, max), { min: "2026-01-10", max: "2026-01-20" });
  assert.deepEqual(dateInputBounds("date", inverted, max, min), {});
  // A time picker lands on base's day: only a bound on that day applies.
  assert.deepEqual(dateInputBounds("time", new Date(2026, 0, 10, 12), new Date(2026, 0, 10, 9), max), { min: "09:00" });
  assert.deepEqual(dateInputBounds("datetime", inverted), {});
});
