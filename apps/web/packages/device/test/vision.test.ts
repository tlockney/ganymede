// device.vision over a fake transport and webkitHost: what crosses the wire,
// argument validation, binary encoding, cancellation and malformed replies.
import { test } from "node:test";
import assert from "node:assert/strict";
import { createDevice, DeviceError, MAX_BINARY_BYTES, SUPPORT, type DeviceTransport } from "../src/mod.ts";
import { webkitHost } from "../src/webkit.ts";

const METHODS = ["vision.recognizeText", "vision.barcodes"];

function host(
  answers: Record<string, (params: Record<string, unknown>) => unknown> = {},
  capabilities = METHODS,
) {
  const sent: { method: string; params: Record<string, unknown>; signal?: AbortSignal }[] = [];
  const transport: DeviceTransport = {
    async call(method, params, options) {
      sent.push({ method, params, signal: options?.signal });
      if (!(method in answers)) throw new DeviceError("failed", `unexpected ${method}`);
      return answers[method](params);
    },
  };
  return { device: createDevice(transport, { platform: "macos", appVersion: "", capabilities }), sent };
}

const isCode = (code: string) => (err: unknown) => err instanceof DeviceError && err.code === code;

test("recognizeText sends image bytes and optional settings, and returns parsed blocks", async () => {
  const reply = {
    text: "HELLO\nWORLD",
    blocks: [
      { text: "HELLO", confidence: 0.99, box: { x: 0.1, y: 0.1, width: 0.4, height: 0.12 }, extra: "ignored" },
      { text: "WORLD", confidence: 0.95, box: { x: 0.1, y: 0.6, width: 0.45, height: 0.12 } },
    ],
  };
  const { device, sent } = host({ "vision.recognizeText": () => reply });
  const result = await device.vision.recognizeText(new Uint8Array([1, 2, 3]), {
    languages: ["en-US", "fr-FR"],
    accurate: false,
    languageCorrection: false,
  });
  assert.deepEqual(result, {
    text: "HELLO\nWORLD",
    blocks: [
      { text: "HELLO", confidence: 0.99, box: { x: 0.1, y: 0.1, width: 0.4, height: 0.12 } },
      { text: "WORLD", confidence: 0.95, box: { x: 0.1, y: 0.6, width: 0.45, height: 0.12 } },
    ],
  });
  assert.equal(sent.length, 1);
  assert.equal(sent[0].method, "vision.recognizeText");
  assert.deepEqual([...(sent[0].params.image as Uint8Array)], [1, 2, 3]);
  assert.deepEqual(sent[0].params.languages, ["en-US", "fr-FR"]);
  assert.equal(sent[0].params.accurate, false);
  assert.equal(sent[0].params.languageCorrection, false);
});

test("recognizeText omits unset options and accepts ArrayBuffer, subarray views, and Blob", async () => {
  const { device, sent } = host({ "vision.recognizeText": () => ({ text: "", blocks: [] }) });
  const buf = new Uint8Array([9, 1, 2, 3, 9]);
  await device.vision.recognizeText(buf.subarray(1, 4));
  await device.vision.recognizeText(new Uint8Array([4, 5]).buffer);
  await device.vision.recognizeText(new Blob([new Uint8Array([6, 7])], { type: "image/png" }));
  assert.equal(sent.length, 3);
  assert.deepEqual(Object.keys(sent[0].params), ["image"]);
  assert.deepEqual([...(sent[0].params.image as Uint8Array)], [1, 2, 3]);
  assert.equal((sent[0].params.image as Uint8Array).buffer.byteLength, 3);
  assert.deepEqual([...(sent[1].params.image as Uint8Array)], [4, 5]);
  assert.deepEqual([...(sent[2].params.image as Uint8Array)], [6, 7]);
});

