// node --test evals/review/*.test.mjs
import assert from "node:assert/strict";
import test from "node:test";
import { beforeDate, flattenPages, ghGet, handle, mcpConfig } from "./issue-mcp.mjs";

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
