// device.calendar over a fake transport: what crosses the wire, and how
// replies are read.
import { test } from "node:test";
import assert from "node:assert/strict";
import { createDevice, DeviceError, type DeviceTransport, SUPPORT } from "../src/mod.ts";
import { REMOTE_METHODS } from "../src/comm.ts";

const METHODS = [
  "calendar.authorizationStatus",
  "calendar.requestAuthorization",
  "calendar.calendars",
  "calendar.events",
  "calendar.add",
  "calendar.update",
  "calendar.delete",
];

function host(answers: Record<string, (params: Record<string, unknown>) => unknown>) {
  const sent: { method: string; params: Record<string, unknown> }[] = [];
  const transport: DeviceTransport = {
    async call(method, params) {
      sent.push({ method, params });
      const answer = answers[method];
      if (!answer) throw new DeviceError("unavailable", `no ${method}`);
      return answer(params);
    },
  };
  return { device: createDevice(transport, { platform: "macos", appVersion: "", capabilities: METHODS }), sent };
}

const isCode = (code: string) => (err: unknown) => err instanceof DeviceError && err.code === code;
const STANDUP = {
  id: "e1",
  title: "Standup",
  start: "2026-12-01T17:00:00.000Z",
  end: "2026-12-01T17:30:00.000Z",
  allDay: false,
  calendar: "work",
  location: "Room 4",
  notes: "Daily check-in",
  url: "https://example.com/standup",
};

test("authorization trio uses the calendar namespace", async () => {
  let status = "notDetermined";
  const { device, sent } = host({
    "calendar.authorizationStatus": () => status,
    "calendar.requestAuthorization": () => (status = "authorized"),
  });
  assert.equal(await device.calendar.authorizationStatus(), "notDetermined");
  assert.equal(await device.calendar.isAuthorized(), false);
  assert.equal(await device.calendar.requestAuthorization(), "authorized");
  assert.equal(await device.calendar.isAuthorized(), true);
  assert.deepEqual(
    sent.map((m) => m.method),
    ["calendar.authorizationStatus", "calendar.authorizationStatus", "calendar.requestAuthorization", "calendar.authorizationStatus"],
  );
});

test("calendars reads event calendars, keeping known fields of the right types", async () => {
  const { device } = host({
    "calendar.calendars": () => [
      { id: "work", title: "Work", color: "#1E88E5", readOnly: false, source: "iCloud", isDefault: true, extra: 1 },
      { id: "hols", title: "Holidays", color: "", readOnly: true, source: 3 },
    ],
  });
  assert.deepEqual(await device.calendar.calendars(), [
    { id: "work", title: "Work", color: "#1E88E5", readOnly: false, source: "iCloud", isDefault: true },
    { id: "hols", title: "Holidays", readOnly: true, isDefault: false },
  ]);
});

test("events sends ISO range, Date range, calendar filter and limit, and tidies replies", async () => {
  const { device, sent } = host({
    "calendar.events": () => [{ ...STANDUP, extra: "drop", notes: 42, location: "" }],
  });
  const start = new Date(Date.UTC(2026, 11, 1, 0, 0));
  const end = new Date(Date.UTC(2026, 11, 2, 0, 0));
  assert.deepEqual(await device.calendar.events({ start, end, calendar: "work", limit: 50 }), [
    {
      id: "e1",
      title: "Standup",
      start: "2026-12-01T17:00:00.000Z",
      end: "2026-12-01T17:30:00.000Z",
      allDay: false,
      calendar: "work",
      url: "https://example.com/standup",
    },
  ]);
  // Equal start and end is allowed (point-in-time range)
  await device.calendar.events({ start: "2026-12-01T09:00:00-08:00", end: "2026-12-01T09:00:00-08:00" });
  // Lowercase t/z RFC 3339 date-times normalize to uppercase T/Z, and years 0001–0099 work.
  await device.calendar.events({ start: "2026-12-01t09:00:00z", end: "2026-12-01t10:00:00.500z" });
  await device.calendar.events({ start: "0050-01-01T00:00:00Z", end: "0050-01-02T00:00:00Z" });
  await device.calendar.events({ start: "0004-02-29T00:00:00Z", end: "0004-03-01T00:00:00Z" });
  assert.deepEqual(
    sent.map((m) => m.params),
    [
      { start: "2026-12-01T00:00:00.000Z", end: "2026-12-02T00:00:00.000Z", calendar: "work", limit: 50 },
      { start: "2026-12-01T09:00:00-08:00", end: "2026-12-01T09:00:00-08:00" },
      { start: "2026-12-01T09:00:00Z", end: "2026-12-01T10:00:00.500Z" },
      { start: "0050-01-01T00:00:00Z", end: "0050-01-02T00:00:00Z" },
      { start: "0004-02-29T00:00:00Z", end: "0004-03-01T00:00:00Z" },
    ],
  );
});

