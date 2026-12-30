// The reply store against a real temporary registry directory.
import { afterEach, beforeEach, describe, expect, it } from "bun:test";
import { chmodSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, utimesSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { replyOf, type Reply } from "../../agent/src/replies.ts";
import { listenerLive, nonce, processAlive, publish, savePrompt, takePrompt } from "../../agent/src/reply-store.ts";

let root = "";
const registry = () => join(root, "relay");

beforeEach(() => {
	root = mkdtempSync(join(tmpdir(), "nvim-relay-store-"));
	mkdirSync(registry(), { mode: 0o700 });
});

afterEach(() => {
	rmSync(root, { recursive: true, force: true });
});

const listen = (pid: number): void =>
	writeFileSync(join(registry(), `nvim-${pid}.json`), JSON.stringify({ v: 1, agent: "nvim", pid, cwd: "/p" }));

const reply = (at: number, session = "pi-7"): Reply => {
	const r = replyOf({ v: 1, agent: "pi", session, at, cwd: "/p", socket: "/s", text: `answer ${at}` });
	if (!r.ok) throw new Error(r.error.message);
	return r.value;
};

const replies = (): string[] => readdirSync(join(registry(), "replies")).sort();

describe("listenerLive", () => {
	it("sees a live Neovim, and not a dead one, a stray file or a missing registry", () => {
		expect(listenerLive(registry())).toBe(false);
		writeFileSync(join(registry(), "nvim-1.json"), "{not json");
		writeFileSync(join(registry(), "pi-1.json"), JSON.stringify({ v: 1, agent: "pi", pid: process.pid }));
		expect(listenerLive(registry())).toBe(false);
		listen(4242);
		expect(listenerLive(registry(), () => false)).toBe(false);
		expect(listenerLive(registry(), (pid) => pid === 4242)).toBe(true);
		expect(listenerLive(join(registry(), "missing"))).toBe(false);
	});

	it("checks real processes by default", () => {
		expect(processAlive(process.pid)).toBe(true);
		expect(processAlive(2 ** 22 + 12345)).toBe(false);
	});
});

describe("publish", () => {
	it("writes nothing when no Neovim is listening", () => {
		expect(publish(registry(), reply(1_765_190_000_000))).toEqual({ ok: true, value: "no-listener" });
		expect(readdirSync(registry())).toEqual([]);
	});

	it("writes the reply whole, privately, under its file name", () => {
		listen(process.pid);
		const r = reply(1_765_190_000_000);
		expect(publish(registry(), r)).toEqual({ ok: true, value: "written" });
		const [file = ""] = replies();
		expect(file).toMatch(/^pi-7\.1765190000000\.[a-z0-9]{8}\.json$/);
		expect(JSON.parse(readFileSync(join(registry(), "replies", file), "utf8"))).toEqual({ ...r });
	});

	it("keeps the newest 20 of its own session and leaves others alone", () => {
		listen(process.pid);
		publish(registry(), reply(1_765_100_000_000, "claude-s"));
		for (let i = 0; i < 25; i++) publish(registry(), reply(1_765_190_000_000 + i));
		const mine = replies().filter((f) => f.startsWith("pi-7."));
		expect(mine.length).toBe(20);
		expect(mine[0]).toStartWith("pi-7.1765190000005.");
		expect(replies().filter((f) => f.startsWith("claude-s.")).length).toBe(1);
	});

	it("refuses a replies directory other users can read", () => {
		listen(process.pid);
		mkdirSync(join(registry(), "replies"));
		chmodSync(join(registry(), "replies"), 0o755);
		expect(publish(registry(), reply(1_765_190_000_000)).ok).toBe(false);
		expect(replies()).toEqual([]);
	});

	it("refuses a registry other users can read", () => {
		listen(process.pid);
		chmodSync(registry(), 0o755);
		expect(publish(registry(), reply(1_765_190_000_000))).toMatchObject({ ok: false, error: { kind: "not-private" } });
		expect(replies()).toEqual([]);
	});

	it("returns a filesystem failure instead of throwing it", () => {
		listen(process.pid);
		writeFileSync(join(registry(), "replies"), "a file where the directory should be");
		expect(publish(registry(), reply(1_765_190_000_000))).toMatchObject({ ok: false, error: { kind: "io" } });
	});
});

describe("savePrompt and takePrompt", () => {
	it("keep a session's question until it is taken, once", () => {
		expect(savePrompt(registry(), "claude-s", "Explain this")).toEqual({ ok: true, value: null });
		expect(savePrompt(registry(), "claude-t", "other session")).toEqual({ ok: true, value: null });
		expect(takePrompt(registry(), "claude-s")).toBe("Explain this");
		expect(takePrompt(registry(), "claude-s")).toBeUndefined();
		expect(takePrompt(registry(), "claude-t")).toBe("other session");
	});

	it("refuse a registry other users can read", () => {
		chmodSync(registry(), 0o755);
		expect(savePrompt(registry(), "claude-s", "q")).toMatchObject({ ok: false, error: { kind: "not-private" } });
		expect(readdirSync(registry())).toEqual([]);
	});

	it("delete questions whose turn never finished, and nothing else", () => {
		const old = (Date.now() - 2 * 24 * 60 * 60 * 1000) / 1000;
		for (const f of ["claude-gone.prompt", "nvim-1.json"]) {
			writeFileSync(join(registry(), f), "x");
			utimesSync(join(registry(), f), old, old);
		}
		writeFileSync(join(registry(), "claude-recent.prompt"), "still running");
		expect(savePrompt(registry(), "claude-s", "q").ok).toBe(true);
		expect(readdirSync(registry()).sort()).toEqual(["claude-recent.prompt", "claude-s.prompt", "nvim-1.json"]);
	});
});

describe("nonce", () => {
	it("fits the file-name alphabet", () => {
		for (let i = 0; i < 100; i++) expect(nonce()).toMatch(/^[a-z0-9]{8}$/);
	});
});
