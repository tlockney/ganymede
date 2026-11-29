// device.maps over a fake transport: what crosses the wire, input validation,
// reply parsing, and remote/availability boundaries.
import { test } from "node:test";
import assert from "node:assert/strict";
import { REMOTE_METHODS } from "../src/comm.ts";
import { createDevice, DeviceError, type DeviceTransport, type MapCoordinate } from "../src/mod.ts";

const METHODS = ["maps.search", "maps.directions", "maps.travelTime"];

function host(answers: Record<string, (params: Record<string, unknown>, signal?: AbortSignal) => unknown>, capabilities = METHODS) {
  const sent: { method: string; params: Record<string, unknown>; signal?: AbortSignal }[] = [];
  const transport: DeviceTransport = {
    async call(method, params, options) {
      sent.push({ method, params, signal: options?.signal });
      const answer = answers[method];
      if (!answer) throw new DeviceError("unavailable", `no ${method}`);
      return answer(params, options?.signal);
    },
  };
  return { device: createDevice(transport, { platform: "macos", appVersion: "", capabilities }), sent };
}

const isCode = (code: string) => (err: unknown) => err instanceof DeviceError && err.code === code;
const FROM: MapCoordinate = { latitude: 45.5231, longitude: -122.6765 };
const TO: MapCoordinate = { latitude: 45.5898, longitude: -122.5951 };

test("search sends query, near, and limit and reads places", async () => {
  const { device, sent } = host({
    "maps.search": () => [
      {
        name: "Heart Coffee",
        latitude: 45.5229,
        longitude: -122.6587,
        address: "2211 E Burnside St, Portland, OR 97214",
        phone: "+1-503-206-6602",
        url: "https://heartroasters.com",
        category: "MKPOICategoryCafe",
        extra: "ignored",
      },
      {
        name: "",
        latitude: 45.52,
        longitude: -122.67,
        phone: 123,
        url: null,
      },
    ],
  });

  const places = await device.maps.search("coffee", {
    near: { latitude: 45.5231, longitude: -122.6765, radiusMeters: 2000 },
    limit: 5,
  });
  assert.deepEqual(places, [
    {
      name: "Heart Coffee",
      latitude: 45.5229,
      longitude: -122.6587,
      address: "2211 E Burnside St, Portland, OR 97214",
      phone: "+1-503-206-6602",
      url: "https://heartroasters.com",
      category: "MKPOICategoryCafe",
    },
    { latitude: 45.52, longitude: -122.67 },
  ]);

  await device.maps.search("Portland");
  await device.maps.search("tea", { near: { latitude: 45.5, longitude: -122.6 } });
  assert.deepEqual(
    sent.map(({ method, params }) => ({ method, params })),
    [
      { method: "maps.search", params: { query: "coffee", near: { latitude: 45.5231, longitude: -122.6765, radiusMeters: 2000 }, limit: 5 } },
      { method: "maps.search", params: { query: "Portland" } },
      { method: "maps.search", params: { query: "tea", near: { latitude: 45.5, longitude: -122.6 } } },
    ],
  );
});

