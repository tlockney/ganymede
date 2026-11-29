// node --test evals/review/*.test.mjs
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";
import { beforeDate, flattenPages, ghGet, handle, mcpConfig, parseExtraIssues } from "./issue-mcp.mjs";

const ctx = { repo: "tlockney/ganymede", issue: 816, fetch: (p) => `GOT ${p}` };
const call = (args, name = "issue_read") => handle({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { name, arguments: args } }, ctx);

test("the server lists issue_read and answers initialize", () => {
  assert.equal(handle({ id: 1, method: "initialize", params: { protocolVersion: "2025-03-26" } }, ctx).result.serverInfo.name, "github");
  assert.deepEqual(handle({ id: 2, method: "tools/list" }, ctx).result.tools.map((t) => t.name), ["issue_read"]);
  assert.equal(handle({ method: "notifications/initialized" }, ctx), null);
  assert.equal(handle({ id: 3, method: "nope" }, ctx).error.code, -32601);
});

test("it reads the case's issue and comments and nothing else", () => {
  const a = { owner: "tlockney", repo: "ganymede", issue_number: 816 };
  assert.equal(call({ ...a, method: "get" }).result.content[0].text, "GOT repos/tlockney/ganymede/issues/816");
  assert.equal(call({ ...a, method: "get_comments" }).result.content[0].text, "GOT repos/tlockney/ganymede/issues/816/comments");
  for (const bad of [{ ...a, issue_number: 817 }, { ...a, repo: "ganymede-ui" }, { ...a, owner: "x" }, { ...a, method: "get_labels" }]) {
    assert.equal(call({ method: "get", ...bad }).result.isError, true, JSON.stringify(bad));
  }
  assert.equal(call(a, "pull_request_read").result.isError, true);
  assert.match(mcpConfig({ repo: "tlockney/ganymede", issue: 816 }), /"CASE_ISSUE":"816"/);
});

