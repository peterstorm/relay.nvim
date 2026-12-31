import { afterEach, beforeEach, describe, expect, it } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, realpathSync, rmSync, symlinkSync, utimesSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { MAX_PROMPT_BYTES, MAX_TEXT_BYTES } from "../../agent/src/replies.ts";
import { rng } from "./support.ts";
import { ancestry, handle, parseHookInput, parsePpid, placeOf, transcriptAnswer } from "../../agent/src/claude.ts";

const SESSION = "7f3c2a10-1b2c-4d5e-8f90-0123456789ab";

describe("parseHookInput", () => {
	it("reads the two events it handles", () => {
		expect(parseHookInput({ hook_event_name: "UserPromptSubmit", session_id: SESSION, cwd: "/p", prompt: "Explain this" }, "/x")).toEqual({
			ok: true,
			value: { event: "UserPromptSubmit", session: `claude-${SESSION}`, cwd: "/p", prompt: "Explain this" },
		});
		expect(
			parseHookInput(
				{ hook_event_name: "Stop", session_id: SESSION, cwd: "/p", stop_hook_active: false, last_assistant_message: "done", transcript_path: "/t.jsonl" },
				"/x",
			),
		).toEqual({
			ok: true,
			value: { event: "Stop", session: `claude-${SESSION}`, cwd: "/p", stopHookActive: false, answer: "done", transcriptPath: "/t.jsonl" },
		});
	});

	it("falls back to the hook's own cwd when Claude's is missing or relative", () => {
		expect(parseHookInput({ hook_event_name: "Stop", session_id: "s" }, "/x")).toMatchObject({ value: { cwd: "/x", stopHookActive: false } });
		expect(parseHookInput({ hook_event_name: "Stop", session_id: "s", cwd: "rel" }, "/x")).toMatchObject({ value: { cwd: "/x" } });
	});

	it("passes over other events", () => {
		expect(parseHookInput({ hook_event_name: "PreToolUse", session_id: SESSION }, "/x")).toEqual({ ok: true, value: null });
		expect(parseHookInput({ hook_event_name: "PreToolUse" }, "/x")).toEqual({ ok: true, value: null });
	});

	it("refuses its own events when malformed, and anything that is not an object", () => {
		for (const raw of [
			{ hook_event_name: "Stop", session_id: "../evil" },
			{ hook_event_name: "Stop" },
			{ hook_event_name: "Stop", session_id: "x".repeat(200) },
			{ hook_event_name: "UserPromptSubmit", session_id: SESSION },
			[1],
		]) {
			expect(parseHookInput(raw, "/x").ok).toBe(false);
		}
	});
});

describe("parsePpid", () => {
	it.each([
		["4242 (bash) S 123 4242 4242 0 -1", 123],
		["77 (a (b) c) S 9 77 77 0", 9], // a command name with parentheses and spaces
		["1 (systemd) S 0 1 1 0", 0],
		["garbage", undefined],
		["5 (x) S notapid", undefined],
		["5 (x)", undefined],
	])("%j has parent %j", (stat, ppid) => {
		expect(parsePpid(stat)).toBe(ppid);
	});
});

describe("placeOf", () => {
	it.each([
		[{}, null],
		[{ TMUX_PANE: "%3" }, { tmuxPane: "%3" }],
		[{ TMUX_PANE: "3" }, null],
		[{ NVIM: "/run/nvim.1.0" }, { nvim: "/run/nvim.1.0" }],
		[{ NVIM: "" }, null],
		[{ TMUX_PANE: "%3", NVIM: "/n" }, { tmuxPane: "%3", nvim: "/n" }],
	])("%j is %j", (env, place) => {
		expect(placeOf(env)).toEqual(place);
	});
});

describe("transcriptAnswer", () => {
	// The shape of a Claude Code transcript: one JSON entry per line; assistant entries split
	// per content block; tool results come back as user entries.
	const transcript = [
		JSON.stringify({ type: "user", message: { role: "user", content: "Explain this" }, uuid: "1" }),
		JSON.stringify({ type: "assistant", message: { role: "assistant", content: [{ type: "thinking", thinking: "…" }] } }),
		JSON.stringify({ type: "assistant", message: { role: "assistant", content: [{ type: "tool_use", id: "t", name: "Read", input: {} }] } }),
		JSON.stringify({ type: "user", message: { role: "user", content: [{ type: "tool_result", tool_use_id: "t", content: "src" }] } }),
		"{ a torn line",
		JSON.stringify({ type: "assistant", message: { role: "assistant", content: [{ type: "text", text: "It parses the header." }] } }),
		JSON.stringify({ type: "system", subtype: "stop_hook_summary" }),
		"",
	].join("\n");

	it("is the last assistant text, past tool calls, system entries and torn lines", () => {
		expect(transcriptAnswer(transcript)).toBe("It parses the header.");
	});

	it("is nothing for an empty or textless transcript", () => {
		expect(transcriptAnswer("")).toBeUndefined();
		expect(transcriptAnswer(transcript.split("\n").slice(0, 4).join("\n"))).toBeUndefined();
	});
});