test("add sends the event (Date values as ISO 8601, URLs canonicalized) and returns the saved event", async () => {
  const { device, sent } = host({ "calendar.add": () => STANDUP });
  const created = await device.calendar.add({
    title: "Standup",
    start: new Date(Date.UTC(2026, 11, 1, 17, 0)),
    end: new Date(Date.UTC(2026, 11, 1, 17, 30)),
    allDay: false,
    calendar: "work",
    location: "Room 4",
    notes: "Daily check-in",
    url: "https://example.com/standup",
  });
  assert.deepEqual(created, STANDUP);
  // Non-ASCII IRI and bracketed paths normalize cleanly via WHATWG URL href.
  await device.calendar.add({
    title: "Montréal",
    start: "2026-12-01t09:00:00z",
    end: "2026-12-01t10:00:00z",
    url: "https://en.wikipedia.org/wiki/Montréal",
  });
  await device.calendar.add({
    title: "Brackets",
    start: "2026-12-01T09:00:00Z",
    end: "2026-12-01T10:00:00Z",
    url: "https://example.com/a[1]",
  });
  assert.deepEqual(sent[0]!.params, {
    event: {
      title: "Standup",
      start: "2026-12-01T17:00:00.000Z",
      end: "2026-12-01T17:30:00.000Z",
      allDay: false,
      calendar: "work",
      location: "Room 4",
      notes: "Daily check-in",
      url: "https://example.com/standup",
    },
  });
  assert.deepEqual(sent[1]!.params, {
    event: {
      title: "Montréal",
      start: "2026-12-01T09:00:00Z",
      end: "2026-12-01T10:00:00Z",
      url: "https://en.wikipedia.org/wiki/Montr%C3%A9al",
    },
  });
  assert.deepEqual(sent[2]!.params, {
    event: {
      title: "Brackets",
      start: "2026-12-01T09:00:00Z",
      end: "2026-12-01T10:00:00Z",
      url: "https://example.com/a[1]",
    },
  });
});

test("update sends only specified fields, preserving nulls to clear optional fields", async () => {
  const updatedReply = { ...STANDUP, title: "Weekly sync" };
  delete (updatedReply as Partial<typeof STANDUP>).location;
  delete (updatedReply as Partial<typeof STANDUP>).url;
  const { device, sent } = host({ "calendar.update": () => updatedReply });
  const result = await device.calendar.update("e1", {
    title: "Weekly sync",
    start: new Date(Date.UTC(2026, 11, 1, 18, 0)),
    end: "2026-12-01t18:30:00z",
    location: null,
    notes: null,
    url: null,
  });
  assert.deepEqual(result, updatedReply);
  await device.calendar.update("e1", { url: "https://en.wikipedia.org/wiki/Montréal" });
  assert.deepEqual(sent[0]!.params, {
    id: "e1",
    patch: {
      title: "Weekly sync",
      start: "2026-12-01T18:00:00.000Z",
      end: "2026-12-01T18:30:00Z",
      location: null,
      notes: null,
      url: null,
    },
  });
  assert.deepEqual(sent[1]!.params, {
    id: "e1",
    patch: { url: "https://en.wikipedia.org/wiki/Montr%C3%A9al" },
  });
});

test("delete sends the id and answers whether there was an event", async () => {
  const { device, sent } = host({ "calendar.delete": ({ id }) => id === "e1" });
  assert.equal(await device.calendar.delete("e1"), true);
  assert.equal(await device.calendar.delete("missing"), false);
  assert.deepEqual(
    sent.map((m) => m.params),
    [{ id: "e1" }, { id: "missing" }],
  );
});

