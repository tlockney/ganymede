// The browser fallback (src/browser.ts) against stand-ins for the web APIs
// it uses, and through answerDevice's subset filter.
import { test } from "node:test";
import assert from "node:assert/strict";
import { encodeBase64 } from "../src/binary.ts";
import {
  type BrowserEnv,
  browserCapabilities,
  browserForward,
  type Click,
  type ClickRequest,
  type DialogHandler,
  type DialogRequest,
  type DialogResult,
} from "../src/browser.ts";
import { REMOTE_METHODS } from "../src/comm.ts";
import { createDevice } from "../src/device.ts";
import { SUPPORT } from "../src/support.ts";

const PNG = new Uint8Array([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 1, 2, 3]);
const b64 = (bytes: Uint8Array) => ({ base64: encodeBase64(bytes) });

/** A fake input or link element: records what was set, and what clicking it did. */
class FakeElement {
  type = "";
  accept = "";
  multiple = false;
  href = "";
  download = "";
  style: Record<string, string> = {};
  files: File[] | null = null;
  removed = false;
  listeners = new Map<string, () => void>();
  onClick: (el: FakeElement) => void = () => {};
  addEventListener(type: string, fn: () => void) {
    this.listeners.set(type, fn);
  }
  click() {
    this.onClick(this);
  }
  remove() {
    this.removed = true;
  }
  fire(type: string) {
    this.listeners.get(type)?.();
  }
}

/** A browser with every API this uses, recording what each was given. */
function fakeBrowser() {
  let urls = 0;
  const log = {
    clipboardText: "",
    clipboardItems: [] as unknown[],
    opened: [] as unknown[][],
    shared: [] as unknown[],
    elements: [] as FakeElement[],
    played: 0,
    sounds: [] as { src: string; playing: boolean }[],
    revoked: [] as string[],
  };
  const state = { autoplay: true, gate: null as Promise<void> | null, canShareFiles: true, shareAbort: false, pick: (el: FakeElement) => el.fire("cancel") };
  const env: BrowserEnv = {
    navigator: {
      language: "en-GB",
      clipboard: {
        readText: async () => log.clipboardText,
        writeText: async (text) => void (log.clipboardText = text),
        read: async () => [{ types: ["text/plain", "image/png"], getType: async () => new Blob([PNG as BlobPart], { type: "image/png" }) }],
        write: async (items) => void log.clipboardItems.push(...items),
      },
      share: async (data) => {
        if (state.shareAbort) throw Object.assign(new Error("dismissed"), { name: "AbortError" });
        log.shared.push(data);
      },
      canShare: () => state.canShareFiles,
    },
    document: {
      createElement: ((tag: string) => {
        const el = new FakeElement();
        el.onClick = tag === "input" ? state.pick : () => {};
        log.elements.push(el);
        return el;
      }) as unknown as Document["createElement"],
      body: { append: () => {} } as unknown as HTMLElement,
    },
    screen: { width: 1440, height: 900 },
    devicePixelRatio: 2,
    matchMedia: () => ({ matches: true }),
    open: (...args) => void log.opened.push(args),
    Audio: class {
      volume = 1;
      record: { src: string; playing: boolean };
      constructor(src = "") {
        this.record = { src, playing: false };
        log.sounds.push(this.record);
      }
      async play() {
        if (state.gate) await state.gate;
        if (!state.autoplay) throw Object.assign(new Error("no gesture"), { name: "NotAllowedError" });
        log.played++;
        this.record.playing = true;
      }
      pause() {
        this.record.playing = false;
      }
      addEventListener() {}
    },
    ClipboardItem: class {
      items: Record<string, Blob>;
      constructor(items: Record<string, Blob>) {
        this.items = items;
      }
    },
    URL: {
      createObjectURL: () => `blob:${++urls}`,
      revokeObjectURL: (url: string) => void log.revoked.push(url),
    },
  };
  return { env, log, state };
}

/** A page that clicks every prompt at once, recording each. */
function clicker() {
  const asked: ClickRequest[] = [];
  const click: Click = (request, run) => {
    asked.push(request);
    return run();
  };
  return { asked, click };
}