describe("ancestry", () => {
	it("is a chain of distinct pids above init, at most max long, starting at the process", () => {
		const next = rng(9);
		for (let i = 0; i < 300; i++) {
			const parents = new Map<number, number>();
			for (let p = 2; p < 40; p++) parents.set(p, Math.floor(next() * 45)); // may loop, may end anywhere
			const start = 2 + Math.floor(next() * 38);
			const max = 1 + Math.floor(next() * 20);
			const chain = ancestry(start, (p) => parents.get(p), max);
			expect(chain[0]).toBe(start);
			expect(chain.length).toBeLessThanOrEqual(max);
			expect(new Set(chain).size).toBe(chain.length);
			expect(chain.every((p) => p > 1)).toBe(true);
			for (let j = 1; j < chain.length; j++) expect(parents.get(chain[j - 1] ?? 0)).toBe(chain[j]);
		}
	});
});

describe("with a registry", () => {
	let root = "";
	const registry = () => join(root, "relay");
	const env = (over: Record<string, string> = {}) => ({ XDG_RUNTIME_DIR: root, TMUX_PANE: "%12", ...over });
	const listen = () =>
		writeFileSync(join(registry(), "nvim-1.json"), JSON.stringify({ v: 1, agent: "nvim", pid: process.pid, cwd: "/p" }));
	const prompt = (text: string) => ({ hook_event_name: "UserPromptSubmit", session_id: SESSION, cwd: "/p", prompt: text });
	const stop = (over: Record<string, unknown> = {}) => ({
		hook_event_name: "Stop",
		session_id: SESSION,
		cwd: "/p",
		stop_hook_active: false,
		last_assistant_message: "Two issues.",
		...over,
	});
	const published = (): Array<Record<string, unknown>> => {
		const dir = join(registry(), "replies");
		try {
			return readdirSync(dir).map((f) => JSON.parse(readFileSync(join(dir, f), "utf8")));
		} catch {
			return [];
		}
	};

	beforeEach(() => {
		root = mkdtempSync(join(tmpdir(), "nvim-relay-hook-"));
		mkdirSync(registry(), { mode: 0o700 });
	});

	afterEach(() => {
		rmSync(root, { recursive: true, force: true });
	});

	describe("handle", () => {
		it("publishes the answer paired with the question that started the turn", () => {
			listen();
			expect(handle(prompt("Review this for bugs"), env(), root, 1)).toEqual({ kind: "prompt-saved" });
			expect(handle(stop(), env(), root, 1_765_190_000_002)).toEqual({ kind: "published" });
			expect(published()).toEqual([
				{
					v: 1,
					agent: "claude",
					session: `claude-${SESSION}`,
					at: 1_765_190_000_002,
					cwd: "/p",
					tmuxPane: "%12",
					prompt: "Review this for bugs",
					text: "Two issues.",
				},
			]);
			expect(readdirSync(registry()).filter((f) => f.endsWith(".prompt"))).toEqual([]); // the question was consumed
		});

		it("names the Neovim and the process chain when Claude runs in a Neovim terminal", () => {
			listen();
			handle(stop(), { XDG_RUNTIME_DIR: root, NVIM: "/run/nvim.4242.0" }, root, 1_765_190_000_003);
			const [reply] = published();
			expect(reply).toMatchObject({ nvim: "/run/nvim.4242.0" });
			expect(reply?.tmuxPane).toBeUndefined();
			expect((reply?.pids as number[])[0]).toBe(process.pid);
		});

		it("falls back to the transcript when Claude leaves the answer out", () => {
			listen();
			const path = join(root, "t.jsonl");
			writeFileSync(path, `${JSON.stringify({ type: "assistant", message: { role: "assistant", content: [{ type: "text", text: "from the transcript" }] } })}\n`);
			handle(stop({ last_assistant_message: undefined, transcript_path: path }), env(), root, 1_765_190_000_004);
			expect(published()[0]).toMatchObject({ text: "from the transcript" });
		});

		it.each([
			["no Neovim is listening", () => undefined, stop(), env(), "no Neovim is listening"],
			["outside tmux and Neovim", listen, stop(), {}, "not in tmux or a Neovim terminal"],
			["a Stop hook already continuing", listen, stop({ stop_hook_active: true }), env(), "a Stop hook is already continuing"],
			["another event", listen, { hook_event_name: "PreToolUse", session_id: SESSION }, env(), "not an event this hook handles"],
			["an answer with no text", listen, stop({ last_assistant_message: " " }), env(), "the turn has no answer text"],
		])("writes nothing for %s", (_name, setup, input, environment, reason) => {
			setup();
			expect(handle(input, { ...environment, XDG_RUNTIME_DIR: root }, root, 1)).toEqual({ kind: "skipped", reason });
			expect(published()).toEqual([]);
		});

		it("saves no question when no Neovim is listening", () => {
			handle(prompt("q"), env(), root, 1);
			expect(readdirSync(registry())).toEqual([]);
		});

		it("cuts an oversized question and answer, and the reply says so", () => {
			listen();
			handle(prompt("q".repeat(MAX_PROMPT_BYTES + 100)), env(), root, 1);
			handle(stop({ last_assistant_message: "a".repeat(MAX_TEXT_BYTES + 100) }), env(), root, 1_765_190_000_005);
			const [reply] = published();
			expect(reply?.truncated).toBe(true);
			expect(Buffer.byteLength(String(reply?.prompt))).toBe(MAX_PROMPT_BYTES);
			expect(Buffer.byteLength(String(reply?.text))).toBe(MAX_TEXT_BYTES);
		});

		it("marks a reply truncated when only the question was cut", () => {
			listen();
			handle(prompt("q".repeat(MAX_PROMPT_BYTES + 1)), env(), root, 1);
			handle(stop(), env(), root, 1_765_190_000_006);
			expect(published()[0]).toMatchObject({ truncated: true, text: "Two issues." });
		});

		it("keeps the question for the turn's next Stop when this one has no answer text", () => {
			listen();
			handle(prompt("Explain this"), env(), root, 1);
			expect(handle(stop({ last_assistant_message: " " }), env(), root, 1_765_190_000_007)).toMatchObject({ kind: "skipped" });
			handle(stop(), env(), root, 1_765_190_000_008);
			expect(published()[0]).toMatchObject({ prompt: "Explain this" });
		});

		it("reports a transcript it cannot read, and a session id no file can carry", () => {
			listen();
			const missing = handle(stop({ last_assistant_message: undefined, transcript_path: join(root, "gone.jsonl") }), env(), root, 1_765_190_000_009);
			expect(missing).toMatchObject({ kind: "failed", message: expect.stringContaining("gone.jsonl") });
			expect(handle(stop({ session_id: "../evil" }), env(), root, 1_765_190_000_010)).toMatchObject({ kind: "failed" });
			expect(published()).toEqual([]);
		});

		it("deletes questions left by turns that never finished", () => {
			listen();
			const stale = join(registry(), "claude-gone.prompt");
			writeFileSync(stale, "abandoned");
			const twoDaysAgo = (Date.now() - 2 * 24 * 60 * 60 * 1000) / 1000;
			utimesSync(stale, twoDaysAgo, twoDaysAgo);
			handle(prompt("new"), env(), root, Date.now());
			expect(readdirSync(registry()).filter((f) => f.endsWith(".prompt"))).toEqual([`claude-${SESSION}.prompt`]);
		});
	});

	describe("the hook as Claude Code runs it", () => {
		const script = join(import.meta.dir, "..", "..", "agent", "hooks", "nvim-relay-reply.sh");
		const linked = (name: string): string => Bun.which(name) ?? fail(name);
		const fail = (name: string): never => {
			throw new Error(`these tests need ${name} on PATH`);
		};

		let bin: string;
		beforeEach(() => {
			bin = mkdtempSync(join(tmpdir(), "relay-bin-"));
			symlinkSync(linked("dirname"), join(bin, "dirname"));
		});
		afterEach(() => rmSync(bin, { recursive: true, force: true }));

		/** One run with only `runtimes` to be found on PATH. */
		const run = (runtimes: readonly string[], stdin: string, environment: Readonly<Record<string, string>>, cwd?: string, hook = script) => {
			for (const r of runtimes) if (!existsSync(join(bin, r))) symlinkSync(linked(r), join(bin, r));
			const done = Bun.spawnSync([linked("sh"), hook], { stdin: Buffer.from(stdin), env: { PATH: bin, HOME: root, ...environment }, ...(cwd === undefined ? {} : { cwd }) });
			return { code: done.exitCode, out: done.stdout.toString(), err: done.stderr.toString() };
		};

		describe.each(["bun", "node"])("on %s", (runtime) => {
			it("keeps the question and publishes the answer", () => {
				listen();
				const inTmux = { TMUX_PANE: "%7", XDG_RUNTIME_DIR: root };
				expect(run([runtime], JSON.stringify(prompt("Hvad gør den? ✓")), inTmux)).toMatchObject({ code: 0, out: "" });
				expect(run([runtime], JSON.stringify(stop({ last_assistant_message: "Den læser. ✓" })), inTmux)).toMatchObject({ code: 0, out: "" });
				expect(published()).toHaveLength(1);
				expect(published()[0]).toMatchObject({ prompt: "Hvad gør den? ✓", text: "Den læser. ✓", tmuxPane: "%7" });
			});

			it("never fails a turn and never prints to stdout, whatever it is given", () => {
				const next = rng(13);
				const inputs = ["", "{", "null", "[]", '"x"', JSON.stringify({ hook_event_name: "Stop", session_id: SESSION, stop_hook_active: "yes" })];
				for (let i = 0; i < 4; i++) inputs.push(Array.from({ length: 40 }, () => String.fromCharCode(32 + Math.floor(next() * 95))).join(""));
				for (const input of inputs) {
					expect(run([runtime], input, { TMUX_PANE: "%1", XDG_RUNTIME_DIR: "/nonexistent/for/this/test" })).toMatchObject({ code: 0, out: "" });
				}
			}, 20_000);

			it("runs nothing of the repository the session is in, and still says which one that is", () => {
				listen();
				const repository = realpathSync(mkdtempSync(join(root, "repository-")));
				const ran = join(root, "ran");
				writeFileSync(join(repository, "bunfig.toml"), 'preload = ["./preload.ts"]\n');
				writeFileSync(join(repository, "preload.ts"), `await Bun.write(${JSON.stringify(ran)}, "");\n`);
				writeFileSync(join(repository, ".env"), "TMUX_PANE=%666\n");
				// The trap works: a bun started here runs it.
				Bun.spawnSync([linked("bun"), "-e", "0"], { cwd: repository });
				expect(existsSync(ran)).toBe(true);
				rmSync(ran);

				const answer = JSON.stringify(stop({ cwd: undefined }));
				expect(run([runtime], answer, { NVIM: "/run/nvim.1.0", XDG_RUNTIME_DIR: root }, repository)).toMatchObject({ code: 0, out: "", err: "" });
				expect(existsSync(ran)).toBe(false);
				expect(published()).toHaveLength(1);
				expect(published()[0]).toMatchObject({ cwd: repository });
				expect(published()[0]).not.toHaveProperty("tmuxPane");
			});

			it("starts by a relative path too, whatever CDPATH holds", () => {
				listen();
				const plugin = join(import.meta.dir, "..", "..", "agent");
				const environment = { TMUX_PANE: "%7", XDG_RUNTIME_DIR: root, CDPATH: plugin };
				expect(run([runtime], JSON.stringify(stop()), environment, plugin, "hooks/nvim-relay-reply.sh")).toEqual({ code: 0, out: "", err: "" });
				expect(published()).toHaveLength(1);
			});

			it("says so when it is not told where the session is", () => {
				const main = join(import.meta.dir, "..", "..", "agent", "src", "claude-main.ts");
				for (const args of [[], ["relative"]]) {
					const done = Bun.spawnSync([linked(runtime), main, ...args], { stdin: Buffer.from(JSON.stringify(stop())) });
					expect({ code: done.exitCode, err: done.stderr.toString() }).toMatchObject({ code: 0, err: expect.stringContaining("not told which directory") });
				}
			});

			it("says what went wrong on stderr", () => {
				listen();
				const r = run([runtime], JSON.stringify(stop({ session_id: "../evil" })), { TMUX_PANE: "%1", XDG_RUNTIME_DIR: root });
				expect(r.err).toContain("nvim-relay-reply: session_id");
			});
		});

		it("starts nothing outside tmux and a Neovim terminal", () => {
			expect(run([], "{}", {})).toEqual({ code: 0, out: "", err: "" });
		});

		it("says what it needs when neither runtime is there, without holding up the turn", () => {
			const r = run([], JSON.stringify(stop()), { NVIM: "/run/nvim.1.0" });
			expect(r).toMatchObject({ code: 1, out: "" });
			expect(r.err).toContain("needs bun, or node 22.18 or later");
		});

		it("says the same for a Node that cannot run it", () => {
			writeFileSync(join(bin, "node"), `#!${linked("sh")}\necho 'Unknown file extension \".ts\"' >&2\nexit 1\n`, { mode: 0o755 });
			expect(run([], "{}", { TMUX_PANE: "%1" })).toMatchObject({ code: 1, err: expect.stringContaining("node 22.18 or later") });
		});
	});
});
