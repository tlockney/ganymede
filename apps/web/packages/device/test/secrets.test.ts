// device.secrets over a fake transport: what crosses the wire, and how
// replies are read.
import { test } from "node:test";
import assert from "node:assert/strict";
import { createDevice, DeviceError, type DeviceTransport } from "../src/mod.ts";

const METHODS = ["secrets.get", "secrets.set", "secrets.delete", "secrets.list", "secrets.authorizationStatus", "secrets.requestAuthorization"];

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

test("get, set, delete and list send the name and value and read the replies", async () => {
  const saved = new Map<string, string>();
  const { device, sent } = host({
    "secrets.get": ({ name }) => saved.get((name as string).toLowerCase()) ?? null,
    "secrets.set": ({ name, value }) => (saved.set((name as string).toLowerCase(), value as string), null),
    "secrets.delete": ({ name }) => saved.delete((name as string).toLowerCase()),
    "secrets.list": () => [...saved.keys()].sort(),
  });
  assert.equal(await device.secrets.get("GitHub"), null);
  assert.equal(await device.secrets.set("GitHub", "tok"), undefined);
  assert.equal(await device.secrets.get("github"), "tok");
  assert.deepEqual(await device.secrets.list(), ["github"]);
  assert.equal(await device.secrets.delete("GitHub"), true);
  assert.equal(await device.secrets.delete("github"), false);
  // Names keep their caller casing on the wire so the host can preserve the spelling for the keychain label.
  assert.deepEqual(sent[0], { method: "secrets.get", params: { name: "GitHub" } });
  assert.deepEqual(sent[1], { method: "secrets.set", params: { name: "GitHub", value: "tok" } });
  assert.deepEqual(sent[4], { method: "secrets.delete", params: { name: "GitHub" } });
});

test("valid names (1 to 64 ASCII letters, digits, '.', '_' or '-') and values up to 64 KiB reach the host", async () => {
  const { device, sent } = host({});
  const validNames = ["a", "Z", "0", ".", "_", "-", "x".repeat(64), "GitHub_API-v2.0", "a.b_c-9"];
  for (const name of validNames) {
    await assert.rejects(device.secrets.get(name), isCode("unavailable"), `get(${JSON.stringify(name)}) reaches the host`);
    await assert.rejects(device.secrets.set(name, "v"), isCode("unavailable"), `set(${JSON.stringify(name)}) reaches the host`);
    await assert.rejects(device.secrets.delete(name), isCode("unavailable"), `delete(${JSON.stringify(name)}) reaches the host`);
  }
  await assert.rejects(device.secrets.set("a", ""), isCode("unavailable"), "empty string value reaches the host");
  await assert.rejects(device.secrets.set("a", "x".repeat(64 * 1024)), isCode("unavailable"), "exactly 64 KiB ASCII reaches the host");
  await assert.rejects(device.secrets.set("a", "é".repeat(32 * 1024)), isCode("unavailable"), "exactly 64 KiB UTF-8 reaches the host");
  assert.equal(sent.length, validNames.length * 3 + 3);
});