test("barcodes sends image bytes and optional symbologies, and returns parsed detections", async () => {
  const { device, sent } = host({
    "vision.barcodes": () => [
      {
        payload: "https://ganymede-server.com",
        symbology: "qr",
        confidence: 1,
        box: { x: 0.2, y: 0.25, width: 0.5, height: 0.5 },
        ignored: true,
      },
    ],
  });
  const codes = await device.vision.barcodes(new Uint8Array([10, 20]), { symbologies: ["qr", "ean13"] });
  assert.deepEqual(codes, [
    {
      payload: "https://ganymede-server.com",
      symbology: "qr",
      confidence: 1,
      box: { x: 0.2, y: 0.25, width: 0.5, height: 0.5 },
    },
  ]);
  assert.equal(sent.length, 1);
  assert.equal(sent[0].method, "vision.barcodes");
  assert.deepEqual([...(sent[0].params.image as Uint8Array)], [10, 20]);
  assert.deepEqual(sent[0].params.symbologies, ["qr", "ean13"]);
});

test("barcodes omits symbologies when not passed", async () => {
  const { device, sent } = host({ "vision.barcodes": () => [] });
  assert.deepEqual(await device.vision.barcodes(new Uint8Array([1])), []);
  assert.deepEqual(Object.keys(sent[0].params), ["image"]);
});

test("invalid inputs fail before reaching the transport", async () => {
  const { device, sent } = host({});
  await assert.rejects(device.vision.recognizeText(new Uint8Array()), isCode("failed"));
  await assert.rejects(device.vision.barcodes(new Uint8Array()), isCode("failed"));
  await assert.rejects(device.vision.recognizeText(new Uint8Array(MAX_BINARY_BYTES + 1)), isCode("failed"));
  await assert.rejects(device.vision.barcodes(new Uint8Array(MAX_BINARY_BYTES + 1)), isCode("failed"));
  await assert.rejects(device.vision.recognizeText("not bytes" as unknown as Uint8Array), isCode("failed"));
  await assert.rejects(device.vision.recognizeText(new Uint8Array([1]), { languages: "en" as unknown as string[] }), isCode("failed"));
  await assert.rejects(device.vision.recognizeText(new Uint8Array([1]), { languages: [""] }), isCode("failed"));
  await assert.rejects(device.vision.recognizeText(new Uint8Array([1]), { languages: ["  "] }), isCode("failed"));
  await assert.rejects(device.vision.recognizeText(new Uint8Array([1]), { languages: [123 as unknown as string] }), isCode("failed"));
  await assert.rejects(device.vision.recognizeText(new Uint8Array([1]), { accurate: "yes" as unknown as boolean }), isCode("failed"));
  await assert.rejects(
    device.vision.recognizeText(new Uint8Array([1]), { languageCorrection: 1 as unknown as boolean }),
    isCode("failed"),
  );
  await assert.rejects(device.vision.barcodes(new Uint8Array([1]), { symbologies: "qr" as unknown as string[] }), isCode("failed"));
  await assert.rejects(device.vision.barcodes(new Uint8Array([1]), { symbologies: [""] }), isCode("failed"));
  await assert.rejects(device.vision.barcodes(new Uint8Array([1]), { symbologies: ["  "] }), isCode("failed"));
  await assert.rejects(device.vision.barcodes(new Uint8Array([1]), { symbologies: [123 as unknown as string] }), isCode("failed"));
  assert.equal(sent.length, 0);
});

test("a host without vision rejects unavailable before reading a Blob", async () => {
  const { device, sent } = host({}, ["info"]);
  let read = false;
  const blob = { size: 4, arrayBuffer: async () => ((read = true), new ArrayBuffer(4)) } as unknown as Blob;
  await assert.rejects(device.vision.recognizeText(blob), isCode("unavailable"));
  await assert.rejects(device.vision.barcodes(blob), isCode("unavailable"));
  assert.equal(read, false);
  assert.equal(sent.length, 0);
});

