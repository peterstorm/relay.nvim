// The extension shell against a stub Pi API: lifecycle, registration, and the session port.
import { afterEach, beforeEach, describe, expect, it, jest } from "bun:test";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { connect } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import type { ExtensionAPI, ExtensionContext } from "@earendil-works/pi-coding-agent";
import nvimRelay, { sessionDelivery, STATUS_KEY, STATUS_MS } from "../../agent/src/pi.ts";
import { privateDir } from "../../agent/src/protocol.ts";
import { recordSends, relayRequest } from "./support.ts";

type Handler = (event: unknown, ctx: ExtensionContext) => unknown;

let runtime = "";
const savedXdg = process.env.XDG_RUNTIME_DIR;
const savedPane = process.env.TMUX_PANE;

beforeEach(() => {
	runtime = mkdtempSync(join(tmpdir(), "nvim-relay-rt-"));
	process.env.XDG_RUNTIME_DIR = runtime;
	process.env.TMUX_PANE = "%7";
});

afterEach(() => {
	jest.useRealTimers();
	if (existsSync(relayDir())) chmodSync(relayDir(), 0o700);
	rmSync(runtime, { recursive: true, force: true });
	if (savedXdg === undefined) delete process.env.XDG_RUNTIME_DIR;
	else process.env.XDG_RUNTIME_DIR = savedXdg;
	if (savedPane === undefined) delete process.env.TMUX_PANE;
	else process.env.TMUX_PANE = savedPane;
});

const relayDir = () => join(runtime, "relay");
const registrationPath = () => join(relayDir(), `pi-${process.pid}.json`);
const socketPath = () => join(relayDir(), `pi-${process.pid}.sock`);

type CtxOptions = Readonly<{ mode?: ExtensionContext["mode"]; idle?: boolean }>;

/** A stub session context that records what the extension does to it. */
const session = (options: CtxOptions = {}) => {
	const pasted: string[] = [];
	const notices: string[] = [];
	const statuses: Array<readonly [string, string | undefined]> = [];
	const ctx = {
		mode: options.mode ?? "tui",
		cwd: "/home/u/proj",
		isIdle: () => options.idle ?? true,
		ui: {
			pasteToEditor: (text: string) => pasted.push(text),
			notify: (message: string) => notices.push(message),
			setStatus: (key: string, text: string | undefined) => statuses.push([key, text]),
		},
	} as unknown as ExtensionContext;
	return { ctx, pasted, notices, statuses };
};

/** A stub Pi API with the extension loaded; `fire` runs a handler with a session context. */
function harness(options: CtxOptions & Readonly<{ name?: string }> = {}) {
	const handlers = new Map<string, Handler>();
	const sends = recordSends();
	let name = options.name;
	const pi = {
		on: (event: string, handler: Handler) => {
			handlers.set(event, handler);
			return () => handlers.delete(event);
		},
		sendUserMessage: sends.sendUserMessage,
		getSessionName: () => name,
	} as unknown as ExtensionAPI;
	const main = session(options);
	nvimRelay(pi);
	const fire = async (event: string, ctx: ExtensionContext = main.ctx, payload: object = {}) => {
		await handlers.get(event)?.({ type: event, ...payload }, ctx);
	};
	return { ...main, fire, sent: sends.sent, rename: (n: string) => (name = n) };
}

const ask = (line: string): Promise<string> =>
	new Promise((resolve, reject) => {
		const socket = connect(socketPath());
		let received = "";
		socket.on("data", (c) => (received += c.toString()));
		socket.on("end", () => resolve(received));
		socket.on("error", reject);
		socket.write(`${line}\n`);
	});

const draft = (id: string, text = "src/a.ts:3") => JSON.stringify({ v: 1, id, delivery: "draft", urgency: "followUp", text });