test("bad names and values fail before asking the host", async () => {
  const { device, sent } = host({});
  const badNames: unknown[] = [
    "",
    "x".repeat(65),
    "x".repeat(129),
    "a b",
    " github",
    "github ",
    "a\tb",
    "a\nb",
    "a\n",
    "\na",
    "a\rb",
    "a\0b",
    "a\x1fb",
    "a\x7fb",
    "😀",
    "key🔑",
    "АPI_KEY", // U+0410 Cyrillic А lookalike
    "gіthub", // U+0456 Cyrillic і lookalike
    "café",
    "a/b",
    "a\\b",
    "a:b",
    "a@b",
    "a$b",
    "a*b",
    "a\uD800", // lone high surrogate
    "\uDC00a", // lone low surrogate
    1,
    null,
    undefined,
    {},
  ];
  for (const name of badNames) {
    const asName = name as string;
    await assert.rejects(device.secrets.get(asName), isCode("failed"), `get(${JSON.stringify(name)}) fails`);
    await assert.rejects(device.secrets.set(asName, "v"), isCode("failed"), `set(${JSON.stringify(name)}) fails`);
    await assert.rejects(device.secrets.delete(asName), isCode("failed"), `delete(${JSON.stringify(name)}) fails`);
  }
  await assert.rejects(device.secrets.set("a", 1 as unknown as string), isCode("failed"));
  await assert.rejects(device.secrets.set("a", null as unknown as string), isCode("failed"));
  await assert.rejects(device.secrets.set("a", undefined as unknown as string), isCode("failed"));
  await assert.rejects(device.secrets.set("a", "x".repeat(64 * 1024 + 1)), isCode("failed"), "over 64 KiB ASCII");
  await assert.rejects(device.secrets.set("a", "é".repeat(32 * 1024 + 1)), isCode("failed"), "64 KiB counts UTF-8 bytes");
  assert.equal(sent.length, 0);
});

test("host errors propagate across get, set, delete and list", async () => {
  await assert.rejects(
    host({
      "secrets.get": () => {
        throw new DeviceError("denied", "read denied");
      },
    }).device.secrets.get("github"),
    isCode("denied"),
  );
  await assert.rejects(
    host({
      "secrets.set": () => {
        throw new DeviceError("failed", 'no secret named "github": add it in Settings › Device');
      },
    }).device.secrets.set("github", "tok"),
    isCode("failed"),
  );
  await assert.rejects(
    host({
      "secrets.set": () => {
        throw new DeviceError("denied", "change denied");
      },
    }).device.secrets.set("github", "tok"),
    isCode("denied"),
  );
  await assert.rejects(
    host({
      "secrets.delete": () => {
        throw new DeviceError("denied", "delete denied");
      },
    }).device.secrets.delete("github"),
    isCode("denied"),
  );
  await assert.rejects(
    host({
      "secrets.list": () => {
        throw new DeviceError("denied", "secrets denied");
      },
    }).device.secrets.list(),
    isCode("denied"),
  );
  await assert.rejects(
    host({
      "secrets.list": () => {
        throw new DeviceError("unavailable", "keychain locked before first unlock");
      },
    }).device.secrets.list(),
    isCode("unavailable"),
  );
  // A host that omits secrets.* from hello rejects unavailable without sending.
  const sent: string[] = [];
  const unavailable = createDevice(
    {
      async call(method) {
        sent.push(method);
        return null;
      },
    },
    { platform: "macos", appVersion: "", capabilities: [] },
  );
  await assert.rejects(unavailable.secrets.get("github"), isCode("unavailable"));
  await assert.rejects(unavailable.secrets.set("github", "tok"), isCode("unavailable"));
  await assert.rejects(unavailable.secrets.delete("github"), isCode("unavailable"));
  await assert.rejects(unavailable.secrets.list(), isCode("unavailable"));
  assert.equal(sent.length, 0);
});

test("malformed replies fail", async () => {
  await assert.rejects(host({ "secrets.get": () => 3 }).device.secrets.get("a"), isCode("failed"));
  await assert.rejects(host({ "secrets.delete": () => null }).device.secrets.delete("a"), isCode("failed"));
  await assert.rejects(host({ "secrets.list": () => ["a", 1] }).device.secrets.list(), isCode("failed"));
  await assert.rejects(host({ "secrets.list": () => "a" }).device.secrets.list(), isCode("failed"));
});

test("the permission trio asks the host", async () => {
  const { device } = host({ "secrets.authorizationStatus": () => "notDetermined", "secrets.requestAuthorization": () => "authorized" });
  assert.equal(await device.secrets.authorizationStatus(), "notDetermined");
  assert.equal(await device.secrets.isAuthorized(), false);
  assert.equal(await device.secrets.requestAuthorization(), "authorized");
});
