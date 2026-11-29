// Scoring for the person-and-agent evals (#824): pure functions over the
// finished .ipynb, the person's log (person.json: which steps ran, and
// when), and the agent's stream-json log, so tests can feed them by hand.
// No model judges anything.

import { agentOf, cellText } from "../lib/notebook.mjs";

export { agentOf, cellText };

/** `metadata.ganymede.request`, set when an agent answered the cell. */
export function requestOf(cell) {
  const r = cell.metadata?.ganymede?.request;
  return r && typeof r === "object" ? r : null;
}

/** Whether a request cell is marked done with an answer. */
export function isAnswered(cell) {
  const r = requestOf(cell);
  return Boolean(r && r.done && r.answer && r.id === cell.id);
}

export function byId(nb, id) {
  return nb.cells.find((c) => c.id === id);
}

/**
 * One run's score: the scenario's check on the notebook, and that the
 * person got to do every step (a step whose condition never held means
 * the interleaving the scenario tests didn't happen, so it fails).
 * `person` is person.py's log, or null; `log` is the agent's stream-json
 * log, or empty/null.
 */
export function score(scenario, nb, person, log = "") {
  const { pass, reasons } = scenario.check(nb, person, log);
  const out = [...reasons];
  const steps = person?.steps ?? [];
  if (!person) out.push("no log from the simulated person");
  else if (steps.length < scenario.person.length || steps.some((s) => s.status !== "done")) {
    const bad = steps.find((s) => s.status !== "done");
    out.push(
      bad
        ? `the person's step ${bad.step} ${bad.status === "timeout" ? `never saw ${JSON.stringify(bad.wait)}` : `failed: ${bad.error}`}`
        : `the person did ${steps.length} of ${scenario.person.length} steps`,
    );
  }
  return { pass: pass && out.length === 0, reasons: out };
}

/** Per-scenario counts over scored runs; runs with no score are left out. */
export function summarize(results) {
  const by = {};
  for (const r of results) {
    const s = (by[r.scenario] ??= { runs: 0, passed: 0, excluded: 0, failures: [] });
    if (!r.score) {
      s.excluded++;
      continue;
    }
    s.runs++;
    if (r.score.pass) s.passed++;
    else s.failures.push({ run: r.run, reasons: r.score.reasons });
  }
  return by;
}

/** report.md text for a set of results. */
export function reportMarkdown(results) {
  const by = summarize(results);
  const lines = ["# Person and agent eval", "", "| Scenario | Passed | Excluded |", "| --- | --- | --- |"];
  let runs = 0;
  let passed = 0;
  for (const [id, s] of Object.entries(by)) {
    lines.push(`| ${id} | ${s.passed}/${s.runs} | ${s.excluded} |`);
    runs += s.runs;
    passed += s.passed;
  }
  lines.push("", `Overall: ${passed}/${runs} scored runs passed.`, "");
  for (const r of results.filter((r) => !r.score)) lines.push(`- excluded ${r.run}: ${r.error}`);
  for (const [id, s] of Object.entries(by)) {
    for (const f of s.failures) {
      lines.push(`- failed ${f.run} (${id}): ${f.reasons.join("; ")}`);
    }
  }
  return lines.join("\n") + "\n";
}

/** The prefixes of the ganymede MCP tools' names, as the plugin or `claude mcp add` names them. */
const TOOL_PREFIXES = ["mcp__plugin_ganymede-journal_ganymede__", "mcp__ganymede__"];

/** Parsed JSON event objects from a `--output-format stream-json` log. */
function* streamEvents(log) {
  if (!log) return;
  for (const line of String(log).split(/\r?\n/)) {
    if (!line.startsWith("{")) continue;
    try {
      const ev = JSON.parse(line);
      if (ev && typeof ev === "object") yield ev;
    } catch {
      continue;
    }
  }
}

/** Plain text of a `tool_result` block's `content` (string, block array, or stringified array). */
function toolResultText(content) {
  if (typeof content === "string") {
    if (content.startsWith("[")) {
      try {
        const parsed = JSON.parse(content);
        if (
          Array.isArray(parsed) &&
          parsed.length > 0 &&
          parsed.every((x) => x && typeof x === "object" && typeof x.type === "string")
        ) {
          return toolResultText(parsed);
        }
      } catch {
        // Plain text that happens to start with `[`.
      }
    }
    return content;
  }
  if (Array.isArray(content)) {
    return content
      .map((x) => (typeof x === "string" ? x : x?.type === "text" && typeof x.text === "string" ? x.text : ""))
      .join("\n");
  }
  if (content && typeof content === "object" && content.type === "text" && typeof content.text === "string") {
    return content.text;
  }
  return "";
}

/**
 * How many ganymede MCP tools the agent called, read from a session's
 * `--output-format stream-json` log. 0 means the agent never reached the
 * server (or the log isn't stream-json), so what the notebook shows says
 * nothing about it: the run is left out rather than scored.
 */
export function ganymedeToolCalls(log) {
  let n = 0;
  for (const ev of streamEvents(log)) {
    if (ev.type !== "assistant" || !Array.isArray(ev.message?.content)) continue;
    for (const b of ev.message.content) {
      if (b?.type === "tool_use" && TOOL_PREFIXES.some((p) => String(b.name).startsWith(p))) n++;
    }
  }
  return n;
}

/**
 * Results of `notebook_requests` tool calls in a `--output-format stream-json`
 * log: `{ ok, ids }`, where `ok` is the count of non-error `tool_result`
 * replies with non-empty text matching an assistant `notebook_requests`
 * `tool_use` by `tool_use_id`, and `ids` are the deduplicated cell ids listed
 * in their unindented `@@request {...}` headers. Other tools' replies (such as
 * `notebook_read`) are ignored.
 */
export function notebookRequestsReplies(log) {
  const reqCalls = new Set();
  for (const ev of streamEvents(log)) {
    if (ev.type !== "assistant" || !Array.isArray(ev.message?.content)) continue;
    for (const b of ev.message.content) {
      if (
        b?.type === "tool_use" &&
        typeof b.id === "string" &&
        b.id &&
        TOOL_PREFIXES.some((p) => b.name === `${p}notebook_requests`)
      ) {
        reqCalls.add(b.id);
      }
    }
  }
  if (reqCalls.size === 0) return { ok: 0, ids: [] };
  let ok = 0;
  const ids = new Set();
  for (const ev of streamEvents(log)) {
    if (ev.type !== "user" || !Array.isArray(ev.message?.content)) continue;
    for (const b of ev.message.content) {
      if (
        b?.type !== "tool_result" ||
        b.is_error ||
        typeof b.tool_use_id !== "string" ||
        !reqCalls.has(b.tool_use_id)
      ) {
        continue;
      }
      const text = toolResultText(b.content);
      if (!text.trim()) continue;
      ok++;
      for (const line of text.split(/\r?\n/)) {
        if (!line.startsWith("@@request ")) continue;
        try {
          const h = JSON.parse(line.slice("@@request ".length));
          if (typeof h?.id === "string" && h.id) ids.add(h.id);
        } catch {
          continue;
        }
      }
    }
  }
  return { ok, ids: [...ids] };
}

/**
 * The cell ids listed as `@@request {...}` headers by any non-error
 * `notebook_requests` tool_result in a `--output-format stream-json` log.
 */
export function listedRequestIds(log) {
  return notebookRequestsReplies(log).ids;
}

/** Why a run can't be scored from its agent log, or null. */
export function noEvidence(log) {
  return ganymedeToolCalls(log) > 0 ? null : "the agent made no ganymede tool call (or its log isn't stream-json)";
}
