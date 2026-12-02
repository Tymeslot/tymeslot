/**
 * A form submit held back until a bot check has produced its token.
 *
 * Shared by the reCAPTCHA and ALTCHA hooks. LiveView serialises a form
 * synchronously in its own window-level submit listener, so a submit that
 * reaches it before the token is in the form posts without one. A hook's own
 * submit listener on the form runs first: it calls `hold(event)`, which cancels
 * the event before LiveView sees it, and `release()` once the token is there.
 *
 * After `timeoutMs` a held submit runs `onTimeout`, which normally calls
 * `release()`, so the server answers a visitor whose check is stuck with its
 * usual visible error instead of the page hanging. A check that is still
 * making progress may call `rearm()` there instead, to wait another
 * `timeoutMs`.
 */
export class HeldSubmit {
  constructor(form, { timeoutMs, onTimeout }) {
    this.form = form;
    this.timeoutMs = timeoutMs;
    this.onTimeout = onTimeout;
    this.pending = null;
    this.timer = null;
    // True while `release()` re-dispatches the held submit, so the hook's own
    // listener lets that one through to LiveView.
    this.resubmitting = false;
  }

  get active() {
    return this.pending !== null;
  }

  // Cancels the submit. Returns true when this call started the hold, false
  // when a submit was already held (the second one is simply dropped).
  hold(event) {
    event.preventDefault();
    event.stopImmediatePropagation();

    if (this.pending) return false;

    this.pending = { submitter: event.submitter || null };
    this.startTimer();

    return true;
  }

  // Keeps the held submit for another `timeoutMs`.
  rearm() {
    if (this.pending) this.startTimer();
  }

  startTimer() {
    if (this.timer) clearTimeout(this.timer);
    this.timer = setTimeout(() => {
      this.timer = null;
      if (this.pending) this.onTimeout();
    }, this.timeoutMs);
  }

  // Submits the held form again, if one is held and still on the page.
  release() {
    if (!this.pending) return;

    const { submitter } = this.pending;
    this.cancel();

    if (!this.form.isConnected) return;

    this.resubmitting = true;
    try {
      resubmit(this.form, submitter && submitter.form === this.form ? submitter : null);
    } finally {
      this.resubmitting = false;
    }
  }

  // Forgets the held submit without sending it.
  cancel() {
    this.pending = null;
    if (this.timer) {
      clearTimeout(this.timer);
      this.timer = null;
    }
  }
}

// requestSubmit() is missing before Safari 16. Clicking the original submit
// button is the closest equivalent there (it keeps the submitter); otherwise
// dispatch the bubbling, cancelable submit event LiveView's window-level
// listener handles. form.submit() is never right: it skips the submit event
// and navigates away from the LiveView.
export function resubmit(form, submitter) {
  if (typeof form.requestSubmit === 'function') {
    if (submitter) {
      form.requestSubmit(submitter);
    } else {
      form.requestSubmit();
    }
  } else if (submitter) {
    submitter.click();
  } else {
    form.dispatchEvent(new Event('submit', { bubbles: true, cancelable: true }));
  }
}
