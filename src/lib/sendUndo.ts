/**
 * How long a message stays unsent after Send is pressed.
 *
 * SMTP has no recall, so the only honest way to let someone take a message back
 * is to hold it back: the payload is frozen, the compose view stays put, and
 * nothing reaches the server until the window closes. Five seconds covers
 * "wrong thread" without turning Send into a two-step action.
 *
 * Exposed as a function rather than a constant so tests can shorten it — a
 * window of 0 sends immediately and skips the pending state entirely.
 */
export function sendUndoWindowMs(): number {
  return 5000;
}
