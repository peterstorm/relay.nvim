/**
 * nvim-relay, Pi's half: lets relay.nvim ship selections from Neovim into this Pi session.
 *
 * On session_start (interactive TUI sessions only) the extension serves a Unix socket,
 * pi-<pid>.sock, and writes pi-<pid>.json beside it so Neovim can find the session by its cwd.
 * Both live in $XDG_RUNTIME_DIR/relay, or $TMPDIR/relay-<uid> (/tmp/relay-<uid>) when
 * XDG_RUNTIME_DIR is unset. A draft lands in the editor (pasteToEditor); a submit starts a
 * turn, or queues as followUp/steer behind a running one. Both files go on session_shutdown.
 *
 * Replies (docs/replies.md): when a run settles, its final answer is written to
 * replies/ beside the registration, so Neovim can show it next to the code. Nothing is written
 * unless a Neovim is listening.
 *
 * Trust boundary: whoever can write the socket can prompt this agent. The directory must be
 * owned by this user with no group/other access, or the extension refuses to serve.
 */
import { mkdirSync, statSync } from "node:fs";
import { basename } from "node:path";
import type { ExtensionAPI, ExtensionContext } from "@earendil-works/pi-coding-agent";
import { assertNever, paneOf, planDelivery, privateDir, registrationOf, relayPaths, type RelayPaths } from "./protocol.ts";
import { buildReply, lastTurn } from "./replies.ts";
import { publish, writeAtomically } from "./reply-store.ts";
import { errorMessage, type Result } from "./result.ts";
import { startRelayServer, unlinkIfPresent, type DeliverPort, type RelayServer } from "./server.ts";

/** A run's answer, held from agent_end until the run settles (after any retry or compaction). */
type PendingAnswer = Readonly<{ at: number; text: string; prompt?: string }>;

/** The extension's whole lifecycle. A session is known before the server listens, so a
 * request arriving during start-up is delivered, not refused. Only a serving session can hold
 * an answer waiting to be published. */
type State =
	| Readonly<{ kind: "off" }>
	| Readonly<{ kind: "starting"; session: ExtensionContext; paths: RelayPaths }>
	| Readonly<{ kind: "serving"; session: ExtensionContext; paths: RelayPaths; server: RelayServer; pending?: PendingAnswer }>;

/** The directory is private to this user, creating it if needed. */
const ensurePrivateDir = (dir: string): Result<null, string> => {
	mkdirSync(dir, { recursive: true, mode: 0o700 });
	return privateDir(dir, statSync(dir), process.getuid?.());
};

export const STATUS_KEY = "nvim-relay";
export const STATUS_MS = 4_000;

/** The production DeliverPort: the session's editor for drafts, its queue for submits.
 * `announced` runs after a paste: pasteToEditor feeds the editor without requesting a render,
 * so without it the draft stays invisible until the next keypress. */
export const sessionDelivery =
	(
		pi: Pick<ExtensionAPI, "sendUserMessage">,
		session: () => ExtensionContext | undefined,
		announced: (ctx: ExtensionContext) => void,
	): DeliverPort =>
	(request) => {
		const ctx = session();
		if (ctx === undefined) return { ok: false, error: { kind: "delivery-failed", message: "no active session" } };
		const action = planDelivery(request, ctx.isIdle());
		switch (action.kind) {
			case "paste":
				ctx.ui.pasteToEditor(action.text);
				announced(ctx);
				break;
			case "send":
				pi.sendUserMessage(action.text);
				break;
			case "queue":
				pi.sendUserMessage(action.text, { deliverAs: action.deliverAs });
				break;
			default:
				return assertNever(action);
		}
		return { ok: true, value: null };
	};