describe("nvim-relay extension", () => {
	it("registers a TUI session where Neovim looks", async () => {
		const h = harness({ name: "auth work" });
		await h.fire("session_start");
		expect(JSON.parse(readFileSync(registrationPath(), "utf8"))).toEqual({
			v: 1,
			agent: "pi",
			pid: process.pid,
			cwd: "/home/u/proj",
			socket: socketPath(),
			label: "auth work",
			tmuxPane: "%7",
		});
		await h.fire("session_shutdown");
	});

	it("pastes a draft into the editor and flashes a footer status (which renders it)", async () => {
		const h = harness();
		await h.fire("session_start");
		expect(JSON.parse(await ask(draft("d1")))).toEqual({ v: 1, id: "d1", ok: true });
		expect(h.pasted).toEqual(["src/a.ts:3"]);
		expect(h.statuses).toEqual([[STATUS_KEY, "↳ pasted from Neovim"]]);
		expect(h.sent).toEqual([]);
		await h.fire("session_shutdown");
	});

	it("clears the footer status after a while", async () => {
		const h = harness();
		await h.fire("session_start");
		jest.useFakeTimers();
		await ask(draft("d2"));
		jest.advanceTimersByTime(STATUS_MS - 1);
		expect(h.statuses).toEqual([[STATUS_KEY, "↳ pasted from Neovim"]]);
		jest.advanceTimersByTime(1);
		expect(h.statuses).toEqual([
			[STATUS_KEY, "↳ pasted from Neovim"],
			[STATUS_KEY, undefined],
		]);
		jest.useRealTimers();
		await h.fire("session_shutdown");
	});

	it("leaves the footer of a session that has since been replaced alone", async () => {
		const h = harness();
		await h.fire("session_start");
		jest.useFakeTimers();
		await ask(draft("d3"));
		jest.useRealTimers();
		const next = session();
		await h.fire("session_start", next.ctx);
		jest.useFakeTimers();
		jest.advanceTimersByTime(STATUS_MS);
		expect(h.statuses).toEqual([[STATUS_KEY, "↳ pasted from Neovim"]]);
		expect(next.statuses).toEqual([]);
		jest.useRealTimers();
		await h.fire("session_shutdown", next.ctx);
	});

	it("serves the new session after a second session_start", async () => {
		const h = harness();
		await h.fire("session_start");
		const next = session();
		await h.fire("session_start", next.ctx);
		await ask(draft("n1", "to the new session"));
		expect(next.pasted).toEqual(["to the new session"]);
		expect(h.pasted).toEqual([]);
		await h.fire("session_shutdown", next.ctx);
	});

	it.each(["print", "json", "rpc"] as const)("does not register %s runs", async (mode) => {
		const h = harness({ mode });
		await h.fire("session_start");
		expect(existsSync(registrationPath())).toBe(false);
		expect(existsSync(socketPath())).toBe(false);
	});

	it("removes socket and registration on shutdown, and shutdown twice is harmless", async () => {
		const h = harness();
		await h.fire("session_start");
		await h.fire("session_shutdown");
		await h.fire("session_shutdown");
		expect(existsSync(registrationPath())).toBe(false);
		expect(existsSync(socketPath())).toBe(false);
	});

	it("leaves nothing behind when shut down while still starting", async () => {
		const h = harness();
		const starting = h.fire("session_start");
		await h.fire("session_shutdown");
		await starting;
		expect(existsSync(registrationPath())).toBe(false);
		expect(existsSync(socketPath())).toBe(false);
	});

	it("leaves nothing behind when shut down while its server is coming up", async () => {
		const h = harness();
		const starting = h.fire("session_start");
		// Let the start get past its first check and into listen(), which waits on I/O.
		for (let i = 0; i < 5; i++) await Promise.resolve();
		await h.fire("session_shutdown");
		await starting;
		expect(existsSync(registrationPath())).toBe(false);
		expect(existsSync(socketPath())).toBe(false);
	});

	it("re-registers with the new name", async () => {
		const h = harness();
		await h.fire("session_start");
		h.rename("renamed");
		await h.fire("session_info_changed");
		expect(JSON.parse(readFileSync(registrationPath(), "utf8")).label).toBe("renamed");
		await h.fire("session_shutdown");
	});

	it("says so when the new name cannot be registered", async () => {
		if (process.getuid?.() === 0) return; // root writes anywhere
		const h = harness();
		await h.fire("session_start");
		chmodSync(relayDir(), 0o500);
		h.rename("renamed");
		await h.fire("session_info_changed");
		chmodSync(relayDir(), 0o700);
		expect(h.notices).toHaveLength(1);
		expect(h.notices[0]).toContain("could not update its registration");
		await h.fire("session_shutdown");
	});

	it("refuses to serve from a directory other users can reach", async () => {
		mkdirSync(relayDir(), { mode: 0o755 });
		chmodSync(relayDir(), 0o755);
		const h = harness();
		await h.fire("session_start");
		expect(existsSync(socketPath())).toBe(false);
		expect(h.notices[0]).toContain("accessible to other users");
	});

	it("disables itself, cleanly and audibly, when the server cannot start", async () => {
		mkdirSync(join(relayDir(), `pi-${process.pid}.sock`), { recursive: true, mode: 0o700 });
		chmodSync(relayDir(), 0o700);
		const h = harness();
		await h.fire("session_start");
		expect(h.notices).toHaveLength(1);
		expect(h.notices[0]).toContain("nvim-relay disabled");
		expect(existsSync(registrationPath())).toBe(false);
		await h.fire("session_shutdown");
	});
});