test("hello lists what the browser has, in the remote subset", async () => {
  const { env } = fakeBrowser();
  const forward = browserForward({ env, click: clicker().click });
  const hello = (await forward({ owner: 1, method: "hello", params: {} })) as { result: { platform: string; capabilities: string[] } };
  assert.equal(hello.result.platform, "browser");
  assert.deepEqual(hello.result.capabilities, [
    "info",
    "clipboard.readText",
    "clipboard.writeText",
    "clipboard.readImage",
    "clipboard.writeImage",
    "openURL",
    "share",
    "files.pick",
    "photos.pick",
    "files.export",
    "sound.play",
  ]);
  assert.ok(hello.result.capabilities.every((m) => REMOTE_METHODS.has(m)));
  // Without a way to ask for a click, only what needs none.
  assert.deepEqual(browserCapabilities(env, false), ["info"]);
  // A browser without the async clipboard or Web Share.
  assert.deepEqual(browserCapabilities({ ...env, navigator: { language: "en" } }), ["info", "openURL", "files.pick", "photos.pick", "files.export", "sound.play"]);
});

test("a method the browser lacks fails unavailable", async () => {
  const { env } = fakeBrowser();
  const forward = browserForward({ env });
  const reply = (await forward({ id: 1, owner: 1, method: "clipboard.readText", params: {} })) as { error: { code: string } };
  assert.equal(reply.error.code, "unavailable");
});

test("info reads the screen, appearance and locale", async () => {
  const { env } = fakeBrowser();
  const reply = await browserForward({ env })({ id: 1, owner: 1, method: "info", params: {} });
  assert.deepEqual(reply, { result: { screen: { width: 1440, height: 900, scale: 2 }, darkMode: true, locale: "en-GB" } });
});

test("the clipboard goes through a click", async () => {
  const { env, log } = fakeBrowser();
  const { asked, click } = clicker();
  const forward = browserForward({ env, click });
  assert.deepEqual(await forward({ id: 1, owner: 1, method: "clipboard.writeText", params: { text: "hi" } }), { result: null });
  assert.equal(log.clipboardText, "hi");
  assert.deepEqual(await forward({ id: 2, owner: 1, method: "clipboard.readText", params: {} }), { result: "hi" });
  log.clipboardText = "";
  assert.deepEqual(await forward({ id: 3, owner: 1, method: "clipboard.readText", params: {} }), { result: null }, "an empty clipboard is null");
  assert.deepEqual(await forward({ id: 4, owner: 1, method: "clipboard.readImage", params: {} }), { result: b64(PNG) });
  assert.deepEqual(
    asked.map((r) => [r.method, r.label]),
    [
      ["clipboard.writeText", "Copy to clipboard"],
      ["clipboard.readText", "Paste from clipboard"],
      ["clipboard.readText", "Paste from clipboard"],
      ["clipboard.readImage", "Paste image from clipboard"],
    ],
  );
  assert.equal(asked[0].detail, "hi", "the prompt can preview what it copies");
  assert.equal(asked[1].detail, undefined, "nothing to preview for a read");
});

test("writeImage takes PNG only", async () => {
  const { env, log } = fakeBrowser();
  const forward = browserForward({ env, click: clicker().click });
  const jpeg = (await forward({ id: 1, owner: 1, method: "clipboard.writeImage", params: { image: b64(new Uint8Array([0xff, 0xd8, 0xff])) } })) as {
    error: { code: string };
  };
  assert.equal(jpeg.error.code, "failed");
  assert.deepEqual(await forward({ id: 2, owner: 1, method: "clipboard.writeImage", params: { image: b64(PNG) } }), { result: null });
  assert.equal(log.clipboardItems.length, 1);
});

test("a dismissed prompt fails cancelled; a refusal after the click fails denied", async () => {
  const { env } = fakeBrowser();
  const forward = browserForward({ env, click: () => Promise.reject(new Error("closed")) });
  const dismissed = (await forward({ id: 1, owner: 1, method: "clipboard.readText", params: {} })) as { error: { code: string } };
  assert.equal(dismissed.error.code, "cancelled");

  env.navigator!.clipboard!.readText = () => Promise.reject(Object.assign(new Error("no"), { name: "NotAllowedError" }));
  const refused = (await browserForward({ env, click: clicker().click })({ id: 2, owner: 1, method: "clipboard.readText", params: {} })) as {
    error: { code: string };
  };
  assert.equal(refused.error.code, "denied");
});

test("a cancel takes the prompt down and answers cancelled", async () => {
  const { env } = fakeBrowser();
  let seen: ClickRequest | undefined;
  const click: Click = (request) =>
    new Promise((_, reject) => {
      seen = request;
      request.signal.addEventListener("abort", () => reject(new Error("taken down")));
    });
  const forward = browserForward({ env, click });
  const pending = forward({ id: 7, owner: 1, method: "clipboard.writeText", params: { text: "x" } });
  await new Promise((resolve) => setTimeout(resolve, 0));
  assert.equal(seen?.signal.aborted, false);
  assert.deepEqual(await forward({ id: 7, cancel: true }), { result: null });
  assert.equal(seen?.signal.aborted, true);
  assert.equal(((await pending) as { error: { code: string } }).error.code, "cancelled");
});

