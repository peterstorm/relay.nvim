import { describe, expect, it } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import {
	buildReply,
	fileName,
	isEpochMs,
	lastTurn,
	listenerPid,
	MAX_PROMPT_BYTES,
	MAX_TEXT_BYTES,
	nameInfo,
	PROMPT_MAX_AGE_MS,
	replyOf,
	stalePrompts,
	toPrune,
	truncateUtf8,
	type Reply,
	type ReplyDraft,
} from "../../agent/src/replies.ts";
import { isRecord } from "../../agent/src/protocol.ts";
import { rng } from "./support.ts";

const AT = 1_765_190_000_000; // a 13-digit epoch time, as reply files carry

const bytes = (s: string): number => Buffer.byteLength(s, "utf8");

const reply = (over: unknown = {}): Reply => {
	const r = replyOf({ v: 1, agent: "pi", session: "pi-7", at: AT, cwd: "/p", socket: "/s", text: "t", ...(over as object) });
	if (!r.ok) throw new Error(r.error.message);
	return r.value;
};

// ── The fixtures shared with the Lua side (tests/fixtures/replies-v1.json) ──

type Fixtures = Readonly<{
	valid: ReadonlyArray<Readonly<{ name: string; file: string; record: unknown }>>;
	invalid: ReadonlyArray<Readonly<{ name: string; record: unknown }>>;
	names: ReadonlyArray<Readonly<{ file: string; session: string | null; at?: number }>>;
}>;

const parseFixtures = (raw: unknown): Fixtures => {
	if (!isRecord(raw) || !Array.isArray(raw.valid) || !Array.isArray(raw.invalid) || !Array.isArray(raw.names)) {
		throw new Error("replies-v1.json: expected valid, invalid and names arrays");
	}
	return raw as Fixtures; // this repo's own test data, its shape checked above
};

const fixtures = parseFixtures(JSON.parse(readFileSync(join(import.meta.dir, "..", "fixtures", "replies-v1.json"), "utf8")));

describe("the shared reply fixtures", () => {
	for (const c of fixtures.valid) {
		it(`accepts ${c.name}, keeping every field`, () => {
			const r = replyOf(c.record);
			if (!r.ok) throw new Error(r.error.message);
			const value: unknown = r.value;
			expect(value).toEqual(c.record);
		});
		it(`names ${c.name} as the fixture does`, () => {
			const r = replyOf(c.record);
			const nonce = c.file.split(".").at(-2) ?? "";
			expect(r.ok && fileName(r.value, nonce)).toBe(c.file);
		});
	}
	for (const c of fixtures.invalid) {
		it(`refuses ${c.name}`, () => {
			expect(replyOf(c.record).ok).toBe(false);
		});
	}
	for (const c of fixtures.names) {
		it(`reads the file name ${c.file}`, () => {
			expect(nameInfo(c.file)).toEqual(c.session === null ? null : { session: c.session, at: c.at ?? 0 });
		});
	}
});

describe("replyOf", () => {
	it("drops fields outside the contract", () => {
		const r = replyOf({ v: 1, agent: "pi", session: "pi-7", at: AT, cwd: "/p", socket: "/s", text: "t", secret: "x" });
		expect(r.ok && "secret" in r.value).toBe(false);
	});

	it("holds text and prompt to their byte limits, not their lengths", () => {
		const wide = "漢".repeat(Math.floor(MAX_TEXT_BYTES / 3) + 1); // under the limit in characters, over it in bytes
		expect(replyOf({ v: 1, agent: "pi", session: "pi-7", at: AT, cwd: "/p", socket: "/s", text: wide }).ok).toBe(false);
		const prompt = "x".repeat(MAX_PROMPT_BYTES + 1);
		expect(replyOf({ v: 1, agent: "pi", session: "pi-7", at: AT, cwd: "/p", socket: "/s", text: "t", prompt }).ok).toBe(false);
		expect(replyOf({ v: 1, agent: "pi", session: "pi-7", at: AT, cwd: "/p", socket: "/s", text: "t", prompt: prompt.slice(1) }).ok).toBe(true);
	});

	it("takes a time only when its file name can carry it: exactly 13 digits", () => {
		for (const at of [1, 999_999_999_999, 10_000_000_000_000, 1.5e12 + 0.5]) expect(isEpochMs(at)).toBe(false);
		for (const at of [1_000_000_000_000, AT, 9_999_999_999_999]) {
			expect(isEpochMs(at)).toBe(true);
			expect(nameInfo(fileName(reply({ at }), "n"))?.at).toBe(at); // every time a reply can have, its name carries
		}
	});

	it("never throws, and what it accepts it accepts again", () => {
		const next = rng(7);
		const atoms: unknown[] = [null, 0, -1, 1.5, "", "x", "/abs", [], {}, [1], true, "%3", "pi", "claude", 1, 2 ** 60];
		const keys = ["v", "agent", "session", "at", "cwd", "text", "prompt", "socket", "tmuxPane", "nvim", "pids", "aborted", "truncated"];
		for (let i = 0; i < 2000; i++) {
			const record: Record<string, unknown> = {};
			for (const k of keys) if (next() < 0.6) record[k] = atoms[Math.floor(next() * atoms.length)];
			const r = replyOf(record);
			if (r.ok) expect(replyOf(JSON.parse(JSON.stringify(r.value)))).toEqual(r); // round trip through the file
		}
	});
});