describe("nvim-relay replies", () => {
	const repliesDir = () => join(relayDir(), "replies");
	const published = (): Array<Record<string, unknown>> =>
		existsSync(repliesDir())
			? readdirSync(repliesDir())
					.sort()
					.map((f) => JSON.parse(readFileSync(join(repliesDir(), f), "utf8")))
			: [];
	const listen = () =>
		writeFileSync(join(relayDir(), "nvim-1.json"), JSON.stringify({ v: 1, agent: "nvim", pid: process.pid, cwd: "/p" }));
	const run = (answer: string, question = "Explain this") => ({
		messages: [
			{ role: "user", content: [{ type: "text", text: question }], timestamp: 1 },
			{ role: "assistant", content: [{ type: "text", text: answer }] },
		],
	});

	it("publishes a settled run's answer, with its question, for the listening Neovim", async () => {
		const h = harness();
		await h.fire("session_start");
		listen();
		await h.fire("agent_end", h.ctx, run("It parses the header."));
		expect(published()).toEqual([]); // not before the run settles
		await h.fire("agent_settled", h.ctx, { aborted: false });
		const [reply] = published();
		expect(reply).toMatchObject({
			v: 1,
			agent: "pi",
			session: `pi-${process.pid}`,
			cwd: "/home/u/proj",
			socket: socketPath(),
			tmuxPane: "%7",
			prompt: "Explain this",
			text: "It parses the header.",
		});
		expect(reply?.aborted).toBeUndefined();
		expect(h.notices).toEqual([]);
		await h.fire("session_shutdown");
	});

	it("writes nothing when no Neovim is listening", async () => {
		const h = harness();
		await h.fire("session_start");
		await h.fire("agent_end", h.ctx, run("a"));
		await h.fire("agent_settled", h.ctx, { aborted: false });
		expect(existsSync(repliesDir())).toBe(false);
		expect(h.notices).toEqual([]);
		await h.fire("session_shutdown");
	});

	it("publishes a retried run once, with its last answer", async () => {
		const h = harness();
		await h.fire("session_start");
		listen();
		await h.fire("agent_end", h.ctx, run("first try"));
		await h.fire("agent_end", h.ctx, run("after the retry"));
		await h.fire("agent_settled", h.ctx, { aborted: false });
		await h.fire("agent_settled", h.ctx, { aborted: false });
		expect(published()).toHaveLength(1);
		expect(published()[0]).toMatchObject({ text: "after the retry" });
		await h.fire("session_shutdown");
	});

	it("marks an interrupted run", async () => {
		const h = harness();
		await h.fire("session_start");
		listen();
		await h.fire("agent_end", h.ctx, run("half an answer"));
		await h.fire("agent_settled", h.ctx, { aborted: true });
		expect(published()[0]).toMatchObject({ aborted: true, text: "half an answer" });
		await h.fire("session_shutdown");
	});

	it("publishes nothing for a run with no text, or for a session it does not serve", async () => {
		const h = harness();
		await h.fire("session_start");
		listen();
		await h.fire("agent_end", h.ctx, { messages: [{ role: "assistant", content: [{ type: "toolCall" }] }] });
		await h.fire("agent_settled", h.ctx, { aborted: false });
		await h.fire("session_shutdown");
		await h.fire("agent_end", h.ctx, run("after shutdown"));
		await h.fire("agent_settled", h.ctx, { aborted: false });
		expect(published()).toEqual([]);
	});

	it("says so, and keeps serving, when the reply cannot be written", async () => {
		const h = harness();
		await h.fire("session_start");
		listen();
		mkdirSync(repliesDir(), { mode: 0o755 });
		chmodSync(repliesDir(), 0o755);
		await h.fire("agent_end", h.ctx, run("a"));
		await h.fire("agent_settled", h.ctx, { aborted: false });
		expect(h.notices).toHaveLength(1);
		expect(h.notices[0]).toContain("could not publish the reply");
		expect(JSON.parse(await ask(draft("still-serving")))).toEqual({ v: 1, id: "still-serving", ok: true });
		await h.fire("session_shutdown");
	});
});