test("openURL opens http, https and mailto in a new tab, after a click", async () => {
  const { env, log } = fakeBrowser();
  const forward = browserForward({ env, click: clicker().click });
  const bad = (await forward({ id: 1, owner: 1, method: "openURL", params: { url: "javascript:alert(1)" } })) as { error: { code: string } };
  assert.equal(bad.error.code, "failed");
  assert.deepEqual(await forward({ id: 2, owner: 1, method: "openURL", params: { url: "https://example.com", inApp: true } }), { result: null });
  assert.deepEqual(log.opened, [["https://example.com", "_blank", "noopener"]]);
});

test("share answers true when sent and false when dismissed", async () => {
  const { env, log, state } = fakeBrowser();
  const forward = browserForward({ env, click: clicker().click });
  assert.deepEqual(await forward({ id: 1, owner: 1, method: "share", params: { text: "t", files: [{ name: "a.txt", data: b64(new Uint8Array([65])) }] } }), {
    result: true,
  });
  const shared = log.shared[0] as { text: string; files: File[] };
  assert.equal(shared.text, "t");
  assert.equal(shared.files[0].name, "a.txt");
  state.shareAbort = true;
  assert.deepEqual(await forward({ id: 2, owner: 1, method: "share", params: { text: "t" } }), { result: false });
  state.canShareFiles = false;
  const files = (await forward({ id: 3, owner: 1, method: "share", params: { files: [{ name: "a", data: b64(PNG) }] } })) as { error: { code: string } };
  assert.equal(files.error.code, "unavailable");
});

test("share previews its text, or its URL without text", async () => {
  const { env } = fakeBrowser();
  const { asked, click } = clicker();
  const forward = browserForward({ env, click });
  await forward({ id: 1, owner: 1, method: "share", params: { text: "note", url: "https://example.com" } });
  await forward({ id: 2, owner: 1, method: "share", params: { url: "https://example.com" } });
  await forward({ id: 3, owner: 1, method: "share", params: { text: "", url: "https://example.com" } });
  await forward({ id: 4, owner: 1, method: "share", params: { files: [{ name: "a.txt", data: b64(new Uint8Array([65])) }] } });
  assert.deepEqual(
    asked.map((r) => r.detail),
    ["note", "https://example.com", "https://example.com", undefined],
  );
  assert.ok(!("detail" in asked[3]), "no detail key without anything to preview");
});

test("files.pick and photos.pick use a file input", async () => {
  const { env, log, state } = fakeBrowser();
  const forward = browserForward({ env, click: clicker().click });
  state.pick = (el) => {
    el.files = [new File(["one"], "one.csv", { type: "text/csv" }), new File(["two"], "two.csv", { type: "text/csv" })];
    el.fire("change");
  };
  const picked = await forward({ id: 1, owner: 1, method: "files.pick", params: { types: [".csv", "text/csv"], multiple: true } });
  assert.deepEqual(picked, {
    result: [
      { name: "one.csv", type: "text/csv", data: b64(new TextEncoder().encode("one")) },
      { name: "two.csv", type: "text/csv", data: b64(new TextEncoder().encode("two")) },
    ],
  });
  assert.equal(log.elements[0].accept, ".csv,text/csv");
  assert.equal(log.elements[0].multiple, true);

  // A type identifier can't be said in `accept`, so any file is allowed.
  await forward({ id: 2, owner: 1, method: "files.pick", params: { types: ["public.json"] } });
  assert.equal(log.elements[1].accept, "");

  const photo = (await forward({ id: 3, owner: 1, method: "photos.pick", params: {} })) as { result: unknown[] };
  assert.equal(photo.result.length, 1, "one image by default");
  assert.equal(log.elements[2].accept, "image/*");
  assert.equal(log.elements[2].multiple, false);

  state.pick = (el) => el.fire("cancel");
  assert.deepEqual(await forward({ id: 4, owner: 1, method: "files.pick", params: {} }), { result: [] });
});

test("files.export downloads the file after a click, and answers false when dismissed", async () => {
  const { env, log } = fakeBrowser();
  const { asked, click } = clicker();
  const forward = browserForward({ env, click });
  assert.deepEqual(await forward({ id: 1, owner: 1, method: "files.export", params: { name: "out.csv", data: b64(PNG) } }), { result: true });
  const link = log.elements[0];
  assert.equal(link.download, "out.csv");
  assert.equal(link.removed, true);
  assert.deepEqual(asked.map((r) => r.label), ["Save out.csv"]);
  const bad = (await forward({ id: 2, owner: 1, method: "files.export", params: { name: "../x", data: b64(PNG) } })) as { error: { code: string } };
  assert.equal(bad.error.code, "failed");
  const dismissed = browserForward({ env, click: () => Promise.reject(new Error("closed")) });
  assert.deepEqual(await dismissed({ id: 3, owner: 1, method: "files.export", params: { name: "out.csv", data: b64(PNG) } }), { result: false });
  assert.equal(log.elements.length, 1, "nothing downloaded");
});