test("bad arguments fail before asking the host", async () => {
  const { device, sent } = host({});
  const validStart = "2026-12-01T09:00:00Z";
  const validEnd = "2026-12-01T10:00:00Z";
  // events()
  await assert.rejects(device.calendar.events(null as unknown as { start: string; end: string }), isCode("failed"));
  await assert.rejects(device.calendar.events({ start: "tomorrow", end: validEnd }), isCode("failed"));
  await assert.rejects(device.calendar.events({ start: "2026-12-01", end: validEnd }), isCode("failed"));
  await assert.rejects(device.calendar.events({ start: "2026-02-30T00:00:00Z", end: "2026-03-05T00:00:00Z" }), isCode("failed"));
  await assert.rejects(device.calendar.events({ start: validStart, end: "2026-02-30T00:00:00Z" }), isCode("failed"));
  await assert.rejects(device.calendar.events({ start: "0000-01-01T00:00:00Z", end: validEnd }), isCode("failed"));
  await assert.rejects(device.calendar.events({ start: "0050-02-29T00:00:00Z", end: validEnd }), isCode("failed"));
  await assert.rejects(device.calendar.events({ start: "2026-12-01T24:00:00Z", end: "2026-12-02T00:00:00Z" }), isCode("failed"));
  await assert.rejects(device.calendar.events({ start: "2026-12-01T09:60:00Z", end: "2026-12-02T00:00:00Z" }), isCode("failed"));
  await assert.rejects(device.calendar.events({ start: "2026-12-01T09:00:60Z", end: "2026-12-02T00:00:00Z" }), isCode("failed"));
  await assert.rejects(device.calendar.events({ start: "2026-12-01T09:00:00+25:00", end: "2026-12-02T00:00:00Z" }), isCode("failed"));
  await assert.rejects(device.calendar.events({ start: "2026-12-01T09:00:00+00:60", end: "2026-12-02T00:00:00Z" }), isCode("failed"));
  await assert.rejects(device.calendar.events({ start: "2026-12-01T09:00:00+0800", end: "2026-12-02T00:00:00Z" }), isCode("failed"));
  await assert.rejects(device.calendar.events({ start: "2026-12-01T09:00:00.Z", end: "2026-12-02T00:00:00Z" }), isCode("failed"));
  await assert.rejects(device.calendar.events({ start: "2026-12-01T09:00:00Z extra", end: "2026-12-02T00:00:00Z" }), isCode("failed"));
  await assert.rejects(device.calendar.events({ start: new Date("x"), end: validEnd }), isCode("failed"));
  await assert.rejects(device.calendar.events({ start: new Date(1e15), end: new Date(1e15 + 1000) }), isCode("failed"));
  await assert.rejects(device.calendar.events({ start: new Date(-62167219200001), end: validEnd }), isCode("failed"));
  await assert.rejects(device.calendar.events({ start: new Date("0000-01-01T00:00:00Z"), end: validEnd }), isCode("failed"));
  await assert.rejects(device.calendar.events({ start: validEnd, end: validStart }), isCode("failed"));
  await assert.rejects(device.calendar.events({ start: validStart, end: validEnd, calendar: "" }), isCode("failed"));
  await assert.rejects(device.calendar.events({ start: validStart, end: validEnd, limit: 0 }), isCode("failed"));
  await assert.rejects(device.calendar.events({ start: validStart, end: validEnd, limit: 1.5 }), isCode("failed"));
  await assert.rejects(device.calendar.events({ start: validStart, end: validEnd, limit: 1001 }), isCode("failed"));
  // add()
  await assert.rejects(device.calendar.add(null as unknown as { title: string; start: string; end: string }), isCode("failed"));
  await assert.rejects(device.calendar.add({ title: "  ", start: validStart, end: validEnd }), isCode("failed"));
  await assert.rejects(device.calendar.add({ title: "a", start: validEnd, end: validStart }), isCode("failed"));
  await assert.rejects(device.calendar.add({ title: "a", start: validStart, end: "2026-02-30T00:00:00Z" }), isCode("failed"));
  await assert.rejects(device.calendar.add({ title: "a", start: validStart, end: validEnd, allDay: "yes" as unknown as boolean }), isCode("failed"));
  await assert.rejects(device.calendar.add({ title: "a", start: validStart, end: validEnd, allDay: 1 as unknown as boolean }), isCode("failed"));
  await assert.rejects(device.calendar.add({ title: "a", start: validStart, end: validEnd, calendar: "" }), isCode("failed"));
  await assert.rejects(device.calendar.add({ title: "a", start: validStart, end: validEnd, location: 42 as unknown as string }), isCode("failed"));
  await assert.rejects(device.calendar.add({ title: "a", start: validStart, end: validEnd, notes: true as unknown as string }), isCode("failed"));
  await assert.rejects(device.calendar.add({ title: "a", start: validStart, end: validEnd, url: "" }), isCode("failed"));
  await assert.rejects(device.calendar.add({ title: "a", start: validStart, end: validEnd, url: "https://" }), isCode("failed"));
  await assert.rejects(device.calendar.add({ title: "a", start: validStart, end: validEnd, url: "http:///path" }), isCode("failed"));
  await assert.rejects(device.calendar.add({ title: "a", start: validStart, end: validEnd, url: "https:///path" }), isCode("failed"));
  await assert.rejects(device.calendar.add({ title: "a", start: validStart, end: validEnd, url: "https:foo" }), isCode("failed"));
  await assert.rejects(device.calendar.add({ title: "a", start: validStart, end: validEnd, url: "javascript:alert(1)" }), isCode("failed"));
  await assert.rejects(device.calendar.add({ title: "a", start: validStart, end: validEnd, url: "file:///etc/passwd" }), isCode("failed"));
  await assert.rejects(device.calendar.add({ title: "a", start: validStart, end: validEnd, url: "https://example.com/a b" }), isCode("failed"));
  await assert.rejects(device.calendar.add({ title: "a", start: validStart, end: validEnd, url: "https://example.com/a\x07b" }), isCode("failed"));
  // update()
  await assert.rejects(device.calendar.update("", { title: "a" }), isCode("failed"));
  await assert.rejects(device.calendar.update("e1", null as unknown as { title: string }), isCode("failed"));
  await assert.rejects(device.calendar.update("e1", { title: " " }), isCode("failed"));
  await assert.rejects(device.calendar.update("e1", { title: null as unknown as string }), isCode("failed"));
  await assert.rejects(device.calendar.update("e1", { end: "2026-02-30T00:00:00Z" }), isCode("failed"));
  await assert.rejects(device.calendar.update("e1", { start: validEnd, end: validStart }), isCode("failed"));
  await assert.rejects(device.calendar.update("e1", { allDay: "yes" as unknown as boolean }), isCode("failed"));
  await assert.rejects(device.calendar.update("e1", { allDay: 1 as unknown as boolean }), isCode("failed"));
  await assert.rejects(device.calendar.update("e1", { location: 42 as unknown as string }), isCode("failed"));
  await assert.rejects(device.calendar.update("e1", { notes: false as unknown as string }), isCode("failed"));
  await assert.rejects(device.calendar.update("e1", { url: "ftp://example.com" }), isCode("failed"));
  await assert.rejects(device.calendar.update("e1", { url: "https:///path" }), isCode("failed"));
  await assert.rejects(device.calendar.update("e1", { url: "" }), isCode("failed"));
  await assert.rejects(device.calendar.update("e1", { calendar: "" }), isCode("failed"));
  // delete()
  await assert.rejects(device.calendar.delete(""), isCode("failed"));
  await assert.rejects(device.calendar.delete(1 as unknown as string), isCode("failed"));
  assert.equal(sent.length, 0);
});