test("search validates query, near, and limit before asking the host", async () => {
  const { device, sent } = host({ "maps.search": () => [] });
  await assert.rejects(device.maps.search(""), isCode("failed"));
  await assert.rejects(device.maps.search("   "), isCode("failed"));
  await assert.rejects(device.maps.search(42 as unknown as string), isCode("failed"));
  await assert.rejects(device.maps.search("coffee", { near: { latitude: 91, longitude: 0 } }), isCode("failed"));
  await assert.rejects(device.maps.search("coffee", { near: { latitude: 0, longitude: -181 } }), isCode("failed"));
  await assert.rejects(device.maps.search("coffee", { near: { latitude: Number.NaN, longitude: 0 } }), isCode("failed"));
  await assert.rejects(device.maps.search("coffee", { near: { latitude: 0, longitude: Number.POSITIVE_INFINITY } }), isCode("failed"));
  await assert.rejects(device.maps.search("coffee", { near: null as unknown as { latitude: number; longitude: number } }), isCode("failed"));
  await assert.rejects(device.maps.search("coffee", { near: { latitude: 0, longitude: 0, radiusMeters: 0 } }), isCode("failed"));
  await assert.rejects(device.maps.search("coffee", { near: { latitude: 0, longitude: 0, radiusMeters: -5 } }), isCode("failed"));
  await assert.rejects(device.maps.search("coffee", { near: { latitude: 0, longitude: 0, radiusMeters: Number.NaN } }), isCode("failed"));
  await assert.rejects(device.maps.search("coffee", { near: { latitude: 0, longitude: 0, radiusMeters: Number.POSITIVE_INFINITY } }), isCode("failed"));
  await assert.rejects(device.maps.search("coffee", { limit: 0 }), isCode("failed"));
  await assert.rejects(device.maps.search("coffee", { limit: -1 }), isCode("failed"));
  await assert.rejects(device.maps.search("coffee", { limit: 51 }), isCode("failed"));
  await assert.rejects(device.maps.search("coffee", { limit: 2.5 }), isCode("failed"));
  await assert.rejects(device.maps.search("coffee", { limit: Number.NaN }), isCode("failed"));
  assert.equal(sent.length, 0);
});

test("search rejects malformed replies", async () => {
  for (const reply of [null, {}, "bad", [null], [{ latitude: 95, longitude: 0 }], [{ latitude: 0, longitude: "0" }]]) {
    const { device } = host({ "maps.search": () => reply });
    await assert.rejects(device.maps.search("coffee"), isCode("failed"));
  }
});

test("directions sends coordinates and options and reads routes", async () => {
  const route = {
    name: "I-84 E",
    distanceMeters: 14200,
    expectedTravelTimeSeconds: 1080,
    transport: "driving",
    advisories: ["Light traffic"],
    steps: [
      { instructions: "Head east on E Burnside St", distanceMeters: 1200 },
      { instructions: "Merge onto I-84 E", distanceMeters: 13000 },
    ],
  };
  const { device, sent } = host({ "maps.directions": () => [route] });

  const fromWithExtra = { ...FROM, accuracy: 5 };
  const routes = await device.maps.directions(fromWithExtra, TO, { transport: "driving", alternatives: true });
  assert.deepEqual(routes, [route]);
  await device.maps.directions(FROM, TO);
  assert.deepEqual(
    sent.map(({ method, params }) => ({ method, params })),
    [
      { method: "maps.directions", params: { from: FROM, to: TO, transport: "driving", alternatives: true } },
      { method: "maps.directions", params: { from: FROM, to: TO } },
    ],
  );
});

test("directions validates coordinates, transport, and alternatives", async () => {
  const { device, sent } = host({ "maps.directions": () => [] });
  await assert.rejects(device.maps.directions({ latitude: -91, longitude: 0 }, TO), isCode("failed"));
  await assert.rejects(device.maps.directions(FROM, { latitude: 0, longitude: 181 }), isCode("failed"));
  await assert.rejects(device.maps.directions(undefined as unknown as MapCoordinate, TO), isCode("failed"));
  await assert.rejects(device.maps.directions(FROM, { latitude: Number.NaN, longitude: 0 }), isCode("failed"));
  await assert.rejects(device.maps.directions(FROM, TO, { transport: "cycling" as "driving" }), isCode("failed"));
  await assert.rejects(device.maps.directions(FROM, TO, { alternatives: "yes" as unknown as boolean }), isCode("failed"));
  assert.equal(sent.length, 0);
});