test("sound.play asks for a click only when autoplay is blocked", async () => {
  const { env, log, state } = fakeBrowser();
  const { asked, click } = clicker();
  const forward = browserForward({ env, click });
  assert.deepEqual(await forward({ id: 1, owner: 1, method: "sound.play", params: { data: b64(PNG) } }), { result: null });
  assert.equal(asked.length, 0);
  state.autoplay = false;
  const blocked = forward({ id: 2, owner: 1, method: "sound.play", params: { data: b64(PNG) } });
  // The click's play() fails too in this fake, which never unblocks: the reply carries that.
  assert.equal(((await blocked) as { error: { code: string } }).error.code, "denied");
  assert.deepEqual(
    asked.map((r) => r.label),
    ["Play sound"],
  );
  assert.equal(log.played, 1);
});

test("the support table's browser column matches what the fallback answers", () => {
  const { env } = fakeBrowser();
  const yes = Object.entries(SUPPORT)
    .filter(([, row]) => row.browser === "yes")
    .map(([method]) => method)
    .sort();
  assert.deepEqual(browserCapabilities(env, true, true).sort(), yes);
  for (const [method, row] of Object.entries(SUPPORT)) {
    if (row.browser !== "no") assert.ok(REMOTE_METHODS.has(method), `${method}: a browser reaches only the remote subset`);
  }
});

test("a cancel while autoplay is checked asks for no click", async () => {
  const { env, log, state } = fakeBrowser();
  const { asked, click } = clicker();
  const forward = browserForward({ env, click });
  let open!: () => void;
  state.gate = new Promise((resolve) => (open = resolve));
  state.autoplay = false;
  const pending = forward({ id: 1, owner: 1, method: "sound.play", params: { data: b64(PNG) } });
  await forward({ id: 1, cancel: true });
  open();
  assert.equal(((await pending) as { error: { code: string } }).error.code, "cancelled");
  assert.equal(asked.length, 0, "no prompt for a cancelled call");
  assert.deepEqual(log.revoked, [log.sounds[0].src], "its URL is revoked");
});

test("a release, or the owner's next hello, stops that owner's sounds", async () => {
  const { env, log } = fakeBrowser();
  const forward = browserForward({ env, click: clicker().click });
  await forward({ id: 1, owner: 1, method: "sound.play", params: { data: b64(PNG) } });
  await forward({ id: 2, owner: 2, method: "sound.play", params: { data: b64(PNG) } });
  await forward({ id: 3, owner: 2, method: "sound.play", params: { data: b64(PNG) } });
  assert.deepEqual(log.sounds.map((s) => s.playing), [true, true, true]);
  assert.deepEqual(await forward({ owner: 1, release: true }), { result: null });
  assert.deepEqual(log.sounds.map((s) => s.playing), [false, true, true], "only owner 1's");
  assert.deepEqual(log.revoked, [log.sounds[0].src]);
  await forward({ owner: 2, method: "hello", params: {} });
  assert.deepEqual(log.sounds.map((s) => s.playing), [false, false, false]);
  assert.equal(log.revoked.length, 3);
});

test("a dismissed sound prompt revokes its URL", async () => {
  const { env, log, state } = fakeBrowser();
  state.autoplay = false;
  const forward = browserForward({ env, click: () => Promise.reject(new Error("closed")) });
  const reply = (await forward({ id: 1, owner: 1, method: "sound.play", params: { data: b64(PNG) } })) as { error: { code: string } };
  assert.equal(reply.error.code, "cancelled");
  assert.deepEqual(log.revoked, [log.sounds[0].src]);
});

test("which methods need a click comes from the support table", () => {
  const { env } = fakeBrowser();
  const noClick = Object.entries(SUPPORT)
    .filter(([, row]) => row.browser === "yes" && !("browserClick" in row && row.browserClick))
    .map(([method]) => method)
    .sort();
  assert.deepEqual(browserCapabilities(env, false, true).sort(), noClick);
  // Existing callers that don't pass `canDialog` still omit ui.*.
  assert.deepEqual(browserCapabilities(env, false), ["info"]);
});