test("malformed replies fail", async () => {
  await assert.rejects(host({ "calendar.calendars": () => null }).device.calendar.calendars(), isCode("failed"));
  await assert.rejects(host({ "calendar.calendars": () => ({}) }).device.calendar.calendars(), isCode("failed"));
  await assert.rejects(host({ "calendar.calendars": () => [{ id: "w", title: "Work" }] }).device.calendar.calendars(), isCode("failed"));
  await assert.rejects(
    host({ "calendar.events": () => null }).device.calendar.events({
      start: "2026-12-01T00:00:00Z",
      end: "2026-12-02T00:00:00Z",
    }),
    isCode("failed"),
  );
  await assert.rejects(
    host({ "calendar.events": () => ({}) }).device.calendar.events({
      start: "2026-12-01T00:00:00Z",
      end: "2026-12-02T00:00:00Z",
    }),
    isCode("failed"),
  );
  await assert.rejects(
    host({ "calendar.events": () => [{ id: "e1", title: "a", start: "2026-12-01T00:00:00Z" }] }).device.calendar.events({
      start: "2026-12-01T00:00:00Z",
      end: "2026-12-02T00:00:00Z",
    }),
    isCode("failed"),
  );
  await assert.rejects(
    host({ "calendar.add": () => "e1" }).device.calendar.add({ title: "a", start: "2026-12-01T09:00:00Z", end: "2026-12-01T10:00:00Z" }),
    isCode("failed"),
  );
  await assert.rejects(host({ "calendar.update": () => null }).device.calendar.update("e1", { title: "b" }), isCode("failed"));
  await assert.rejects(host({ "calendar.delete": () => "yes" }).device.calendar.delete("e1"), isCode("failed"));
});

test("calendar methods are on-device only and never in REMOTE_METHODS", () => {
  for (const method of ["calendar.calendars", "calendar.events", "calendar.add", "calendar.update", "calendar.delete"] as const) {
    assert.equal(SUPPORT[method].onDevice, "yes");
    assert.equal(SUPPORT[method].remote, "no");
    assert.equal(SUPPORT[method].browser, "no");
    assert.equal(SUPPORT[method].permission, "calendar");
    assert.equal(REMOTE_METHODS.has(method), false);
  }
});
