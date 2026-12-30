import { describe, expect, it } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import {
	admit,
	encodeResponse,
	MAX_REQUEST_BYTES,
	paneOf,
	parseRequest,
	planDelivery,
	registrationOf,
	relayPaths,
	remember,
	requestId,
	settle,
	type Rejection,
	type ReplayCache,
} from "../../agent/src/protocol.ts";
import { idOf, relayRequest, rng } from "./support.ts";

const line = (over: Readonly<Record<string, unknown>> = {}): string =>
	JSON.stringify({ v: 1, id: "n-1", delivery: "submit", urgency: "followUp", text: "src/a.ts:1-2", ...over });

// ── The wire fixtures shared with the Lua side (tests/fixtures/protocol-v1.json) ──

type WireRequest = Readonly<{ name: string; request: Readonly<Record<string, unknown>> }>;
type WireMalformed = Readonly<{ name: string; line: string; id: string | null }>;
type WireResponse = Readonly<{
	name: string;
	id: string | null;
	outcome: Readonly<{ ok: true }> | Readonly<{ ok: false; error: Rejection }>;
	line: string;
}>;
type Wire = Readonly<{ requests: readonly WireRequest[]; malformed: readonly WireMalformed[]; responses: readonly WireResponse[] }>;

const isRecord = (x: unknown): x is Readonly<Record<string, unknown>> => typeof x === "object" && x !== null && !Array.isArray(x);
const isString = (x: unknown): x is string => typeof x === "string";
const isRejection = (x: unknown): x is Rejection =>
	isRecord(x) && (x.kind === "malformed" || x.kind === "too-large" || x.kind === "delivery-failed") && isString(x.message);

/** Parse the fixture file; a fixture that does not have the expected shape fails loudly. */
const parseWire = (raw: unknown): Wire => {
	const fail = (what: string): never => {
		throw new Error(`protocol fixture: ${what}`);
	};
	if (!isRecord(raw) || !Array.isArray(raw.requests) || !Array.isArray(raw.malformed) || !Array.isArray(raw.responses)) {
		return fail("top level");
	}
	const requests = raw.requests.map((r: unknown): WireRequest =>
		isRecord(r) && isString(r.name) && isRecord(r.request) ? { name: r.name, request: r.request } : fail("request"),
	);
	const malformed = raw.malformed.map((m: unknown): WireMalformed =>
		isRecord(m) && isString(m.name) && isString(m.line) && (m.id === null || isString(m.id))
			? { name: m.name, line: m.line, id: m.id }
			: fail("malformed"),
	);
	const responses = raw.responses.map((r: unknown): WireResponse => {
		if (!isRecord(r) || !isString(r.name) || !isString(r.line) || !(r.id === null || isString(r.id)) || !isRecord(r.outcome)) {
			return fail("response");
		}
		const outcome = r.outcome.ok === true ? { ok: true as const } : isRejection(r.outcome.error) ? { ok: false as const, error: r.outcome.error } : fail("outcome");
		return { name: r.name, id: r.id, outcome, line: r.line };
	});
	return { requests, malformed, responses };
};

const wire = parseWire(JSON.parse(readFileSync(join(import.meta.dir, "..", "fixtures", "protocol-v1.json"), "utf8")));

describe("the shared wire fixtures", () => {
	it.each(wire.requests.map((r) => [r.name, r] as const))("parses the request: %s", (_name, fixture) => {
		const parsed = parseRequest(JSON.stringify(fixture.request));
		const { v: _v, ...fields } = fixture.request;
		expect<unknown>(parsed.ok ? { ...parsed.value } : parsed.error).toEqual(fields);
	});

	it.each(wire.malformed.map((m) => [m.name, m] as const))("refuses the malformed request: %s", (_name, fixture) => {
		const parsed = parseRequest(fixture.line);
		expect(parsed.ok ? undefined : { id: parsed.error.id as string | null, kind: parsed.error.rejection.kind }).toEqual({
			id: fixture.id,
			kind: "malformed",
		});
	});

	it.each(wire.responses.map((r) => [r.name, r] as const))("encodes the response byte for byte: %s", (_name, fixture) => {
		const id = fixture.id === null ? null : idOf(fixture.id);
		const outcome = fixture.outcome.ok ? { ok: true as const, value: null } : fixture.outcome;
		expect(encodeResponse(id, outcome)).toBe(fixture.line);
	});
});