test("a dismissed picker or share prompt answers as a cancel does on the device", async () => {
  const { env } = fakeBrowser();
  const forward = browserForward({ env, click: () => Promise.reject(new Error("closed")) });
  assert.deepEqual(await forward({ id: 1, owner: 1, method: "files.pick", params: {} }), { result: [] });
  assert.deepEqual(await forward({ id: 2, owner: 1, method: "photos.pick", params: {} }), { result: [] });
  assert.deepEqual(await forward({ id: 3, owner: 1, method: "share", params: { text: "t" } }), { result: false });
});

test("a kernel cancel while a picker, share or export prompt shows answers cancelled", async () => {
  const { env } = fakeBrowser();
  const click: Click = (request) =>
    new Promise((_, reject) => request.signal.addEventListener("abort", () => reject(new Error("taken down"))));
  const forward = browserForward({ env, click });
  const calls: [string, Record<string, unknown>][] = [
    ["files.pick", {}],
    ["photos.pick", {}],
    ["share", { text: "t" }],
    ["files.export", { name: "out.csv", data: b64(PNG) }],
  ];
  for (const [n, [method, params]] of calls.entries()) {
    const reply = forward({ id: n + 1, owner: 1, method, params });
    await new Promise((resolve) => setTimeout(resolve, 0));
    await forward({ id: n + 1, cancel: true });
    assert.equal(((await reply) as { error: { code: string } }).error.code, "cancelled", method);
  }
});

test("one prompt at a time, and a cancelled call waiting its turn shows none", async () => {
  const { env } = fakeBrowser();
  const shown: { label: string; click: () => void }[] = [];
  const click: Click = (request, run) =>
    new Promise((resolve, reject) => {
      shown.push({ label: request.method, click: () => run().then(resolve, reject) });
      request.signal.addEventListener("abort", () => reject(new Error("taken down")));
    });
  const forward = browserForward({ env, click });
  const tick = () => new Promise((resolve) => setTimeout(resolve, 0));
  const first = forward({ id: 1, owner: 1, method: "clipboard.writeText", params: { text: "a" } });
  const second = forward({ id: 2, owner: 1, method: "clipboard.readText", params: {} });
  const third = forward({ id: 3, owner: 1, method: "clipboard.readText", params: {} });
  await tick();
  assert.deepEqual(shown.map((p) => p.label), ["clipboard.writeText"], "only the first prompt shows");
  await forward({ id: 2, cancel: true });
  assert.equal(((await second) as { error: { code: string } }).error.code, "cancelled");
  await tick();
  assert.deepEqual(shown.map((p) => p.label), ["clipboard.writeText"], "the third waits for the first to close");
  shown[0].click();
  assert.deepEqual(await first, { result: null });
  await tick();
  assert.deepEqual(shown.map((p) => p.label), ["clipboard.writeText", "clipboard.readText"], "then the third; the cancelled one never showed");
  shown[1].click();
  assert.deepEqual(await third, { result: "a" });
});

test("at most 32 sounds play at once per owner", async () => {
  const { env } = fakeBrowser();
  const forward = browserForward({ env, click: clicker().click });
  for (let n = 0; n < 32; n++) await forward({ id: n + 1, owner: 1, method: "sound.play", params: { data: b64(PNG) } });
  const over = (await forward({ id: 99, owner: 1, method: "sound.play", params: { data: b64(PNG) } })) as { error: { code: string } };
  assert.equal(over.error.code, "failed");
  assert.deepEqual(await forward({ id: 100, owner: 2, method: "sound.play", params: { data: b64(PNG) } }), { result: null }, "another owner's count is its own");
});

test("an export name of only spaces is refused, as on the device", async () => {
  const { env } = fakeBrowser();
  const reply = (await browserForward({ env, click: clicker().click })({ id: 1, owner: 1, method: "files.export", params: { name: "  ", data: b64(PNG) } })) as {
    error: { code: string };
  };
  assert.equal(reply.error.code, "failed");
});

const UI_METHODS = ["ui.alert", "ui.confirm", "ui.prompt", "ui.actionSheet", "ui.pickDate"];

