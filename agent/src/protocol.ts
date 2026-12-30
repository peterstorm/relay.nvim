/**
 * nvim-relay protocol, v1 — the pure half. Spec: docs/protocol.md.
 *
 * Neovim connects to this Pi session's socket, writes one JSON line, reads one JSON line
 * back. Everything here is a pure function of its arguments: parsing a request line,
 * deciding how to deliver it, encoding the answer, remembering answers for replay, and
 * where the socket and registration live.
 */
import type { Result } from "./result.ts";

export const PROTOCOL_VERSION = 1;
export const MAX_REQUEST_BYTES = 1024 * 1024;
export const REPLAY_CAPACITY = 64;
const MAX_ID_LENGTH = 200;

export type Delivery = "draft" | "submit";
export type Urgency = "followUp" | "steer";

const REQUEST_ID: unique symbol = Symbol("RequestId");
/** A request id as Neovim minted it: 1–200 characters. Only `requestId` makes one. */
export type RequestId = string & { readonly [REQUEST_ID]: true };

export type RelayRequest = Readonly<{
	id: RequestId;
	delivery: Delivery;
	urgency: Urgency;
	text: string;
}>;

/** Why a request line was refused before anything was delivered. */
export type ParseRejection =
	| Readonly<{ kind: "malformed"; message: string }>
	| Readonly<{ kind: "too-large"; message: string }>;

/** Why a parsed request could not be delivered to the session. */
export type DeliveryFailure = Readonly<{ kind: "delivery-failed"; message: string }>;

/** Every refusal a response can carry. */
export type Rejection = ParseRejection | DeliveryFailure;

/** A request that could not be parsed, with its id when the line got that far. */
export type ParseFailure = Readonly<{ id: RequestId | null; rejection: ParseRejection }>;

/** What to do with a request in this session's current state. */
export type Action =
	| Readonly<{ kind: "paste"; text: string }>
	| Readonly<{ kind: "send"; text: string }>
	| Readonly<{ kind: "queue"; text: string; deliverAs: Urgency }>;

const ok = <T>(value: T): Result<T, never> => ({ ok: true, value });
const err = <E>(error: E): Result<never, E> => ({ ok: false, error });

export const assertNever = (x: never): never => {
	throw new Error(`unreachable: ${JSON.stringify(x)}`);
};

/** A JSON object (not an array, not null). Shared by every parser of relay wire data. */
export const isRecord = (value: unknown): value is Readonly<Record<string, unknown>> =>
	typeof value === "object" && value !== null && !Array.isArray(value);

const isDelivery = (value: unknown): value is Delivery => value === "draft" || value === "submit";
const isUrgency = (value: unknown): value is Urgency => value === "followUp" || value === "steer";

/** The one constructor of a RequestId: a string of 1–MAX_ID_LENGTH characters, else null. */
export const requestId = (value: unknown): RequestId | null =>
	typeof value === "string" && value.length > 0 && value.length <= MAX_ID_LENGTH ? (value as RequestId) : null;

const malformed = (id: RequestId | null, message: string): Result<never, ParseFailure> =>
	err({ id, rejection: { kind: "malformed", message } });

export const tooLarge = (): ParseRejection => ({ kind: "too-large", message: `request exceeds ${MAX_REQUEST_BYTES} bytes` });

export const parseRequest = (line: string): Result<RelayRequest, ParseFailure> => {
	if (Buffer.byteLength(line, "utf8") > MAX_REQUEST_BYTES) return err({ id: null, rejection: tooLarge() });
	let raw: unknown;
	try {
		raw = JSON.parse(line);
	} catch {
		return malformed(null, "not JSON");
	}
	if (!isRecord(raw)) return malformed(null, "not a JSON object");
	const id = requestId(raw.id);
	if (raw.v !== PROTOCOL_VERSION) return malformed(id, `unsupported protocol version ${JSON.stringify(raw.v)}`);
	if (id === null) return malformed(null, `id must be a string of 1-${MAX_ID_LENGTH} characters`);
	if (!isDelivery(raw.delivery)) return malformed(id, "delivery must be draft or submit");
	if (!isUrgency(raw.urgency)) return malformed(id, "urgency must be followUp or steer");
	if (typeof raw.text !== "string" || raw.text.trim() === "") return malformed(id, "text must be a non-empty string");
	return ok({ id, delivery: raw.delivery, urgency: raw.urgency, text: raw.text });
};

/** draft fills the editor; submit starts a turn when idle and queues behind a running one. */
export const planDelivery = (request: RelayRequest, idle: boolean): Action => {
	switch (request.delivery) {
		case "draft":
			return { kind: "paste", text: request.text };
		case "submit":
			return idle
				? { kind: "send", text: request.text }
				: { kind: "queue", text: request.text, deliverAs: request.urgency };
		default:
			return assertNever(request.delivery);
	}
};

