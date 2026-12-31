/**
 * nvim-relay, Claude Code's half: a hook that hands each finished turn's answer to relay.nvim.
 * Spec: docs/replies.md. claude-main.ts runs it; hooks/nvim-relay-reply.sh starts that.
 *
 * Wired (hooks/hooks.json) on two events:
 * - UserPromptSubmit keeps the question, because Stop does not carry it.
 * - Stop publishes the reply: last_assistant_message, or the transcript's last answer.
 *
 * It does nothing unless Claude runs in tmux or a Neovim terminal and a Neovim is listening.
 */
import { execFileSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { isRecord, paneOf, relayPaths } from "./protocol.ts";
import {
	buildReply,
	isSession,
	lastTurn,
	MAX_PIDS,
	MAX_PROMPT_BYTES,
	truncateUtf8,
} from "./replies.ts";
import { listenerLive, publish, savePrompt, takePrompt } from "./reply-store.ts";
import { errorMessage, type Result } from "./result.ts";

/** How much of a question is saved: one character past the reply limit at most, so a question
 * over the limit is still over it when the reply is built, and the reply says `truncated`. */
const SAVED_PROMPT_BYTES = MAX_PROMPT_BYTES + 4;

/** What a hook event asks of this script, parsed from Claude Code's stdin JSON. */
export type HookInput =
	| Readonly<{ event: "UserPromptSubmit"; session: string; cwd: string; prompt: string }>
	| Readonly<{
			event: "Stop";
			session: string;
			cwd: string;
			stopHookActive: boolean;
			answer?: string;
			transcriptPath?: string;
	  }>;

const str = (x: unknown): string | undefined => (typeof x === "string" ? x : undefined);

/** The input of an event this hook handles; null for any other event; an error for one of
 * ours that is malformed (a session id a reply file name cannot carry, a missing prompt). */
export const parseHookInput = (raw: unknown, fallbackCwd: string): Result<HookInput | null, string> => {
	if (!isRecord(raw)) return { ok: false, error: "hook input is not a JSON object" };
	const event = raw.hook_event_name;
	if (event !== "UserPromptSubmit" && event !== "Stop") return { ok: true, value: null };
	const id = str(raw.session_id);
	const session = `claude-${id ?? ""}`;
	if (id === undefined || id === "" || !isSession(session)) {
		return { ok: false, error: `session_id ${JSON.stringify(raw.session_id)} cannot name a reply file` };
	}
	const given = str(raw.cwd);
	const cwd = given !== undefined && given.startsWith("/") ? given : fallbackCwd;
	if (event === "UserPromptSubmit") {
		const prompt = str(raw.prompt);
		return prompt === undefined
			? { ok: false, error: "UserPromptSubmit without a prompt" }
			: { ok: true, value: { event, session, cwd, prompt } };
	}
	const answer = str(raw.last_assistant_message);
	const transcriptPath = str(raw.transcript_path);
	return {
		ok: true,
		value: {
			event,
			session,
			cwd,
			stopHookActive: raw.stop_hook_active === true,
			...(answer === undefined ? {} : { answer }),
			...(transcriptPath === undefined ? {} : { transcriptPath }),
		},
	};
};

/** Where Claude runs, as far as Neovim can match it to a tab; null when Neovim cannot. */
export type Place = Readonly<{ tmuxPane?: string; nvim?: string }>;

export const placeOf = (env: Readonly<Record<string, string | undefined>>): Place | null => {
	const tmuxPane = paneOf(env.TMUX_PANE);
	const nvim = env.NVIM !== undefined && env.NVIM !== "" ? env.NVIM : undefined;
	if (tmuxPane === undefined && nvim === undefined) return null;
	return { ...(tmuxPane === undefined ? {} : { tmuxPane }), ...(nvim === undefined ? {} : { nvim }) };
};

/** The last answer in a Claude Code transcript (JSONL, one entry per line, each assistant
 * entry holding a `message` with content blocks). Lines that do not parse are skipped. */
export const transcriptAnswer = (jsonl: string): string | undefined => {
	const messages = jsonl.split("\n").flatMap((line) => {
		if (line.trim() === "") return [];
		try {
			const entry: unknown = JSON.parse(line);
			return isRecord(entry) && isRecord(entry.message) ? [entry.message] : [];
		} catch {
			// unread-failure: a line still being written does not parse, and the others hold the answer
			return [];
		}
	});
	return lastTurn(messages).text;
};

/** `pid` and its ancestors, nearest first, up to `max`; stops at init or an unknown parent. */
export const ancestry = (pid: number, parentOf: (pid: number) => number | undefined, max: number = MAX_PIDS): readonly number[] => {
	const chain: number[] = [];
	for (let p: number | undefined = pid; p !== undefined && p > 1 && chain.length < max && !chain.includes(p); p = parentOf(p)) {
		chain.push(p);
	}
	return chain;
};

/** The parent pid in a /proc/<pid>/stat line, or undefined for anything else. The command name
 * sits in parentheses and may itself hold spaces and parentheses, so the fields that follow are
 * read from after its last ')': state, then ppid. */
export const parsePpid = (stat: string): number | undefined => {
	const close = stat.lastIndexOf(")");
	if (close < 0) return undefined;
	const fields = stat.slice(close + 1).trim().split(/\s+/);
	const ppid = fields[1] === undefined ? Number.NaN : Number(fields[1]);
	return Number.isSafeInteger(ppid) && ppid >= 0 ? ppid : undefined;
};

/** A process's parent, from /proc on Linux, else from ps (macOS). */
const parentOf = (pid: number): number | undefined => {
	try {
		return parsePpid(readFileSync(`/proc/${pid}/stat`, "utf8"));
	} catch {
		// unread-failure: without /proc, as on macOS, ps is asked
		try {
			const ppid = Number(execFileSync("ps", ["-o", "ppid=", "-p", String(pid)], { encoding: "utf8", timeout: 500 }).trim());
			return Number.isSafeInteger(ppid) && ppid > 0 ? ppid : undefined;
		} catch {
			// unread-failure: a process that is gone has no parent to look at
			return undefined;
		}
	}
};

/** The answer of a Stop: the one Claude gave, else the transcript's last. An error when the
 * transcript it points to cannot be read. */
const answerOf = (input: Extract<HookInput, { event: "Stop" }>): Result<string | undefined, string> => {
	if (input.answer !== undefined) return { ok: true, value: input.answer };
	if (input.transcriptPath === undefined) return { ok: true, value: undefined };
	try {
		return { ok: true, value: transcriptAnswer(readFileSync(input.transcriptPath, "utf8")) };
	} catch (error) {
		return { ok: false, error: `cannot read the transcript ${input.transcriptPath}: ${errorMessage(error)}` };
	}
};

/** What the hook did, for its tests and for stderr. */
export type Outcome =
	| Readonly<{ kind: "skipped"; reason: string }>
	| Readonly<{ kind: "prompt-saved" }>
	| Readonly<{ kind: "published" }>
	| Readonly<{ kind: "failed"; message: string }>;

/** One hook run in the session directory `cwd`: everything but reading stdin and exiting. */
export const handle = (raw: unknown, env: Readonly<Record<string, string | undefined>>, cwd: string, now: number): Outcome => {
	const parsed = parseHookInput(raw, cwd);
	if (!parsed.ok) return { kind: "failed", message: parsed.error };
	const input = parsed.value;
	if (input === null) return { kind: "skipped", reason: "not an event this hook handles" };
	if (input.event === "Stop" && input.stopHookActive) return { kind: "skipped", reason: "a Stop hook is already continuing" };
	const place = placeOf(env);
	if (place === null) return { kind: "skipped", reason: "not in tmux or a Neovim terminal" };
	const registry = relayPaths(env, process.getuid?.() ?? 0, process.pid).dir;
	// Early exit only: publish checks again. It keeps a question from being saved for no one.
	if (!listenerLive(registry)) return { kind: "skipped", reason: "no Neovim is listening" };

	if (input.event === "UserPromptSubmit") {
		const saved = savePrompt(registry, input.session, truncateUtf8(input.prompt, SAVED_PROMPT_BYTES).text, now);
		return saved.ok ? { kind: "prompt-saved" } : { kind: "failed", message: saved.error.message };
	}

	const answer = answerOf(input);
	if (!answer.ok) return { kind: "failed", message: answer.error };
	const text = answer.value;
	// The question stays saved for the next Stop of this turn when this one has nothing to show.
	if (text === undefined || text.trim() === "") return { kind: "skipped", reason: "the turn has no answer text" };
	const prompt = takePrompt(registry, input.session);
	const reply = buildReply({
		agent: "claude",
		session: input.session,
		at: now,
		cwd: input.cwd,
		text,
		...(prompt === undefined || prompt === "" ? {} : { prompt }),
		...place,
		...(place.nvim === undefined ? {} : { pids: ancestry(process.pid, parentOf) }),
	});
	if (!reply.ok) return { kind: "failed", message: reply.error.message };
	const published = publish(registry, reply.value);
	if (!published.ok) return { kind: "failed", message: published.error.message };
	return published.value === "written" ? { kind: "published" } : { kind: "skipped", reason: "no Neovim is listening" };
};
