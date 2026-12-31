/**
 * The Claude Code hook's process: one event as JSON on stdin, nothing on stdout (Claude would read
 * it). It never fails a turn: every error goes to stderr and the exit code is 0. Runs on Bun, and
 * on a Node that strips types (22.18 or later). It runs in /, and its
 * argument is the directory the session is in.
 */
import { isAbsolute } from "node:path";
import { handle } from "./claude.ts";
import { errorMessage } from "./result.ts";

try {
	const chunks: Buffer[] = [];
	for await (const chunk of process.stdin) chunks.push(Buffer.from(chunk));
	const raw: unknown = JSON.parse(Buffer.concat(chunks).toString("utf8"));
	const session = process.argv[2];
	if (session === undefined || !isAbsolute(session)) throw new Error("it was not told which directory the session is in");
	const outcome = handle(raw, process.env, session, Date.now());
	if (outcome.kind === "failed") process.stderr.write(`nvim-relay-reply: ${outcome.message}\n`);
} catch (error) {
	process.stderr.write(`nvim-relay-reply: ${errorMessage(error)}\n`);
}