describe("fileName and nameInfo", () => {
	it("round-trip: a reply's file name carries its session and time back", () => {
		const next = rng(5);
		const chars = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-";
		for (let i = 0; i < 500; i++) {
			const len = 1 + Math.floor(next() * 128);
			const session = Array.from({ length: len }, () => chars.charAt(Math.floor(next() * chars.length))).join("");
			const at = 1_000_000_000_000 + Math.floor(next() * 8_999_999_999_999);
			const nonce = Math.floor(next() * 36 ** 6).toString(36) || "0";
			expect(nameInfo(fileName(reply({ session, at }), nonce))).toEqual({ session, at });
		}
	});
});

describe("truncateUtf8", () => {
	it("never splits a character, and keeps as much as fits", () => {
		const next = rng(11);
		const alphabet = ["a", "æ", "漢", "✓", "😀", "\n"];
		for (let i = 0; i < 500; i++) {
			let s = "";
			const n = Math.floor(next() * 40);
			for (let j = 0; j < n; j++) s += alphabet[Math.floor(next() * alphabet.length)];
			const max = Math.floor(next() * 60);
			const { text, cut } = truncateUtf8(s, max);
			expect(bytes(text)).toBeLessThanOrEqual(max);
			expect(s.startsWith(text)).toBe(true);
			expect(text).not.toMatch(/[\uD800-\uDBFF]$/); // no lone high surrogate at the cut
			expect(cut).toBe(text !== s);
			if (cut) {
				const following = [...s.slice(text.length)][0] ?? "";
				expect(bytes(text) + bytes(following)).toBeGreaterThan(max); // the next character would not have fit
			}
			expect(truncateUtf8(text, max)).toEqual({ text, cut: false }); // idempotent
		}
	});
});

describe("buildReply", () => {
	const draft = { agent: "pi" as const, session: "pi-7", at: AT, cwd: "/p", socket: "/s", text: "answer" };

	it("builds a reply with no truncated flag when nothing was cut", () => {
		const r = buildReply({ ...draft, prompt: "q" });
		if (!r.ok) throw new Error(r.error.message);
		const value: unknown = r.value;
		expect(value).toEqual({ v: 1, ...draft, prompt: "q" });
	});

	it("cuts an oversized answer or prompt and says so", () => {
		const long = buildReply({ ...draft, text: "y".repeat(MAX_TEXT_BYTES + 10) });
		expect(long.ok && bytes(long.value.text)).toBe(MAX_TEXT_BYTES);
		expect(long.ok && long.value.truncated).toBe(true);
		const asked = buildReply({ ...draft, prompt: "q".repeat(MAX_PROMPT_BYTES + 1) });
		expect(asked.ok && asked.value.truncated).toBe(true);
	});

	it("refuses what no cutting can repair", () => {
		expect(buildReply({ ...draft, text: "  " }).ok).toBe(false);
		expect(buildReply({ ...draft, at: 1 }).ok).toBe(false);
	});

	it("cannot be given a draft that mixes the agents' fields", () => {
		const { socket: _, ...noSocket } = draft;
		// @ts-expect-error a pi draft without its socket is not a ReplyDraft
		const piWithoutSocket: ReplyDraft = noSocket;
		// @ts-expect-error a claude draft cannot carry a socket
		const claudeWithSocket: ReplyDraft = { agent: "claude", session: "c", at: AT, cwd: "/p", text: "t", socket: "/s" };
		// @ts-expect-error a pi draft cannot carry pids
		const piWithPids: ReplyDraft = { ...draft, pids: [1] };
		for (const d of [piWithoutSocket, claudeWithSocket, piWithPids]) expect(buildReply(d).ok).toBe(false); // and at run time too
	});
});

