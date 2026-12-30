/** The outcome of anything that can fail, and a thrown value as text. */
export type Result<T, E> =
	| Readonly<{ ok: true; value: T }>
	| Readonly<{ ok: false; error: E }>;

/** A thrown value as one line of text (an Error's message, anything else stringified). */
export const errorMessage = (error: unknown): string => (error instanceof Error ? error.message : String(error));