test("comments written after the head commit are dropped; the issue itself is not filtered", () => {
  const comments = JSON.stringify([{ id: 1, created_at: "2026-11-10T00:00:00Z" }, { id: 2, created_at: "2026-11-12T00:00:00Z" }, { id: 3, created_at: "2026-11-11T12:00:00Z" }]);
  assert.deepEqual(JSON.parse(beforeDate(comments, "2026-11-11T12:00:00+00:00")).map((c) => c.id), [1, 3]);
  const dated = { ...ctx, before: "2026-11-11T00:00:00Z", fetch: (p) => (p.endsWith("/comments") ? comments : '{"body":"live"}') };
  const a = { owner: "tlockney", repo: "ganymede", issue_number: 816 };
  const r = (method) => handle({ id: 1, method: "tools/call", params: { name: "issue_read", arguments: { ...a, method } } }, dated).result.content[0].text;
  assert.deepEqual(JSON.parse(r("get_comments")).map((c) => c.id), [1]);
  assert.equal(r("get"), '{"body":"live"}');
  assert.match(mcpConfig({ repo: "tlockney/ganymede", issue: 816 }, "2026-11-11T00:00:00Z"), /CASE_BEFORE":"2026-11-11T00:00:00Z"/);
});

test("get_comments paginates with --paginate --slurp, flattens pages, and filters across pages", () => {
  const calls = [];
  const page1 = [
    { id: 1, created_at: "2026-11-10T00:00:00Z" },
    { id: 2, created_at: "2026-11-11T00:00:00Z" },
  ];
  const page2 = [
    { id: 3, created_at: "2026-11-11T12:00:00Z" },
    { id: 4, created_at: "2026-11-12T00:00:00Z" },
  ];
  const fakeExec = (cmd, args) => {
    calls.push({ cmd, args });
    if (args.includes("--paginate")) return JSON.stringify([page1, page2]);
    return '{"number":816,"body":"live"}';
  };
  const a = { owner: "tlockney", repo: "ganymede", issue_number: 816 };
  const fetch = (p, opts) => ghGet(p, opts, fakeExec);

  const unfiltered = handle(
    { id: 1, method: "tools/call", params: { name: "issue_read", arguments: { ...a, method: "get_comments" } } },
    { repo: "tlockney/ganymede", issue: 816, fetch },
  );
  assert.equal(unfiltered.result.isError, false);
  assert.deepEqual(JSON.parse(unfiltered.result.content[0].text).map((c) => c.id), [1, 2, 3, 4]);

  const filtered = handle(
    { id: 2, method: "tools/call", params: { name: "issue_read", arguments: { ...a, method: "get_comments" } } },
    { repo: "tlockney/ganymede", issue: 816, before: "2026-11-11T12:00:00Z", fetch },
  );
  assert.equal(filtered.result.isError, false);
  assert.deepEqual(JSON.parse(filtered.result.content[0].text).map((c) => c.id), [1, 2, 3]);

  const issue = handle(
    { id: 3, method: "tools/call", params: { name: "issue_read", arguments: { ...a, method: "get" } } },
    { repo: "tlockney/ganymede", issue: 816, before: "2026-11-11T12:00:00Z", fetch },
  );
  assert.equal(issue.result.isError, false);
  assert.equal(issue.result.content[0].text, '{"number":816,"body":"live"}');

  assert.deepEqual(calls, [
    { cmd: "gh", args: ["api", "--paginate", "--slurp", "repos/tlockney/ganymede/issues/816/comments"] },
    { cmd: "gh", args: ["api", "--paginate", "--slurp", "repos/tlockney/ganymede/issues/816/comments"] },
    { cmd: "gh", args: ["api", "repos/tlockney/ganymede/issues/816"] },
  ]);
});

test("flattenPages handles empty and single-page responses and rejects unslurped payloads", () => {
  assert.equal(flattenPages("[]"), "[]");
  assert.equal(flattenPages("[[]]"), "[]");
  assert.deepEqual(JSON.parse(flattenPages('[[{"id":1}]]')), [{ id: 1 }]);
  assert.throws(() => flattenPages('[{"id":1}]'), /comment pages/);
  assert.throws(() => flattenPages('{"id":1}'), /comment pages/);
  assert.throws(() => flattenPages('[{"id":1}][{"id":2}]'));

  const badFetch = (p, opts) => ghGet(p, opts, () => '[{"id":1}][{"id":2}]');
  const res = handle(
    { id: 1, method: "tools/call", params: { name: "issue_read", arguments: { owner: "tlockney", repo: "ganymede", issue_number: 816, method: "get_comments" } } },
    { repo: "tlockney/ganymede", issue: 816, fetch: badFetch },
  );
  assert.equal(res.result.isError, true);
  assert.match(res.result.content[0].text, /could not read the issue/);
});

test("extraIssues are readable with beforeDate filtering while unlisted issues stay denied without leaking the allowlist", () => {
  const commentsByPath = {
    "repos/tlockney/ganymede-ui/issues/666": '{"number":666,"body":"main"}',
    "repos/tlockney/ganymede-ui/issues/666/comments": JSON.stringify([
      { id: 10, created_at: "2026-11-17T22:10:45Z" },
    ]),
    "repos/tlockney/ganymede-ui/issues/399": '{"number":399,"body":"tracking"}',
    "repos/tlockney/ganymede-ui/issues/399/comments": JSON.stringify([
      { id: 1, created_at: "2026-11-09T11:52:55Z" },
      { id: 2, created_at: "2026-11-17T22:10:43Z" },
    ]),
  };
  const calls = [];
  const multiCtx = {
    repo: "tlockney/ganymede-ui",
    issue: 666,
    extraIssues: [{ repo: "tlockney/ganymede-ui", number: 399 }],
    before: "2026-11-17T21:52:50Z",
    fetch: (p, opts) => {
      calls.push({ p, paginate: Boolean(opts?.paginate) });
      return commentsByPath[p];
    },
  };
  const invoke = (args) => handle({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "issue_read", arguments: args } }, multiCtx);

  const mainIssue = invoke({ owner: "tlockney", repo: "ganymede-ui", issue_number: 666, method: "get" });
  assert.equal(mainIssue.result.isError, false);
  assert.equal(mainIssue.result.content[0].text, '{"number":666,"body":"main"}');

  const extraIssue = invoke({ owner: "tlockney", repo: "ganymede-ui", issue_number: 399, method: "get" });
  assert.equal(extraIssue.result.isError, false);
  assert.equal(extraIssue.result.content[0].text, '{"number":399,"body":"tracking"}');

  const extraComments = invoke({ owner: "tlockney", repo: "ganymede-ui", issue_number: 399, method: "get_comments" });
  assert.equal(extraComments.result.isError, false);
  assert.deepEqual(JSON.parse(extraComments.result.content[0].text).map((c) => c.id), [1]);

  const mainComments = invoke({ owner: "tlockney", repo: "ganymede-ui", issue_number: 666, method: "get_comments" });
  assert.equal(mainComments.result.isError, false);
  assert.deepEqual(JSON.parse(mainComments.result.content[0].text), []);

  assert.deepEqual(calls, [
    { p: "repos/tlockney/ganymede-ui/issues/666", paginate: false },
    { p: "repos/tlockney/ganymede-ui/issues/399", paginate: false },
    { p: "repos/tlockney/ganymede-ui/issues/399/comments", paginate: true },
    { p: "repos/tlockney/ganymede-ui/issues/666/comments", paginate: true },
  ]);

  for (const bad of [
    { owner: "tlockney", repo: "ganymede-ui", issue_number: 665, method: "get" },
    { owner: "tlockney", repo: "ganymede", issue_number: 399, method: "get" },
    { owner: "tlockney", repo: "ganymede-ui", issue_number: true, method: "get" },
    { owner: "tlockney", repo: "ganymede-ui", issue_number: "", method: "get" },
  ]) {
    const denied = invoke(bad);
    assert.equal(denied.result.isError, true, JSON.stringify(bad));
    assert.doesNotMatch(denied.result.content[0].text, /399/, "refusal must not reveal extraIssues");
  }

  // Non-number/non-string values that coerce to 1 via Number() must still be denied against issue #1.
  const oneCtx = { repo: "tlockney/ganymede", issue: 1, fetch: (p) => `GOT ${p}` };
  for (const coerced of [true, [1]]) {
    const denied = handle(
      { jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "issue_read", arguments: { owner: "tlockney", repo: "ganymede", issue_number: coerced, method: "get" } } },
      oneCtx,
    );
    assert.equal(denied.result.isError, true, JSON.stringify(coerced));
  }
});