describe("privateDir", () => {
	it("accepts a directory this user owns with no group or other access", () => {
		expect(privateDir("/d", { uid: 1000, mode: 0o40700 }, 1000)).toEqual({ ok: true, value: null });
	});

	it("refuses a directory another user owns", () => {
		expect(privateDir("/d", { uid: 0, mode: 0o40700 }, 1000)).toEqual({ ok: false, error: "/d is owned by uid 0, not 1000" });
	});

	it.each([0o750, 0o705, 0o777])("refuses mode %o", (mode) => {
		const checked = privateDir("/d", { uid: 1000, mode: 0o40000 | mode }, 1000);
		expect(checked.ok ? undefined : checked.error).toContain("accessible to other users");
	});
});

describe("sessionDelivery", () => {
	const port = (idle: boolean, live = true) => {
		const sends = recordSends();
		let announced = 0;
		const ctx = { isIdle: () => idle, ui: { pasteToEditor: () => undefined } } as unknown as ExtensionContext;
		const pi = { sendUserMessage: sends.sendUserMessage } as unknown as Pick<ExtensionAPI, "sendUserMessage">;
		const deliver = sessionDelivery(pi, () => (live ? ctx : undefined), () => announced++);
		return { deliver, sent: sends.sent, announced: () => announced };
	};

	it("announces a paste, and only a paste", () => {
		const p = port(true);
		p.deliver(relayRequest({ delivery: "draft" }));
		p.deliver(relayRequest());
		expect(p.announced()).toBe(1);
	});

	it("starts a turn when idle", () => {
		const p = port(true);
		expect(p.deliver(relayRequest())).toEqual({ ok: true, value: null });
		expect(p.sent).toEqual([{ text: "t" }]);
	});

	it("queues behind a running turn", () => {
		const p = port(false);
		expect(p.deliver(relayRequest({ urgency: "steer" }))).toEqual({ ok: true, value: null });
		expect(p.sent).toEqual([{ text: "t", deliverAs: "steer" }]);
	});

	it("refuses when no session is active", () => {
		expect(port(true, false).deliver(relayRequest())).toEqual({
			ok: false,
			error: { kind: "delivery-failed", message: "no active session" },
		});
	});
});