describe("stalePrompts", () => {
	const now = AT + 10 * PROMPT_MAX_AGE_MS;

	it("chooses saved questions past their age, and nothing else", () => {
		const next = rng(17);
		const names = ["claude-a.prompt", "claude-b.prompt", "pi-7.prompt", "nvim-1.json", "pi-7.sock", ".claude-a.prompt.tmp", "bad.name.prompt"];
		for (let i = 0; i < 300; i++) {
			const files = names.map((name) => ({ name, mtimeMs: now - Math.floor(next() * 2 * PROMPT_MAX_AGE_MS) }));
			const stale = stalePrompts(files, now);
			for (const f of files) {
				const isQuestion = /^[A-Za-z0-9_-]+\.prompt$/.test(f.name);
				expect(stale.includes(f.name)).toBe(isQuestion && now - f.mtimeMs > PROMPT_MAX_AGE_MS);
			}
		}
	});
});

describe("lastTurn", () => {
	const user = (content: unknown) => ({ role: "user", content, timestamp: 1 });
	const assistant = (content: unknown) => ({ role: "assistant", content });
	const text = (t: string) => ({ type: "text", text: t });

	it("pairs the final answer with the question that started it", () => {
		const messages = [
			user("first"),
			assistant([text("first answer")]),
			user([text("Explain this"), { type: "image", data: "", mimeType: "image/png" }]),
			assistant([{ type: "thinking", thinking: "hm" }, { type: "toolCall", id: "1", name: "read", arguments: {} }]),
			{ role: "toolResult", toolCallId: "1", content: [text("file")] },
			assistant([text("It parses"), text("the header.")]),
		];
		expect(lastTurn(messages)).toEqual({ prompt: "Explain this", text: "It parses\n\nthe header." });
	});

	it("skips an answer with no text, and entries that are not messages", () => {
		const messages = [user("q"), assistant([text("real")]), { role: "custom", content: "x" }, assistant([text("  ")])];
		expect(lastTurn(messages)).toEqual({ prompt: "q", text: "real" });
	});

	it("has no answer when the assistant never wrote text", () => {
		expect(lastTurn([user("q"), assistant([{ type: "toolCall" }])])).toEqual({});
		expect(lastTurn([])).toEqual({});
		expect(lastTurn([null, 3, "x"])).toEqual({});
	});

	it("has an answer without a prompt when no user message precedes it", () => {
		expect(lastTurn([assistant("hello")])).toEqual({ text: "hello" });
	});
});

describe("toPrune", () => {
	const name = (session: string, at: number, nonce: string) => `${session}.${at}.${nonce}.json`;

	it("keeps the newest of a session, never touching another's files or anything else", () => {
		const next = rng(3);
		for (let i = 0; i < 200; i++) {
			const files: string[] = [];
			const n = Math.floor(next() * 40);
			for (let j = 0; j < n; j++) {
				const session = next() < 0.6 ? "pi-7" : "claude-s";
				files.push(name(session, 1_765_190_000_000 + Math.floor(next() * 1000), Math.floor(next() * 1e6).toString(36) || "0"));
			}
			files.push(".pi-7.1765190000000.a.json.tmp", "nvim-4242.json");
			const keep = Math.floor(next() * 25);
			const pruned = toPrune(files, "pi-7", keep);
			const mine = files.filter((f) => nameInfo(f)?.session === "pi-7");
			expect(pruned.length).toBe(Math.max(0, mine.length - keep));
			expect(pruned.every((f) => nameInfo(f)?.session === "pi-7")).toBe(true);
			const kept = mine.filter((f) => !pruned.includes(f));
			const oldestKept = Math.min(...kept.map((f) => nameInfo(f)?.at ?? 0));
			expect(pruned.every((f) => (nameInfo(f)?.at ?? 0) <= oldestKept)).toBe(true);
			expect(toPrune(kept, "pi-7", keep)).toEqual([]); // idempotent: once pruned, nothing more goes
		}
	});
});

describe("listenerPid", () => {
	it("reads a Neovim listener registration and nothing else", () => {
		expect(listenerPid({ v: 1, agent: "nvim", pid: 4242, cwd: "/p" })).toBe(4242);
		expect(listenerPid({ v: 1, agent: "pi", pid: 4242 })).toBeNull();
		expect(listenerPid({ agent: "nvim", pid: "4242" })).toBeNull();
		expect(listenerPid(null)).toBeNull();
	});
});