export default function nvimRelay(pi: ExtensionAPI): void {
	let state: State = { kind: "off" };
	let statusTimer: ReturnType<typeof setTimeout> | undefined;

	const sessionOf = (s: State): ExtensionContext | undefined => (s.kind === "off" ? undefined : s.session);

	const clearStatusTimer = (): void => {
		clearTimeout(statusTimer);
		statusTimer = undefined;
	};

	/** A footer note that a draft arrived; setStatus also requests the render the paste needs. */
	const announce = (ctx: ExtensionContext): void => {
		clearStatusTimer();
		ctx.ui.setStatus(STATUS_KEY, "↳ pasted from Neovim");
		statusTimer = setTimeout(() => {
			statusTimer = undefined;
			if (sessionOf(state) === ctx) ctx.ui.setStatus(STATUS_KEY, undefined);
		}, STATUS_MS);
	};
	const deliver = sessionDelivery(pi, () => sessionOf(state), announce);

	const register = (ctx: ExtensionContext, paths: RelayPaths): void => {
		const registration = registrationOf(paths, ctx.cwd, pi.getSessionName(), process.env.TMUX_PANE);
		writeAtomically(paths.dir, basename(paths.registration), `${JSON.stringify(registration)}\n`);
	};

	/** Move to `next`, then tear down what the previous state held. */
	const enter = async (next: State): Promise<void> => {
		const previous = state;
		state = next;
		clearStatusTimer();
		if (previous.kind !== "serving") return;
		try {
			unlinkIfPresent(previous.paths.registration); // first, so Neovim stops finding the session
		} finally {
			await previous.server.close();
		}
	};

	const stop = (): Promise<void> => enter({ kind: "off" });

	pi.on("session_start", async (_event, ctx) => {
		if (ctx.mode !== "tui") return stop(); // print/json/rpc runs have no one at the editor
		const paths = relayPaths(process.env, process.getuid?.() ?? 0, process.pid);
		// Claimed before the first await: any later event replaces it, and this start then
		// stands down instead of leaving a server nobody tracks.
		const starting: State = { kind: "starting", session: ctx, paths };
		const current = (): boolean => state === starting;
		try {
			await enter(starting);
			if (!current()) return;
			const dir = ensurePrivateDir(paths.dir);
			if (!dir.ok) {
				await stop();
				ctx.ui.notify(`nvim-relay disabled: ${dir.error}`, "warning");
				return;
			}
			const server = await startRelayServer(paths.socket, deliver);
			if (!current()) {
				await server.close();
				return;
			}
			state = { kind: "serving", session: ctx, paths, server };
			register(ctx, paths);
		} catch (error) {
			if (sessionOf(state) === ctx) await stop();
			ctx.ui.notify(`nvim-relay disabled: ${errorMessage(error)}`, "warning");
		}
	});

	// Keep the label Neovim's picker shows in step with /name.
	pi.on("session_info_changed", (_event, ctx) => {
		if (state.kind !== "serving") return;
		try {
			register(ctx, state.paths);
		} catch (error) {
			ctx.ui.notify(`nvim-relay could not update its registration: ${errorMessage(error)}`, "warning");
		}
	});

	pi.on("session_shutdown", stop);

	// A run can end more than once before it settles (a retry, a compaction that continues):
	// each end replaces the pending answer, and the settle publishes the last one, once.
	pi.on("agent_end", (event) => {
		if (state.kind !== "serving") return;
		const turn = lastTurn(event.messages);
		if (turn.text === undefined) return;
		const pending: PendingAnswer = { at: Date.now(), text: turn.text, ...(turn.prompt === undefined ? {} : { prompt: turn.prompt }) };
		state = { ...state, pending };
	});

	pi.on("agent_settled", (event, ctx) => {
		if (state.kind !== "serving" || state.pending === undefined) return;
		const { pending, ...settled } = state;
		state = settled;
		const tmuxPane = paneOf(process.env.TMUX_PANE);
		const reply = buildReply({
			agent: "pi",
			session: `pi-${settled.paths.pid}`,
			at: pending.at,
			cwd: ctx.cwd,
			socket: settled.paths.socket,
			text: pending.text,
			...(pending.prompt === undefined ? {} : { prompt: pending.prompt }),
			...(tmuxPane === undefined ? {} : { tmuxPane }),
			...(event.aborted ? { aborted: true } : {}),
		});
		const published = reply.ok ? publish(settled.paths.dir, reply.value) : reply;
		if (!published.ok) ctx.ui.notify(`nvim-relay could not publish the reply: ${published.error.message}`, "warning");
	});
}
