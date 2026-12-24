/**
 * Phoenix LiveView hook for the ALTCHA proof-of-work widget.
 *
 * Mounted on the wrapper `SecurityFields.captcha_field/1` renders around the
 * widget (`phx-update="ignore"`, so LiveView never patches the widget's own
 * markup or its hidden payload input). It acts on the form the widget's
 * `form` attribute names, else on the closest `<form>`: a booking page renders
 * the check outside its form, just above the action row.
 *
 * The widget script (`data-altcha-src`, built from js/altcha.js) and its
 * stylesheet (`data-altcha-css`) are not fetched until the visitor first
 * focuses or types in the form (or the hook mounts with a field of the form
 * already focused), and are inserted once per page however many forms carry
 * the hook. The worker's address (`data-altcha-worker-src`) is handed to the
 * script through `$tymeslotAltchaWorker`. Once it has loaded the widget starts
 * verifying straight away, since the visitor is already in the form.
 *
 * A submit made before the widget reports `verified` is held back (see
 * held_submit.js) and sent again once it does. It is released anyway on a
 * widget `error`, when the script fails to load (CSP, an extension), or after
 * PENDING_SUBMIT_TIMEOUT_MS unless the widget is still `verifying` then: a slow
 * device's solve is waited for (up to MAX_VERIFYING_HOLD_MS), since releasing
 * it would post no payload. After a widget
 * `error` (no challenge could be fetched: a refused `/altcha/challenge`, the
 * network failing) the field posts UNREACHABLE_MARKER, and the server asks the
 * visitor to try again; otherwise the form posts without a payload and the
 * server answers with its "verification unavailable" message.
 *
 * The widget runs only in a secure context (HTTPS, or a loopback host). On a
 * page that is not one (plain HTTP), the hook loads nothing, holds no submit,
 * and the field posts INSECURE_CONTEXT_MARKER, which the server answers by
 * telling the visitor the form cannot be verified on this connection. In a
 * browser without WebAssembly, which the solve needs, it loads and holds
 * nothing either and posts no payload, so the server answers with its
 * "verification unavailable" message.
 *
 * Each payload is accepted once. The server pushes `captcha:reset` after a
 * submit that spent one without completing (a validation error, a taken slot),
 * and the hook resets the widget, so the corrected submit carries a new one. A
 * submit that carried no payload (or only a marker) gets no reset, so a solve
 * still running is not cut short.
 *
 * Widget interface used (altcha 3.5.0, vendor/altcha/altcha.js; the element's
 * attributes are auto, challenge, configuration, display, form, language,
 * name, theme, type and workers):
 *   - attributes `challenge`, `name`, `auto="onfocus"`, `language` (the page
 *     locale) and `configuration` (JSON: `hideLogo`, `hideFooter`,
 *     `humanInteractionSignature`), rendered by the server;
 *   - methods `verify()`, `reset()` and `getState()`;
 *   - the `statechange` event, `detail.state` one of unverified, verifying,
 *     verified, expired, error (and code for code challenges, unused here);
 *   - the global `$altcha.i18n` store: v3 has no `strings` attribute, so the
 *     wrapper's `data-altcha-strings` (the server's translations) is set as the
 *     strings for the widget's `language`, over the built-in English.
 */

import { HeldSubmit } from './held_submit';

// Posted in the widget's field after a widget `error`; the server
// (Tymeslot.Captcha.Altcha) answers it with "please try again".
export const UNREACHABLE_MARKER = 'ALTCHA_CHALLENGE_UNREACHABLE';

// Posted in the widget's field on a page that is not a secure context, where
// the widget throws before it fetches a challenge.
export const INSECURE_CONTEXT_MARKER = 'ALTCHA_INSECURE_CONTEXT';

// How long a submit made before verification is held back, unless the widget
// is still verifying then (see `onHeldTimeout`).
export const PENDING_SUBMIT_TIMEOUT_MS = 15 * 1000;

