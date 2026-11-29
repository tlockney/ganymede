#!/usr/bin/env node
// A stdio MCP server named `github` with one tool, `issue_read`, which the
// review prompt names ("GitHub MCP `issue_read`") and a headless session
// doesn't have. It serves only the case's own issue (plus any declared
// CASE_EXTRA_ISSUES) and their comments (read over REST with `gh api`), so a
// review can read the issues it needs as it would in life and nothing else on
// GitHub. CASE_REPO and CASE_ISSUE say which main issue; CASE_EXTRA_ISSUES is
// an optional JSON array of `{repo, number}` entries. CASE_BEFORE (the case's
// head commit date) drops comments written after it, so a review doesn't read
// the discussion of its own fix. The issue body is read live: GitHub keeps no
// earlier version of it here.

import { execFileSync } from "node:child_process";
import readline from "node:readline";
import { fileURLToPath } from "node:url";
import path from "node:path";
import { caseIssues, REPO_RE } from "./cases.mjs";

export const TOOL = {
  name: "issue_read",
  description: "Get details of a GitHub issue: method get returns the issue, get_comments its comments.",
  inputSchema: {
    type: "object",
    properties: {
      method: { type: "string", enum: ["get", "get_comments"] },
      owner: { type: "string" },
      repo: { type: "string" },
      issue_number: { type: "number" },
    },
    required: ["method", "owner", "repo", "issue_number"],
  },
};

/** Parses and validates the JSON array in CASE_EXTRA_ISSUES. */
export function parseExtraIssues(raw) {
  if (!raw) return [];
  const list = JSON.parse(raw);
  if (!Array.isArray(list)) throw new Error("CASE_EXTRA_ISSUES must be a JSON array");
  return list.map((x, i) => {
    if (!x || typeof x !== "object" || Array.isArray(x)) throw new Error(`CASE_EXTRA_ISSUES[${i}] must be an object`);
    if (typeof x.repo !== "string" || !REPO_RE.test(x.repo)) throw new Error(`CASE_EXTRA_ISSUES[${i}].repo must be tlockney/<name>`);
    if (!Number.isInteger(x.number) || x.number <= 0) throw new Error(`CASE_EXTRA_ISSUES[${i}].number must be a positive integer`);
    return { repo: x.repo, number: x.number };
  });
}

/** Flatten the array of page arrays that `gh api --paginate --slurp` returns. */
export function flattenPages(body) {
  const pages = JSON.parse(body);
  if (!Array.isArray(pages) || !pages.every(Array.isArray)) {
    throw new Error("expected a JSON array of comment pages");
  }
  return JSON.stringify(pages.flat());
}

/** Read a REST path with `gh api`; `paginate` reads every page and flattens them into one JSON array. */
export function ghGet(p, { paginate = false } = {}, exec = execFileSync) {
  const args = paginate ? ["api", "--paginate", "--slurp", p] : ["api", p];
  const out = exec("gh", args, { encoding: "utf8", maxBuffer: 32 * 1024 * 1024 });
  return paginate ? flattenPages(out) : out;
}

/** The reply to one JSON-RPC request, or null for a notification. `fetch` reads a REST path. */
export function handle(req, { repo, issue, extraIssues = [], before = null, fetch = ghGet }) {
  const ok = (result) => ({ jsonrpc: "2.0", id: req.id, result });
  const err = (code, message) => ({ jsonrpc: "2.0", id: req.id, error: { code, message } });
  if (req.id === undefined) return null;
  if (req.method === "initialize") {
    return ok({ protocolVersion: req.params?.protocolVersion ?? "2024-11-05", capabilities: { tools: {} }, serverInfo: { name: "github", version: "1.0.0" } });
  }
  if (req.method === "tools/list") return ok({ tools: [TOOL] });
  if (req.method === "tools/call") {
    const a = req.params?.arguments ?? {};
    const text = (t, isError = false) => ok({ content: [{ type: "text", text: t }], isError });
    if (req.params?.name !== TOOL.name) return text(`unknown tool ${req.params?.name}`, true);
    const allowed = caseIssues({ repo, issue, extraIssues });
    const rawNum = a.issue_number;
    const num = (typeof rawNum === "number" || (typeof rawNum === "string" && rawNum.trim() !== "")) ? Number(rawNum) : NaN;
    const match = typeof a.owner === "string" && typeof a.repo === "string" && Number.isInteger(num)
      ? allowed.find((x) => x.repo === `${a.owner}/${a.repo}` && x.number === num)
      : null;
    if (!match) {
      const msg = allowed.length === 1
        ? `only ${allowed[0].repo}#${allowed[0].number} can be read in this session`
        : "only the issues for this case can be read in this session";
      return text(msg, true);
    }
    if (a.method !== "get" && a.method !== "get_comments") return text(`method ${a.method} is not available`, true);
    try {
      const comments = a.method === "get_comments";
      const body = fetch(`repos/${match.repo}/issues/${match.number}${comments ? "/comments" : ""}`, { paginate: comments });
      return text(comments && before ? beforeDate(body, before) : body);
    } catch (e) {
      return text(`could not read the issue: ${e.message}`, true);
    }
  }
  return err(-32601, `method not found: ${req.method}`);
}

/** Comments (a JSON array) written at or before `before` (an ISO date). */
export function beforeDate(body, before) {
  const t = Date.parse(before);
  return JSON.stringify(JSON.parse(body).filter((c) => Date.parse(c.created_at) <= t));
}

/** The `--mcp-config` JSON for a case; `before` is its head commit's date. */
export function mcpConfig(c, before = "") {
  const env = { CASE_REPO: c.repo, CASE_ISSUE: String(c.issue), CASE_BEFORE: before };
  const mainKey = `${c.repo}#${c.issue}`;
  const extra = caseIssues(c).filter((x) => `${x.repo}#${x.number}` !== mainKey);
  if (extra.length) env.CASE_EXTRA_ISSUES = JSON.stringify(extra);
  return JSON.stringify({ mcpServers: { github: { command: process.execPath, args: [fileURLToPath(import.meta.url)], env } } });
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const ctx = {
    repo: process.env.CASE_REPO,
    issue: Number(process.env.CASE_ISSUE),
    extraIssues: parseExtraIssues(process.env.CASE_EXTRA_ISSUES),
    before: process.env.CASE_BEFORE || null,
  };
  readline.createInterface({ input: process.stdin }).on("line", (line) => {
    let req;
    try { req = JSON.parse(line); } catch { return; }
    const res = handle(req, ctx);
    if (res) process.stdout.write(JSON.stringify(res) + "\n");
  });
}
