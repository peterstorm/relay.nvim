/**
 * The Claude Code hook's process: one event as JSON on stdin, nothing on stdout (Claude would read
 * it). It never fails a turn: every error goes to stderr and the exit code is 0. Runs on Bun, and
 * on a Node that strips types (22.18 or later). Its argument is the directory the session is in,
 * which is not the one it runs in.
 */
import { handle } from "./claude.ts";
import { errorMessage } from "./result.ts";

try {
	const chunks: Buffer[] = [];
	for await (const chunk of process.stdin) chunks.push(Buffer.from(chunk));
	const raw: unknown = JSON.parse(Buffer.concat(chunks).toString("utf8"));
	const outcome = handle(raw, process.env, process.argv[2] ?? process.cwd(), Date.now());
	if (outcome.kind === "failed") process.stderr.write(`nvim-relay-reply: ${outcome.message}\n`);
} catch (error) {
	process.stderr.write(`nvim-relay-reply: ${errorMessage(error)}\n`);
}