// The longest a running solve keeps a submit held, so a worker that never
// finishes cannot hang the page.
export const MAX_VERIFYING_HOLD_MS = 2 * 60 * 1000;

// One script and one stylesheet per page, however many forms ask for them.
let scriptLoad = null;

// `assets` is the wrapper's dataset: altchaSrc (the script), altchaCss (its
// stylesheet) and altchaWorkerSrc (the proof-of-work worker), each the
// server's (digested) address.
function loadAltchaScript(assets) {
  if (!scriptLoad) {
    // Read by js/altcha.js when it registers the worker.
    if (assets.altchaWorkerSrc) globalThis.$tymeslotAltchaWorker = assets.altchaWorkerSrc;

    // style-src allows 'self', so the stylesheet needs no nonce.
    if (assets.altchaCss) {
      const link = document.createElement('link');
      link.rel = 'stylesheet';
      link.href = assets.altchaCss;
      document.head.appendChild(link);
    }

    scriptLoad = new Promise((resolve, reject) => {
      const script = document.createElement('script');
      script.src = assets.altchaSrc;

      const nonce = document.querySelector('meta[name="csp-nonce"]')?.content;
      if (nonce) {
        script.nonce = nonce;
        script.setAttribute('nonce', nonce);
      }

      script.onload = () => resolve();
      script.onerror = () => reject(new Error('ALTCHA script failed to load'));
      document.head.appendChild(script);
    }).then(() => customElements.whenDefined('altcha-widget'));
  }

  return scriptLoad;
}

// For tests: forget the page's script so each test starts from a fresh page.
export function resetAltchaScriptForTests() {
  scriptLoad = null;
}

// The form the widget posts with: the one its `form` attribute names (the
// widget renders outside it), else the one around it.
function ownerForm(el, widget) {
  const formId = widget?.getAttribute('form');
  if (formId) {
    const form = document.getElementById(formId);
    return form instanceof HTMLFormElement ? form : null;
  }
  return el.closest('form');
}

