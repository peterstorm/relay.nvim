/**
 * The nvim-relay socket server: one request line in, one response line out, per connection.
 * The replay decision is pure (protocol.ts: admit, settle); delivery is a port, so tests drive
 * the real socket with a fake session.
 */
import { chmodSync, unlinkSync } from "node:fs";
import { createServer, type Socket } from "node:net";
import {
	admit,
	assertNever,
	encodeResponse,
	MAX_REQUEST_BYTES,
	settle,
	tooLarge,
	type DeliveryFailure,
	type RelayRequest,
	type ReplayCache,
} from "./protocol.ts";
import { errorMessage, type Result } from "./result.ts";

/** Hands a parsed request to the session. Synchronous: Pi queues the work itself. */
export type DeliverPort = (request: RelayRequest) => Result<null, DeliveryFailure>;

export type RelayServer = Readonly<{ close: () => Promise<void> }>;

export type ServerOptions = Readonly<{
	/** A client that sends nothing for this long is dropped. */
	idleMs?: number;
}>;

const IDLE_CLIENT_MS = 5_000;

export const unlinkIfPresent = (path: string): void => {
	try {
		unlinkSync(path);
	} catch (error) {
		if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error;
	}
};

export const startRelayServer = async (
	socketPath: string,
	deliver: DeliverPort,
	options: ServerOptions = {},
): Promise<RelayServer> => {
	let replay: ReplayCache = new Map();

	const answer = (line: string): string => {
		const admission = admit(replay, line);
		switch (admission.kind) {
			case "refuse":
			case "replay":
				return admission.response;
			case "deliver": {
				let outcome: Result<null, DeliveryFailure>;
				try {
					outcome = deliver(admission.request);
				} catch (error) {
					outcome = { ok: false, error: { kind: "delivery-failed", message: errorMessage(error) } };
				}
				const settled = settle(replay, admission.request.id, outcome);
				replay = settled.cache;
				return settled.response;
			}
			default:
				return assertNever(admission);
		}
	};

	const serve = (socket: Socket): void => {
		socket.setTimeout(options.idleMs ?? IDLE_CLIENT_MS, () => socket.destroy());
		const chunks: Buffer[] = [];
		let size = 0;
		let done = false;
		socket.on("data", (chunk: Buffer) => {
			if (done) return;
			const newline = chunk.indexOf(0x0a);
			const head = newline === -1 ? chunk : chunk.subarray(0, newline);
			chunks.push(head);
			size += head.length;
			if (size > MAX_REQUEST_BYTES) {
				done = true;
				socket.end(`${encodeResponse(null, { ok: false, error: tooLarge() })}\n`);
				return;
			}
			if (newline === -1) return;
			done = true; // one request per connection: bytes after the newline are ignored
			socket.end(`${answer(Buffer.concat(chunks).toString("utf8"))}\n`);
		});
		socket.on("error", () => socket.destroy());
	};

	// A socket file left by a crashed process with this pid would make listen fail.
	unlinkIfPresent(socketPath);
	const server = createServer(serve);
	await new Promise<void>((resolve, reject) => {
		server.once("error", reject);
		server.listen(socketPath, () => {
			server.off("error", reject);
			resolve();
		});
	});
	chmodSync(socketPath, 0o600);

	return {
		// Stop listening first, so a failed unlink never leaves an untracked server running.
		close: () =>
			new Promise<void>((resolve, reject) => {
				server.close(() => {
					try {
						unlinkIfPresent(socketPath);
						resolve();
					} catch (error) {
						reject(error);
					}
				});
			}),
	};
};