test("ui.* capabilities depend on a dialog handler, without requiring click", async () => {
  const { env } = fakeBrowser();
  const noDialog = browserForward({ env, click: clicker().click });
  const helloNoDialog = (await noDialog({ owner: 1, method: "hello", params: {} })) as { result: { capabilities: string[] } };
  for (const m of UI_METHODS) assert.ok(!helloNoDialog.result.capabilities.includes(m), `${m} omitted without dialog`);
  const unavailable = (await noDialog({ id: 1, owner: 1, method: "ui.alert", params: { message: "hi" } })) as { error: { code: string } };
  assert.equal(unavailable.error.code, "unavailable");

  const dialogOnly = browserForward({ env, dialog: async () => null });
  const helloDialogOnly = (await dialogOnly({ owner: 1, method: "hello", params: {} })) as { result: { capabilities: string[] } };
  assert.deepEqual(helloDialogOnly.result.capabilities, ["info", ...UI_METHODS]);

  const both = browserForward({ env, click: clicker().click, dialog: async () => null });
  const helloBoth = (await both({ owner: 1, method: "hello", params: {} })) as { result: { capabilities: string[] } };
  for (const m of UI_METHODS) assert.ok(helloBoth.result.capabilities.includes(m), `${m} included with dialog`);
  assert.ok(helloBoth.result.capabilities.every((m) => REMOTE_METHODS.has(m)));
});

test("ui.alert, confirm, prompt, actionSheet and pickDate forward requests and format answers", async () => {
  const { env } = fakeBrowser();
  const seen: DialogRequest[] = [];
  const answers: DialogResult[] = [
    null,
    true,
    false,
    "Io",
    "",
    null,
    1,
    null,
    new Date("2026-11-04T20:30:00.250Z"),
    "2026-11-05T10:15:00+02:00",
    null,
  ];
  const dialog: DialogHandler = async (req) => {
    seen.push(req);
    return answers.shift();
  };
  const forward = browserForward({ env, dialog });

  assert.deepEqual(await forward({ id: 1, owner: 1, method: "ui.alert", params: { message: "Done", title: "Export" } }), { result: null });
  assert.deepEqual(
    await forward({ id: 2, owner: 1, method: "ui.confirm", params: { message: "Delete?", title: "Warning", destructive: true, okLabel: "Delete" } }),
    { result: true },
  );
  assert.deepEqual(await forward({ id: 3, owner: 1, method: "ui.confirm", params: { message: "Continue?" } }), { result: false });
  assert.deepEqual(
    await forward({ id: 4, owner: 1, method: "ui.prompt", params: { message: "Token?", title: "Auth", placeholder: "secret", defaultValue: "abc", secure: true } }),
    { result: "Io" },
  );
  assert.deepEqual(await forward({ id: 5, owner: 1, method: "ui.prompt", params: { message: "Empty ok?" } }), { result: "" });
  assert.deepEqual(await forward({ id: 6, owner: 1, method: "ui.prompt", params: { message: "Cancel me" } }), { result: null });
  assert.deepEqual(
    await forward({
      id: 7,
      owner: 1,
      method: "ui.actionSheet",
      params: { title: "Export as", message: "Choose format", options: ["CSV", "Delete", "JSON"], cancel: "Never mind", destructive: 1 },
    }),
    { result: 1 },
  );
  assert.deepEqual(await forward({ id: 8, owner: 1, method: "ui.actionSheet", params: { title: "Pick", options: ["A"] } }), { result: null });
  assert.deepEqual(
    await forward({
      id: 9,
      owner: 1,
      method: "ui.pickDate",
      params: {
        mode: "date",
        title: "Report from",
        value: "2026-11-01T00:00:00.000Z",
        min: "2026-01-01T00:00:00.000Z",
        max: "2026-12-31T23:59:59.000Z",
      },
    }),
    { result: "2026-11-04T20:30:00.250Z" },
  );
  assert.deepEqual(await forward({ id: 10, owner: 1, method: "ui.pickDate", params: { mode: "time" } }), {
    result: "2026-11-05T08:15:00.000Z",
  });
  assert.deepEqual(await forward({ id: 11, owner: 1, method: "ui.pickDate", params: {} }), { result: null });

  assert.equal(seen[0].kind, "alert");
  assert.deepEqual({ title: seen[0].title, message: seen[0].message }, { title: "Export", message: "Done" });
  assert.equal(seen[1].kind, "confirm");
  assert.deepEqual(
    { title: seen[1].title, message: seen[1].message, destructive: seen[1].destructive, okLabel: seen[1].okLabel },
    { title: "Warning", message: "Delete?", destructive: true, okLabel: "Delete" },
  );
  assert.equal(seen[2].kind, "confirm");
  assert.equal(seen[2].destructive, false);
  assert.equal(seen[3].kind, "prompt");
  assert.deepEqual(
    { title: seen[3].title, message: seen[3].message, placeholder: seen[3].placeholder, defaultValue: seen[3].defaultValue, secure: seen[3].secure },
    { title: "Auth", message: "Token?", placeholder: "secret", defaultValue: "abc", secure: true },
  );
  assert.equal(seen[4].kind, "prompt");
  assert.equal(seen[4].secure, false);
  assert.equal(seen[6].kind, "actionSheet");
  assert.deepEqual(
    { title: seen[6].title, message: seen[6].message, options: seen[6].options, cancel: seen[6].cancel, destructive: seen[6].destructive },
    { title: "Export as", message: "Choose format", options: ["CSV", "Delete", "JSON"], cancel: "Never mind", destructive: 1 },
  );
  assert.equal(seen[8].kind, "pickDate");
  assert.equal(seen[8].mode, "date");
  assert.equal(seen[8].title, "Report from");
  assert.equal(seen[8].value?.toISOString(), "2026-11-01T00:00:00.000Z");
  assert.equal(seen[8].min?.toISOString(), "2026-01-01T00:00:00.000Z");
  assert.equal(seen[8].max?.toISOString(), "2026-12-31T23:59:59.000Z");
  assert.equal(seen[10].kind, "pickDate");
  assert.equal(seen[10].mode, "datetime");
});