test("malformed host replies reject failed", async () => {
  const box = { x: 0, y: 0, width: 1, height: 1 };
  for (const bad of [
    null,
    { text: 123, blocks: [] },
    { text: "hi", blocks: "not-array" },
    { text: "hi", blocks: [null] },
    { text: "hi", blocks: [{ text: 42, confidence: 1, box }] },
    { text: "hi", blocks: [{ text: "hi", confidence: Number.NaN, box }] },
    { text: "hi", blocks: [{ text: "hi", confidence: 1, box: null }] },
    { text: "hi", blocks: [{ text: "hi", confidence: 1, box: { x: "0", y: 0, width: 1, height: 1 } }] },
    { text: "hi", blocks: [{ text: "hi", confidence: 1, box: { x: 0, y: Number.POSITIVE_INFINITY, width: 1, height: 1 } }] },
    { text: "hi", blocks: [{ text: "hi", confidence: 1, box: { x: 0, y: 0, width: Number.NaN, height: 1 } }] },
    { text: "hi", blocks: [{ text: "hi", confidence: 1, box: { x: 0, y: 0, width: 1 } }] },
  ]) {
    await assert.rejects(
      host({ "vision.recognizeText": () => bad }).device.vision.recognizeText(new Uint8Array([1])),
      isCode("failed"),
    );
  }
  for (const bad of [
    {},
    [null],
    [{ payload: 123, symbology: "qr", confidence: 1, box }],
    [{ payload: "x", symbology: 456, confidence: 1, box }],
    [{ payload: "x", symbology: "qr", confidence: Number.NaN, box }],
    [{ payload: "x", symbology: "qr", confidence: 1, box: null }],
    [{ payload: "x", symbology: "qr", confidence: 1, box: { x: 0, y: 0 } }],
  ]) {
    await assert.rejects(
      host({ "vision.barcodes": () => bad }).device.vision.barcodes(new Uint8Array([1])),
      isCode("failed"),
    );
  }
});

test("webkitHost encodes image bytes as { base64 } and sends cancel on abort for recognizeText and barcodes", async () => {
  const received: Record<string, unknown>[] = [];
  const pendingReplies: ((value: unknown) => void)[] = [];
  const previousWebkit = globalThis.webkit;
  globalThis.webkit = {
    messageHandlers: {
      device: {
        postMessage(message: unknown) {
          const msg = message as Record<string, unknown>;
          received.push(msg);
          if (msg.method === "vision.recognizeText" || msg.method === "vision.barcodes") {
            return new Promise((resolve) => {
              pendingReplies.push(resolve);
            });
          }
          return Promise.resolve({ result: null });
        },
      },
    },
  };
  try {
    const handler = webkitHost();
    const transport: DeviceTransport = {
      call: (method, params, options) => handler({ method, params }, options?.signal ?? new AbortController().signal),
    };
    const device = createDevice(transport, { platform: "macos", appVersion: "", capabilities: METHODS });

    // recognizeText abort
    const textController = new AbortController();
    const textPending = device.vision.recognizeText(new Uint8Array([0x89, 0x50, 0x4e, 0x47]), { signal: textController.signal });
    await new Promise((r) => setTimeout(r, 0));
    assert.equal(received.length, 1);
    assert.equal(received[0].method, "vision.recognizeText");
    assert.deepEqual((received[0].params as Record<string, unknown>).image, { base64: "iVBORw==" });
    textController.abort();
    assert.deepEqual(received.at(-1), { id: received[0].id, cancel: true });
    pendingReplies[0]({ error: { code: "cancelled", message: "the call was cancelled" } });
    await assert.rejects(textPending, isCode("cancelled"));

    // barcodes abort
    const barcodeController = new AbortController();
    const barcodePending = device.vision.barcodes(new Uint8Array([0x89, 0x50, 0x4e, 0x47]), {
      symbologies: ["qr"],
      signal: barcodeController.signal,
    });
    await new Promise((r) => setTimeout(r, 0));
    const barcodeMsg = received.find((m) => m.method === "vision.barcodes")!;
    assert.deepEqual((barcodeMsg.params as Record<string, unknown>).image, { base64: "iVBORw==" });
    assert.deepEqual((barcodeMsg.params as Record<string, unknown>).symbologies, ["qr"]);
    barcodeController.abort();
    assert.deepEqual(received.at(-1), { id: barcodeMsg.id, cancel: true });
    pendingReplies[1]({ error: { code: "cancelled", message: "the call was cancelled" } });
    await assert.rejects(barcodePending, isCode("cancelled"));
  } finally {
    globalThis.webkit = previousWebkit;
  }
});

test("SUPPORT marks vision as on-device only with no permission and headless support", () => {
  for (const key of METHODS as ("vision.recognizeText" | "vision.barcodes")[]) {
    const row = SUPPORT[key];
    assert.equal(row.onDevice, "yes");
    assert.equal(row.remote, "no");
    assert.equal(row.browser, "no");
    assert.equal("permission" in row, false);
    assert.equal("headless" in row, false);
  }
});