export const encodeResponse = (id: RequestId | null, outcome: Result<null, Rejection>): string =>
	JSON.stringify(
		outcome.ok
			? { v: PROTOCOL_VERSION, id, ok: true }
			: { v: PROTOCOL_VERSION, id, ok: false, error: outcome.error },
	);

/** Encoded responses to delivered requests by id, oldest first, at most `capacity` of them. */
export type ReplayCache = ReadonlyMap<RequestId, string>;

export const remember = (
	cache: ReplayCache,
	id: RequestId,
	response: string,
	capacity: number = REPLAY_CAPACITY,
): ReplayCache => {
	const next = new Map(cache);
	next.delete(id);
	next.set(id, response);
	for (const oldest of next.keys()) {
		if (next.size <= capacity) break;
		next.delete(oldest);
	}
	return next;
};

/** What to do with one request line, given what has been delivered before. */
export type Admission =
	| Readonly<{ kind: "refuse"; response: string }> // unparseable: answer, deliver nothing
	| Readonly<{ kind: "replay"; response: string }> // delivered before: the same answer again
	| Readonly<{ kind: "deliver"; request: RelayRequest }>; // first sight, or every earlier try failed

export const admit = (cache: ReplayCache, line: string): Admission => {
	const parsed = parseRequest(line);
	if (!parsed.ok) return { kind: "refuse", response: encodeResponse(parsed.error.id, err(parsed.error.rejection)) };
	const earlier = cache.get(parsed.value.id);
	return earlier !== undefined ? { kind: "replay", response: earlier } : { kind: "deliver", request: parsed.value };
};

/** The answer to a delivery attempt, and the cache after it. Only a delivery is remembered:
 * a failure delivered nothing, so a retry with the same id must try again, not replay it. */
export const settle = (
	cache: ReplayCache,
	id: RequestId,
	outcome: Result<null, DeliveryFailure>,
): Readonly<{ cache: ReplayCache; response: string }> => {
	const response = encodeResponse(id, outcome);
	return { cache: outcome.ok ? remember(cache, id, response) : cache, response };
};

/** Where one Pi process serves and registers; `pid` is the process both file names carry. */
export type RelayPaths = Readonly<{ pid: number; dir: string; socket: string; registration: string }>;

/** Same rule as the plugin's probe.registry_dir (lua/relay/shell/probe.lua): $XDG_RUNTIME_DIR/relay, else
 * $TMPDIR/relay-<uid>, else /tmp/relay-<uid>. */
export const relayPaths = (
	env: Readonly<Record<string, string | undefined>>,
	uid: number,
	pid: number,
): RelayPaths => {
	const runtime = env.XDG_RUNTIME_DIR;
	const tmp = env.TMPDIR !== undefined && env.TMPDIR !== "" ? env.TMPDIR.replace(/\/+$/, "") : "/tmp";
	const dir = runtime !== undefined && runtime !== "" ? `${runtime}/relay` : `${tmp}/relay-${uid}`;
	return { pid, dir, socket: `${dir}/pi-${pid}.sock`, registration: `${dir}/pi-${pid}.json` };
};

/** Whether a directory with this owner and mode is private to `uid`: the registry holds the
 * socket that prompts this agent and the replies it wrote, so no one else may reach in. */
export const privateDir = (
	dir: string,
	stat: Readonly<{ uid: number; mode: number }>,
	uid: number | undefined,
): Result<null, string> => {
	if (uid !== undefined && stat.uid !== uid) return err(`${dir} is owned by uid ${stat.uid}, not ${uid}`);
	if ((stat.mode & 0o077) !== 0) return err(`${dir} is accessible to other users (mode ${(stat.mode & 0o777).toString(8)})`);
	return ok(null);
};

/** A tmux pane id ($TMUX_PANE, `%N`), or undefined for anything else. The one pane rule:
 * registrations, replies and the Claude hook all read panes through it. */
export const paneOf = (pane: string | undefined): string | undefined =>
	pane !== undefined && /^%\d+$/.test(pane) ? pane : undefined;

export type Registration = Readonly<{
	v: typeof PROTOCOL_VERSION;
	agent: "pi";
	pid: number;
	cwd: string;
	socket: string;
	label?: string;
	tmuxPane?: string;
}>;

export const registrationOf = (
	paths: RelayPaths,
	cwd: string,
	label: string | undefined,
	tmuxPane: string | undefined,
): Registration => {
	const pane = paneOf(tmuxPane);
	return {
		v: PROTOCOL_VERSION,
		agent: "pi",
		pid: paths.pid,
		cwd,
		socket: paths.socket,
		...(label !== undefined && label !== "" ? { label } : {}),
		...(pane === undefined ? {} : { tmuxPane: pane }),
	};
};