test("ui.* validates parameters before showing a dialog, and checks odd answers", async () => {
  const { env } = fakeBrowser();
  let calls = 0;
  let answer: DialogResult = null;
  const forward = browserForward({
    env,
    dialog: async () => {
      calls++;
      return answer;
    },
  });

  const badCalls: [string, Record<string, unknown>][] = [
    ["ui.alert", {}],
    ["ui.alert", { message: 123 }],
    ["ui.alert", { message: "ok", title: 42 }],
    ["ui.confirm", {}],
    ["ui.confirm", { message: "ok", destructive: "yes" }],
    ["ui.prompt", {}],
    ["ui.prompt", { message: "ok", secure: 1 }],
    ["ui.actionSheet", { title: "t", options: [] }],
    ["ui.actionSheet", { title: "t", options: ["ok", 2] }],
    ["ui.actionSheet", { options: ["a"] }],
    ["ui.actionSheet", { title: "t", options: ["a"], destructive: 1.5 }],
    ["ui.pickDate", { mode: "year" }],
    ["ui.pickDate", { value: "not-a-date" }],
    ["ui.pickDate", { min: "2026-11-04" }],
    ["ui.pickDate", { max: "2026-02-30T00:00:00Z" }],
  ];
  for (const [method, params] of badCalls) {
    const reply = (await forward({ id: 1, owner: 1, method, params })) as { error?: { code: string } };
    assert.equal(reply.error?.code, "failed", `${method} ${JSON.stringify(params)}`);
  }
  assert.equal(calls, 0, "malformed calls never invoke the dialog handler");

  // Out-of-range actionSheet index becomes null, matching Swift.
  answer = 5;
  assert.deepEqual(await forward({ id: 2, owner: 1, method: "ui.actionSheet", params: { title: "t", options: ["a", "b"] } }), { result: null });
  answer = -1;
  assert.deepEqual(await forward({ id: 3, owner: 1, method: "ui.actionSheet", params: { title: "t", options: ["a", "b"] } }), { result: null });
  // Invalid date returned by handler fails.
  answer = new Date("invalid");
  const badDate = (await forward({ id: 4, owner: 1, method: "ui.pickDate", params: {} })) as { error?: { code: string } };
  assert.equal(badDate.error?.code, "failed");
  answer = "not-iso";
  const badStr = (await forward({ id: 5, owner: 1, method: "ui.pickDate", params: {} })) as { error?: { code: string } };
  assert.equal(badStr.error?.code, "failed");

  // Years 0..99 are valid ISO 8601 dates and must not map to 1900..1999.
  answer = "0050-06-15T12:00:00.000Z";
  assert.deepEqual(
    await forward({ id: 6, owner: 1, method: "ui.pickDate", params: { mode: "date", value: "0050-06-15T12:00:00.000Z" } }),
    { result: "0050-06-15T12:00:00.000Z" },
  );
});