describe("requestId", () => {
	it("takes 1 to 200 characters and nothing else", () => {
		expect(requestId("a")).toBe(idOf("a"));
		expect(requestId("x".repeat(200))).toBe(idOf("x".repeat(200)));
		expect(requestId("x".repeat(201))).toBeNull();
		expect(requestId("")).toBeNull();
		expect(requestId(7)).toBeNull();
	});
});

describe("parseRequest", () => {
	it("parses a valid line", () => {
		expect(parseRequest(line())).toEqual({ ok: true, value: relayRequest({ id: "n-1", text: "src/a.ts:1-2" }) });
	});

	it.each([
		["not JSON", "{", null, "not JSON"],
		["an array", "[1]", null, "not a JSON object"],
		["another version", line({ v: 2 }), "n-1", "unsupported protocol version 2"],
		["a missing id", line({ id: undefined }), null, "id must be"],
		["an empty id", line({ id: "" }), null, "id must be"],
		["an id of 201 characters", line({ id: "x".repeat(201) }), null, "id must be"],
		["an unknown delivery", line({ delivery: "now" }), "n-1", "delivery must be"],
		["an unknown urgency", line({ urgency: "asap" }), "n-1", "urgency must be"],
		["blank text", line({ text: "  \n" }), "n-1", "text must be"],
		["non-string text", line({ text: 3 }), "n-1", "text must be"],
	])("rejects %s as malformed, keeping the id it could read", (_name, raw, id, message) => {
		const parsed = parseRequest(raw);
		expect(parsed.ok).toBe(false);
		if (parsed.ok) return;
		expect(parsed.error.id as string | null).toBe(id);
		expect(parsed.error.rejection.kind).toBe("malformed");
		expect(parsed.error.rejection.message).toContain(message);
	});

	it("accepts an id of exactly 200 characters", () => {
		expect(parseRequest(line({ id: "x".repeat(200) })).ok).toBe(true);
	});

	/** A valid line whose text is padded until the line is exactly `bytes` long. */
	const lineOfBytes = (bytes: number, unit: string): string => {
		const envelope = Buffer.byteLength(line({ text: "" }), "utf8");
		const unitBytes = Buffer.byteLength(unit, "utf8");
		const text = unit.repeat(Math.floor((bytes - envelope) / unitBytes)) + "a".repeat((bytes - envelope) % unitBytes);
		const built = line({ text });
		expect(Buffer.byteLength(built, "utf8")).toBe(bytes);
		return built;
	};

	it("accepts a line of exactly MAX_REQUEST_BYTES and refuses one byte more", () => {
		expect(parseRequest(lineOfBytes(MAX_REQUEST_BYTES, "a")).ok).toBe(true);
		const over = parseRequest(lineOfBytes(MAX_REQUEST_BYTES + 1, "a"));
		expect(over.ok ? undefined : over.error.rejection.kind).toBe("too-large");
	});

	it("counts bytes, not characters, for multibyte text", () => {
		// Fewer than MAX characters, but over MAX bytes.
		const multibyte = lineOfBytes(MAX_REQUEST_BYTES + 3, "漢");
		expect(multibyte.length).toBeLessThan(MAX_REQUEST_BYTES);
		const parsed = parseRequest(multibyte);
		expect(parsed.ok ? undefined : parsed.error.rejection.kind).toBe("too-large");
		expect(parseRequest(lineOfBytes(MAX_REQUEST_BYTES, "漢")).ok).toBe(true);
	});

	it("never throws, whatever the line (property)", () => {
		const next = rng(20261208);
		const alphabet = ["{", "}", '"', ":", ",", "v", "1", "id", "text", "null", "[", "]", "\\", " ", "draft"];
		for (let i = 0; i < 500; i++) {
			const raw = Array.from({ length: Math.floor(next() * 20) }, () => alphabet[Math.floor(next() * alphabet.length)]).join("");
			expect(() => parseRequest(raw)).not.toThrow();
		}
	});
});

describe("planDelivery", () => {
	it("pastes a draft whether or not the agent is busy", () => {
		expect(planDelivery(relayRequest({ delivery: "draft" }), true)).toEqual({ kind: "paste", text: "t" });
		expect(planDelivery(relayRequest({ delivery: "draft" }), false)).toEqual({ kind: "paste", text: "t" });
	});

	it("sends a submit to an idle agent", () => {
		expect(planDelivery(relayRequest(), true)).toEqual({ kind: "send", text: "t" });
	});

	it("queues a submit behind a running turn with the asked urgency", () => {
		expect(planDelivery(relayRequest({ urgency: "steer" }), false)).toEqual({ kind: "queue", text: "t", deliverAs: "steer" });
		expect(planDelivery(relayRequest(), false)).toEqual({ kind: "queue", text: "t", deliverAs: "followUp" });
	});
});