export const AltchaHook = {
  mounted() {
    this.widget = this.el.querySelector('altcha-widget');
    this.form = ownerForm(this.el, this.widget);
    this.state = 'unverified';
    this.unavailable = false;
    this.loading = null;
    this.heldFor = 0;

    if (!this.form || !this.widget) return;

    // `isSecureContext` is false only where a browser says so; an environment
    // without it is treated as secure.
    if (globalThis.isSecureContext === false) {
      this.unavailable = true;
      this.setMarker(INSECURE_CONTEXT_MARKER);
      return;
    }

    // The worker solves with WebAssembly, which a browser can have switched off
    // (iOS Lockdown Mode, a policy). Posting nothing has the server say that
    // verification is unavailable; the marker for a failed solve would have it
    // ask for a retry that can never pass.
    if (typeof globalThis.WebAssembly === 'undefined') {
      this.unavailable = true;
      return;
    }

    this.heldSubmit = new HeldSubmit(this.form, {
      timeoutMs: PENDING_SUBMIT_TIMEOUT_MS,
      onTimeout: () => this.onHeldTimeout()
    });

    this.handleInteraction = () => this.load();
    this.handleSubmit = (event) => this.onSubmit(event);
    this.handleStateChange = (event) => this.onStateChange(event.detail?.state);

    this.form.addEventListener('focusin', this.handleInteraction);
    this.form.addEventListener('input', this.handleInteraction);
    this.form.addEventListener('submit', this.handleSubmit);
    this.widget.addEventListener('statechange', this.handleStateChange);

    this.handleEvent('captcha:reset', () => this.reset());

    // A field focused before the hook mounted (autofocus, or a step that
    // mounts with the caret already in it) sent its focusin too early.
    if (this.form.contains(document.activeElement)) this.load();
  },

  destroyed() {
    this.isDestroyed = true;
    if (!this.heldSubmit) return;

    this.heldSubmit.cancel();
    this.form.removeEventListener('focusin', this.handleInteraction);
    this.form.removeEventListener('input', this.handleInteraction);
    this.form.removeEventListener('submit', this.handleSubmit);
    this.widget.removeEventListener('statechange', this.handleStateChange);
  },

  // Resolves true once the widget is defined, false when the script failed.
  load() {
    if (!this.loading) {
      this.loading = loadAltchaScript(this.el.dataset).then(
        () => {
          if (this.isDestroyed) return false;
          this.applyStrings();
          this.startVerification();
          return true;
        },
        (error) => {
          if (this.isDestroyed) return false;
          console.error('Failed to load the ALTCHA widget (blocked by CSP, network, or extension).', error);
          this.unavailable = true;
          this.heldSubmit.release();
          return false;
        }
      );
    }

    return this.loading;
  },

  onSubmit(event) {
    // Our own re-dispatch of a held submit: let LiveView have it.
    if (this.isDestroyed || this.heldSubmit.resubmitting) return;
    // Verified, or the widget cannot run here: the server decides.
    if (this.state === 'verified' || this.unavailable) return;

    if (!this.heldSubmit.hold(event)) return;
    this.heldFor = 0;

    if (this.loading) {
      this.loading.then((loaded) => loaded && !this.isDestroyed && this.startVerification());
    } else {
      this.load();
    }
  },

  onStateChange(state) {
    if (!state || this.isDestroyed) return;
    this.state = state;

    this.setMarker(state === 'error' ? UNREACHABLE_MARKER : null);

    if (state === 'verified' || state === 'error') {
      this.heldSubmit.release();
    } else if (state === 'expired' && this.heldSubmit.active) {
      this.startVerification();
    }
  },

  // A solve still running keeps the submit held, up to MAX_VERIFYING_HOLD_MS:
  // it ends in `verified`, `error` or `expired`, each of which moves the
  // submit on. Anything else (the script still loading, the widget idle) lets
  // the server answer.
  onHeldTimeout() {
    this.heldFor += PENDING_SUBMIT_TIMEOUT_MS;

    if (this.currentState() === 'verifying' && this.heldFor < MAX_VERIFYING_HOLD_MS) {
      this.heldSubmit.rearm();
    } else {
      console.warn('ALTCHA did not verify in time; submitting without it');
      this.heldSubmit.release();
    }
  },

  currentState() {
    return this.widget.getState ? this.widget.getState() : this.state;
  },

  // Starts the proof of work unless it is running or done.
  startVerification() {
    if (this.isDestroyed) return;
    const state = this.currentState();
    if (state === 'verifying' || state === 'verified') return;

    Promise.resolve(this.widget.verify()).catch((error) => {
      console.error('ALTCHA verification error:', error);
    });
  },

  // When the widget cannot produce a payload, a hidden input of our own posts
  // a marker (`value`) under the widget's field name, beside the widget's own
  // empty one; it follows it in the form, so its value is the one the server
  // reads. `null` removes it, once the widget moves on.
  setMarker(value) {
    if (value && !this.marker) {
      this.marker = document.createElement('input');
      this.marker.type = 'hidden';
      this.marker.name = this.widget.getAttribute('name');
      const formId = this.widget.getAttribute('form');
      if (formId) this.marker.setAttribute('form', formId);
      this.el.appendChild(this.marker);
    } else if (!value && this.marker) {
      this.marker.remove();
      this.marker = null;
    }

    if (this.marker) this.marker.value = value;
  },

  // The server spent this payload without completing the submit.
  reset() {
    this.setMarker(null);
    this.state = 'unverified';
    if (typeof this.widget.reset === 'function') this.widget.reset();
  },

  applyStrings() {
    const language = this.widget.getAttribute('language');
    const i18n = globalThis.$altcha?.i18n;
    if (!language || !i18n) return;

    let strings;
    try {
      strings = JSON.parse(this.el.dataset.altchaStrings || '{}');
    } catch {
      return;
    }

    // The widget matches its `language` lowercased (`pt-pt`), so the strings
    // are stored under that key.
    i18n.set(language.toLowerCase(), { ...(i18n.get('en') || {}), ...strings });
  }
};