test("mcpConfig emits CASE_EXTRA_ISSUES only when extraIssues are present, and parseExtraIssues validates strictly", () => {
  const plainCfg = JSON.parse(mcpConfig({ repo: "tlockney/ganymede", issue: 816 }, "2026-11-11T00:00:00Z"));
  assert.equal(plainCfg.mcpServers.github.env.CASE_EXTRA_ISSUES, undefined);

  const extraCfg = JSON.parse(mcpConfig({
    repo: "tlockney/ganymede-ui",
    issue: 666,
    extraIssues: [{ repo: "tlockney/ganymede-ui", number: 399 }],
  }, "2026-11-17T21:52:50Z"));
  assert.deepEqual(
    parseExtraIssues(extraCfg.mcpServers.github.env.CASE_EXTRA_ISSUES),
    [{ repo: "tlockney/ganymede-ui", number: 399 }],
  );

  assert.deepEqual(parseExtraIssues(undefined), []);
  assert.deepEqual(parseExtraIssues(""), []);
  for (const bad of [
    "not json",
    "{}",
    "[null]",
    '[{"repo":"other/repo","number":1}]',
    '[{"repo":"tlockney/ganymede-ui","number":0}]',
    '[{"repo":"tlockney/ganymede-ui","number":"399"}]',
  ]) {
    assert.throws(() => parseExtraIssues(bad), bad);
  }
});

test("stdio server rejects malformed CASE_EXTRA_ISSUES and enforces allowlist on unlisted issues", () => {
  const script = path.join(path.dirname(fileURLToPath(import.meta.url)), "issue-mcp.mjs");
  const badEnv = spawnSync(process.execPath, [script], {
    input: "",
    encoding: "utf8",
    env: { ...process.env, CASE_REPO: "tlockney/ganymede-ui", CASE_ISSUE: "666", CASE_EXTRA_ISSUES: "not-json" },
  });
  assert.notEqual(badEnv.status, 0);

  const reqs = [
    JSON.stringify({ jsonrpc: "2.0", id: 1, method: "initialize", params: {} }),
    JSON.stringify({ jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "issue_read", arguments: { owner: "tlockney", repo: "ganymede-ui", issue_number: 665, method: "get" } } }),
  ].join("\n") + "\n";
  const run = spawnSync(process.execPath, [script], {
    input: reqs,
    encoding: "utf8",
    env: {
      ...process.env,
      CASE_REPO: "tlockney/ganymede-ui",
      CASE_ISSUE: "666",
      CASE_EXTRA_ISSUES: JSON.stringify([{ repo: "tlockney/ganymede-ui", number: 399 }]),
      CASE_BEFORE: "2026-11-17T21:52:50Z",
    },
  });
  assert.equal(run.status, 0, run.stderr);
  const lines = run.stdout.trim().split("\n").map((l) => JSON.parse(l));
  assert.equal(lines.length, 2);
  assert.equal(lines[0].result.serverInfo.name, "github");
  assert.equal(lines[1].result.isError, true);
  assert.equal(lines[1].result.content[0].text, "only the issues for this case can be read in this session");
  assert.doesNotMatch(lines[1].result.content[0].text, /399/);
});