test("ui.* dialogs serialize in one queue with click prompts, and honor cancel while waiting or open", async () => {
  const { env } = fakeBrowser();
  const shown: { kind: string; finish: (value?: DialogResult) => void; signal: AbortSignal }[] = [];
  const click: Click = (request, run) =>
    new Promise((resolve, reject) => {
      shown.push({ kind: `click:${request.method}`, finish: () => void run().then(resolve, reject), signal: request.signal });
      request.signal.addEventListener("abort", () => reject(new Error("taken down")));
    });
  const dialog: DialogHandler = (request) =>
    new Promise((resolve) => {
      // Intentionally resolves null on abort (instead of rejecting) to verify
      // browserForward still answers cancelled when request.signal aborts.
      shown.push({ kind: `ui.${request.kind}`, finish: (v = null) => resolve(v), signal: request.signal });
      request.signal.addEventListener("abort", () => resolve(null), { once: true });
    });
  const forward = browserForward({ env, click, dialog });
  const tick = () => new Promise((resolve) => setTimeout(resolve, 0));

  const first = forward({ id: 1, owner: 1, method: "ui.prompt", params: { message: "First" } });
  const second = forward({ id: 2, owner: 1, method: "ui.confirm", params: { message: "Cancelled in queue" } });
  const third = forward({ id: 3, owner: 1, method: "clipboard.writeText", params: { text: "queued" } });
  const fourth = forward({ id: 4, owner: 1, method: "ui.alert", params: { message: "Cancelled mid-dialog" } });
  await tick();
  assert.deepEqual(
    shown.map((s) => s.kind),
    ["ui.prompt"],
    "only the first dialog shows",
  );

  // Cancel the queued confirm before it ever shows.
  await forward({ id: 2, cancel: true });
  assert.equal(((await second) as { error: { code: string } }).error.code, "cancelled");
  await tick();
  assert.deepEqual(
    shown.map((s) => s.kind),
    ["ui.prompt"],
    "the click prompt still waits for the first dialog to close",
  );

  shown[0].finish("hello");
  assert.deepEqual(await first, { result: "hello" });
  await tick();
  assert.deepEqual(
    shown.map((s) => s.kind),
    ["ui.prompt", "click:clipboard.writeText"],
    "click prompt follows in order; cancelled confirm never showed",
  );

  shown[1].finish();
  assert.deepEqual(await third, { result: null });
  await tick();
  assert.deepEqual(
    shown.map((s) => s.kind),
    ["ui.prompt", "click:clipboard.writeText", "ui.alert"],
  );

  // Cancel the open alert mid-dialog.
  assert.equal(shown[2].signal.aborted, false);
  await forward({ id: 4, cancel: true });
  assert.equal(shown[2].signal.aborted, true);
  assert.equal(((await fourth) as { error: { code: string } }).error.code, "cancelled");
});

test("mid-dialog cancel unblocks the queue even if a handler never settles", async () => {
  const { env } = fakeBrowser();
  const seen: DialogRequest[] = [];
  let finishSecond!: (value: DialogResult) => void;
  const dialog: DialogHandler = (request) => {
    seen.push(request);
    if (seen.length === 1) return new Promise(() => {});
    return new Promise((resolve) => {
      finishSecond = resolve;
    });
  };
  const forward = browserForward({ env, dialog });
  const tick = () => new Promise((resolve) => setTimeout(resolve, 0));

  const stuck = forward({ id: 1, owner: 1, method: "ui.alert", params: { message: "Stuck" } });
  const next = forward({ id: 2, owner: 1, method: "ui.confirm", params: { message: "Next" } });
  await tick();
  await forward({ id: 1, cancel: true });
  assert.equal(((await stuck) as { error: { code: string } }).error.code, "cancelled");
  await tick();
  assert.equal(seen.length, 2, "the next dialog shows once the stuck one is cancelled");
  finishSecond(true);
  assert.deepEqual(await next, { result: true });
});

test("createDevice ui.* calls round-trip through browserForward", async () => {
  const { env } = fakeBrowser();
  const picked = new Date("2026-11-29T12:34:56.000Z");
  const forward = browserForward({
    env,
    dialog: async (req) => {
      switch (req.kind) {
        case "alert":
          return null;
        case "confirm":
          return true;
        case "prompt":
          return `${req.defaultValue ?? ""}!`;
        case "actionSheet":
          return 0;
        case "pickDate":
          return picked;
      }
    },
  });
  let id = 0;
  const hello = (await forward({ owner: 1, method: "hello", params: {} })) as { result: { platform: string; appVersion: string; capabilities: string[] } };
  const device = createDevice(
    {
      async call(method, params) {
        const reply = (await forward({ id: ++id, owner: 1, method, params })) as { result?: unknown; error?: { code: string; message: string } };
        if (reply.error) throw reply.error;
        return reply.result;
      },
    },
    hello.result,
  );
  assert.equal(device.has("ui.alert"), true);
  assert.equal(device.has("ui.pickDate"), true);
  assert.equal(await device.ui.alert("Hello"), undefined);
  assert.equal(await device.ui.confirm("Proceed?", { okLabel: "Go" }), true);
  assert.equal(await device.ui.prompt("Name?", { defaultValue: "Ada" }), "Ada!");
  assert.equal(await device.ui.actionSheet("Pick", ["One", "Two"]), 0);
  const date = await device.ui.pickDate({ mode: "datetime", value: new Date("2026-11-01T00:00:00Z") });
  assert.ok(date instanceof Date);
  assert.equal(date.toISOString(), picked.toISOString());
});
