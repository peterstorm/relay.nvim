/**
 * relay replies on disk: the I/O half of replies.ts, shared by the Pi extension and the
 * Claude Code hook. Every write is a dot-named temporary file renamed into place, and every
 * failure comes back as a StoreError: nothing here throws.
 */
import { randomBytes } from "node:crypto";
import { mkdirSync, readdirSync, readFileSync, renameSync, statSync, unlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { privateDir } from "./protocol.ts";
import { fileName, listenerPid, promptFile, stalePrompts, toPrune, type Reply } from "./replies.ts";
import { errorMessage, type Result } from "./result.ts";

/** Whether a process exists (signal 0 checks without sending anything). */
export const processAlive = (pid: number): boolean => {
	try {
		process.kill(pid, 0);
		return true;
	} catch (error) {
		return error instanceof Error && "code" in error && error.code === "EPERM";
	}
};

/** Whether any Neovim listener in the registry is alive. Unreadable entries do not count. */
export const listenerLive = (registryDir: string, alive: (pid: number) => boolean = processAlive): boolean => {
	let files: string[];
	try {
		files = readdirSync(registryDir);
	} catch {
		return false; // no registry yet: nobody is listening
	}
	return files.some((file) => {
		if (!/^nvim-\d+\.json$/.test(file)) return false;
		try {
			const raw: unknown = JSON.parse(readFileSync(join(registryDir, file), "utf8"));
			const pid = listenerPid(raw);
			return pid !== null && alive(pid);
		} catch {
			return false; // being written, or removed since the listing
		}
	});
};

const ALPHABET = "abcdefghijklmnopqrstuvwxyz0123456789";

/** A nonce for a reply file name: 8 characters of [a-z0-9]. */
export const nonce = (): string => Array.from(randomBytes(8), (b) => ALPHABET.charAt(b % ALPHABET.length)).join("");

/** Why a reply or a question could not be stored. */
export type StoreError =
	| Readonly<{ kind: "not-private"; message: string }> // the directory is reachable by other users
	| Readonly<{ kind: "io"; message: string }>; // the filesystem refused (full, read-only, gone)

const ioError = (error: unknown): Result<never, StoreError> => ({
	ok: false,
	error: { kind: "io", message: errorMessage(error) },
});

/** Whether `dir` is private to this user (protocol.ts's privateDir). */
const ownedPrivately = (dir: string): Result<null, StoreError> => {
	const checked = privateDir(dir, statSync(dir), process.getuid?.());
	return checked.ok ? checked : { ok: false, error: { kind: "not-private", message: checked.error } };
};

/** Write `content` to `dir/name` through `.name.tmp`: readers never see half a file, and the
 * dot keeps a scan of the replies directory from picking up one being written. */
export const writeAtomically = (dir: string, name: string, content: string): void => {
	const tmp = join(dir, `.${name}.tmp`);
	writeFileSync(tmp, content, { mode: 0o600 });
	renameSync(tmp, join(dir, name));
};

const unlinkIfPresent = (path: string): void => {
	try {
		unlinkSync(path);
	} catch {
		// Already gone: another writer removed it first.
	}
};

/** Keep the question that started a session's turn until the turn's reply is published (for
 * agents, like Claude Code, whose end-of-turn event does not carry it). Questions left by turns
 * that never finished are deleted on the way. */
export const savePrompt = (
	registryDir: string,
	session: string,
	prompt: string,
	now: number = Date.now(),
): Result<null, StoreError> => {
	try {
		const checked = ownedPrivately(registryDir);
		if (!checked.ok) return checked;
		writeAtomically(registryDir, promptFile(session), prompt);
		const files = readdirSync(registryDir).flatMap((name) => {
			try {
				return [{ name, mtimeMs: statSync(join(registryDir, name)).mtimeMs }];
			} catch {
				return []; // removed since the listing
			}
		});
		for (const stale of stalePrompts(files, now)) unlinkIfPresent(join(registryDir, stale));
		return { ok: true, value: null };
	} catch (error) {
		return ioError(error);
	}
};

/** The saved question of a session's turn, removed as it is read; undefined when none was. */
export const takePrompt = (registryDir: string, session: string): string | undefined => {
	const path = join(registryDir, promptFile(session));
	try {
		const prompt = readFileSync(path, "utf8");
		unlinkSync(path);
		return prompt;
	} catch {
		return undefined; // none saved: the turn started before a Neovim listened
	}
};

export type Published = "written" | "no-listener";

/** Write a reply for Neovim, if one is listening, and prune the session's old replies. This
 * listener check is the one that counts; a caller's earlier check only saves it work. */
export const publish = (
	registryDir: string,
	reply: Reply,
	alive: (pid: number) => boolean = processAlive,
): Result<Published, StoreError> => {
	if (!listenerLive(registryDir, alive)) return { ok: true, value: "no-listener" };
	try {
		const dir = join(registryDir, "replies");
		mkdirSync(dir, { recursive: true, mode: 0o700 });
		for (const d of [registryDir, dir]) {
			const checked = ownedPrivately(d);
			if (!checked.ok) return checked;
		}
		writeAtomically(dir, fileName(reply, nonce()), `${JSON.stringify(reply)}\n`);
		for (const old of toPrune(readdirSync(dir), reply.session)) unlinkIfPresent(join(dir, old));
		return { ok: true, value: "written" };
	} catch (error) {
		return ioError(error);
	}
};