test("directions rejects malformed replies", async () => {
  const valid = {
    name: "Main",
    distanceMeters: 100,
    expectedTravelTimeSeconds: 60,
    transport: "walking",
    advisories: [],
    steps: [{ instructions: "Walk", distanceMeters: 100 }],
  };
  for (const reply of [
    null,
    {},
    [{ ...valid, name: 5 }],
    [{ ...valid, distanceMeters: -1 }],
    [{ ...valid, expectedTravelTimeSeconds: Number.NaN }],
    [{ ...valid, transport: "flying" }],
    [{ ...valid, advisories: [123] }],
    [{ ...valid, steps: "bad" }],
    [{ ...valid, steps: [null] }],
    [{ ...valid, steps: [{ instructions: 42, distanceMeters: 10 }] }],
    [{ ...valid, steps: [{ instructions: "Go", distanceMeters: -5 }] }],
  ]) {
    const { device } = host({ "maps.directions": () => reply });
    await assert.rejects(device.maps.directions(FROM, TO), isCode("failed"));
  }
});

test("travelTime sends coordinates and transport and reads ETA", async () => {
  const eta = {
    expectedTravelTimeSeconds: 1840,
    distanceMeters: 15100,
    expectedArrivalDate: "2026-11-29T12:30:00.000Z",
    transport: "transit",
  };
  const { device, sent } = host({
    "maps.travelTime": (params) =>
      params.transport === "transit"
        ? eta
        : { expectedTravelTimeSeconds: 900, distanceMeters: 14000, expectedArrivalDate: "", transport: "driving" },
  });

  assert.deepEqual(await device.maps.travelTime(FROM, TO, { transport: "transit" }), eta);
  assert.deepEqual(await device.maps.travelTime(FROM, TO), {
    expectedTravelTimeSeconds: 900,
    distanceMeters: 14000,
    transport: "driving",
  });
  assert.deepEqual(
    sent.map(({ method, params }) => ({ method, params })),
    [
      { method: "maps.travelTime", params: { from: FROM, to: TO, transport: "transit" } },
      { method: "maps.travelTime", params: { from: FROM, to: TO } },
    ],
  );
});

test("travelTime validates inputs and rejects malformed replies", async () => {
  const { device, sent } = host({ "maps.travelTime": () => ({}) });
  await assert.rejects(device.maps.travelTime({ latitude: 95, longitude: 0 }, TO), isCode("failed"));
  await assert.rejects(device.maps.travelTime(FROM, { latitude: 0, longitude: Number.POSITIVE_INFINITY }), isCode("failed"));
  await assert.rejects(device.maps.travelTime(FROM, TO, { transport: "boat" as "driving" }), isCode("failed"));
  assert.equal(sent.length, 0);

  for (const reply of [
    null,
    {},
    { expectedTravelTimeSeconds: -1, distanceMeters: 10, transport: "driving" },
    { expectedTravelTimeSeconds: 10, distanceMeters: Number.NaN, transport: "driving" },
    { expectedTravelTimeSeconds: 10, distanceMeters: 10, transport: "rocket" },
  ]) {
    const bad = host({ "maps.travelTime": () => reply }).device;
    await assert.rejects(bad.maps.travelTime(FROM, TO), isCode("failed"));
  }
});

test("maps forwards AbortSignal, fails unavailable when absent, and stays out of remote subset", async () => {
  const controller = new AbortController();
  const { device, sent } = host({
    "maps.search": () => [],
    "maps.directions": () => [],
    "maps.travelTime": () => ({ expectedTravelTimeSeconds: 60, distanceMeters: 500, transport: "walking" }),
  });

  await device.maps.search("park", { signal: controller.signal });
  await device.maps.directions(FROM, TO, { signal: controller.signal });
  await device.maps.travelTime(FROM, TO, { signal: controller.signal });
  assert.deepEqual(
    sent.map((entry) => entry.signal),
    [controller.signal, controller.signal, controller.signal],
  );

  const bare = host({}, []).device;
  for (const method of METHODS) {
    assert.equal(bare.has(method), false);
    assert.equal(REMOTE_METHODS.has(method), false, `${method} must not be in REMOTE_METHODS`);
  }
  await assert.rejects(bare.maps.search("coffee"), isCode("unavailable"));
  await assert.rejects(bare.maps.directions(FROM, TO), isCode("unavailable"));
  await assert.rejects(bare.maps.travelTime(FROM, TO), isCode("unavailable"));
});