describe("remember", () => {
	it("keeps at most capacity entries, evicting the oldest, without touching its input (property)", () => {
		const next = rng(7);
		for (let run = 0; run < 100; run++) {
			const capacity = 1 + Math.floor(next() * 5);
			let cache: ReplayCache = new Map();
			const order: string[] = [];
			for (let i = 0; i < Math.floor(next() * 20); i++) {
				const id = `r${Math.floor(next() * 8)}`;
				const before = [...cache.entries()];
				const after = remember(cache, idOf(id), `resp-${id}`, capacity);
				expect([...cache.entries()]).toEqual(before);
				cache = after;
				const at = order.indexOf(id);
				if (at !== -1) order.splice(at, 1);
				order.push(id);
				expect<string[]>([...cache.keys()]).toEqual(order.slice(-capacity));
			}
		}
	});
});

describe("admit and settle", () => {
	const empty: ReplayCache = new Map();
	const failed = { ok: false as const, error: { kind: "delivery-failed" as const, message: "no active session" } };

	it("delivers a request seen for the first time", () => {
		expect(admit(empty, line())).toEqual({ kind: "deliver", request: relayRequest({ id: "n-1", text: "src/a.ts:1-2" }) });
	});

	it("refuses an unparseable line with its answer, delivering nothing", () => {
		expect(admit(empty, "{")).toEqual({
			kind: "refuse",
			response: '{"v":1,"id":null,"ok":false,"error":{"kind":"malformed","message":"not JSON"}}',
		});
	});

	it("replays the answer to a delivered request", () => {
		const { cache, response } = settle(empty, idOf("n-1"), { ok: true, value: null });
		expect(admit(cache, line())).toEqual({ kind: "replay", response });
	});

	it("does not remember a failed delivery, so a retry delivers again", () => {
		const { cache, response } = settle(empty, idOf("n-1"), failed);
		expect(JSON.parse(response)).toEqual({ v: 1, id: "n-1", ok: false, error: failed.error });
		expect(cache).toBe(empty);
		expect(admit(cache, line()).kind).toBe("deliver");
	});

	it("never changes the cache it was given", () => {
		const before = new Map(empty);
		settle(empty, idOf("n-1"), { ok: true, value: null });
		expect(empty).toEqual(before);
	});
});

describe("relayPaths", () => {
	it("prefers XDG_RUNTIME_DIR", () => {
		expect(relayPaths({ XDG_RUNTIME_DIR: "/run/user/1000" }, 1000, 42)).toEqual({
			pid: 42,
			dir: "/run/user/1000/relay",
			socket: "/run/user/1000/relay/pi-42.sock",
			registration: "/run/user/1000/relay/pi-42.json",
		});
	});

	it("falls back to TMPDIR, then /tmp, per uid", () => {
		expect(relayPaths({ TMPDIR: "/var/tmp/" }, 501, 1).dir).toBe("/var/tmp/relay-501");
		expect(relayPaths({}, 501, 1).dir).toBe("/tmp/relay-501");
		expect(relayPaths({ XDG_RUNTIME_DIR: "" }, 501, 1).dir).toBe("/tmp/relay-501");
	});
});

describe("registrationOf", () => {
	const paths = relayPaths({ XDG_RUNTIME_DIR: "/run/user/1" }, 1, 9);

	it("records what Neovim needs to find and label the session, with the paths' own pid", () => {
		expect(registrationOf(paths, "/home/u/proj", "auth work", "%3")).toEqual({
			v: 1,
			agent: "pi",
			pid: 9,
			cwd: "/home/u/proj",
			socket: "/run/user/1/relay/pi-9.sock",
			label: "auth work",
			tmuxPane: "%3",
		});
	});

	it("omits an empty label and a malformed pane", () => {
		const registration = registrationOf(paths, "/p", "", "3;rm");
		expect("label" in registration).toBe(false);
		expect("tmuxPane" in registration).toBe(false);
	});
});

describe("paneOf", () => {
	it("keeps exactly the %N pane ids, unchanged", () => {
		const next = rng(31);
		const pieces = ["%", "1", "42", " ", ";", "\n", "a", "%0", ""];
		for (let i = 0; i < 1000; i++) {
			const pane = Array.from({ length: Math.floor(next() * 5) }, () => pieces[Math.floor(next() * pieces.length)]).join("");
			expect(paneOf(pane)).toBe(/^%[0-9]+$/.test(pane) ? pane : undefined);
		}
		expect(paneOf(undefined)).toBeUndefined();
	});
});
