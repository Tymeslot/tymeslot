/**
 * Tests for the ALTCHA Phoenix LiveView hook.
 *
 * Focus:
 * - the widget script is not fetched until the visitor touches the form, and
 *   is inserted once per page, with the page's CSP nonce;
 * - a submit made before the widget reports `verified` is held back and sent
 *   again once it does, released after fifteen seconds unless the widget is
 *   still solving then, and never held past the solve's own limit;
 * - a script that fails to load lets the submit through;
 * - on a page that is not a secure context nothing loads, and a submit goes
 *   straight through with the insecure-context marker;
 * - in a browser without WebAssembly nothing loads, and a submit goes straight
 *   through with no payload;
 * - the server's `captcha:reset` resets the widget.
 *
 * jsdom never fetches the script, so a test fires its `load` event itself, and
 * `altcha-widget` is a stand-in element with the methods the hook calls.
 */

import { afterEach, beforeAll, beforeEach, describe, expect, test, vi } from 'vitest';
import {
  AltchaHook,
  INSECURE_CONTEXT_MARKER,
  MAX_VERIFYING_HOLD_MS,
  UNREACHABLE_MARKER,
  resetAltchaScriptForTests
} from '../hooks/altcha_hook';

const flush = () => new Promise((resolve) => setTimeout(resolve, 0));

const SCRIPT_SRC = '/assets/altcha.js';
const scriptSelector = `script[src="${SCRIPT_SRC}"]`;
const CSS_HREF = '/assets/altcha-0123abcd.css';
const linkSelector = `link[rel="stylesheet"][href="${CSS_HREF}"]`;
const WORKER_SRC = '/assets/altcha-argon2id-worker-0123abcd.js';

class FakeWidget extends HTMLElement {
  constructor() {
    super();
    this.state = 'unverified';
    this.verifyCalls = 0;
    this.resetCalls = 0;
  }

  verify() {
    this.verifyCalls += 1;
    this.setState('verifying');
    return Promise.resolve();
  }

  reset() {
    this.resetCalls += 1;
    this.setState('unverified');
  }

  getState() {
    return this.state;
  }

  setState(state) {
    this.state = state;
    this.dispatchEvent(new CustomEvent('statechange', { detail: { state, payload: null } }));
  }
}

beforeAll(() => {
  customElements.define('altcha-widget', FakeWidget);
});

// `outside: true` renders the check after the form, naming it through the
// widget's `form` attribute, as the booking pages do.
function makeForm({
  id = 'booking-form',
  prefix = 'booking',
  outside = false,
  language = 'de'
} = {}) {
  const form = document.createElement('form');
  form.id = id;

  const name = document.createElement('input');
  name.type = 'text';
  name.name = `${prefix}[name]`;
  form.appendChild(name);

  const wrapper = document.createElement('div');
  wrapper.id = `${prefix}-altcha`;
  wrapper.dataset.altchaSrc = SCRIPT_SRC;
  wrapper.dataset.altchaCss = CSS_HREF;
  wrapper.dataset.altchaWorkerSrc = WORKER_SRC;
  wrapper.dataset.altchaStrings = JSON.stringify({ label: 'Ich bin kein Roboter' });

  const widget = document.createElement('altcha-widget');
  widget.setAttribute('name', `${prefix}[altcha]`);
  widget.setAttribute('language', language);
  wrapper.appendChild(widget);

  document.body.appendChild(form);

  if (outside) {
    widget.setAttribute('form', id);
    document.body.appendChild(wrapper);
  } else {
    form.appendChild(wrapper);
  }

  return { form, wrapper, widget, field: name };
}

function mountHook(wrapper) {
  const hook = Object.create(AltchaHook);
  hook.el = wrapper;
  hook.handlers = {};
  hook.handleEvent = (name, callback) => {
    hook.handlers[name] = callback;
  };
  hook.mounted();
  return hook;
}

function loadScript() {
  document.head.querySelector(scriptSelector).dispatchEvent(new Event('load'));
}

// Stands in for LiveView's window-level submit listener.
function captureSubmits() {
  const posted = [];
  const listener = (event) => {
    event.preventDefault();
    posted.push(event.target.id);
  };
  window.addEventListener('submit', listener);
  return { posted, stop: () => window.removeEventListener('submit', listener) };
}

describe('AltchaHook', () => {
  let submits;

  beforeEach(() => {
    resetAltchaScriptForTests();
    globalThis.$altcha = { i18n: { get: () => ({ label: 'I am not a robot' }), set: vi.fn() } };
    submits = captureSubmits();
  });

  afterEach(() => {
    submits.stop();
    vi.useRealTimers();
    vi.unstubAllGlobals();
    document.body.innerHTML = '';
    document.head.querySelectorAll('script, meta, link').forEach((el) => el.remove());
    delete globalThis.$altcha;
    delete globalThis.$tymeslotAltchaWorker;
  });

  describe('loading on interaction', () => {
    test('the script is injected once on the first focus', () => {
      const { wrapper, field } = makeForm();
      mountHook(wrapper);

      expect(document.head.querySelectorAll(scriptSelector)).toHaveLength(0);

      field.focus();
      field.dispatchEvent(new Event('input', { bubbles: true }));
      field.blur();
      field.focus();

      expect(document.head.querySelectorAll(scriptSelector)).toHaveLength(1);
    });

    test('a field already focused when the hook mounts loads the script', () => {
      const { wrapper, field } = makeForm();
      field.focus();

      mountHook(wrapper);

      expect(document.head.querySelectorAll(scriptSelector)).toHaveLength(1);
    });

    test('the stylesheet is linked and the worker address handed over with the script', () => {
      const { wrapper, field } = makeForm();
      mountHook(wrapper);

      expect(document.head.querySelectorAll(linkSelector)).toHaveLength(0);
      expect(globalThis.$tymeslotAltchaWorker).toBeUndefined();

      field.focus();
      field.blur();
      field.focus();

      expect(document.head.querySelectorAll(linkSelector)).toHaveLength(1);
      expect(globalThis.$tymeslotAltchaWorker).toBe(WORKER_SRC);
    });

    test('two forms on one page share the one script', () => {
      const first = makeForm();
      const second = makeForm({ id: 'other-form', prefix: 'other' });
      mountHook(first.wrapper);
      mountHook(second.wrapper);

      first.field.focus();
      second.field.focus();

      expect(document.head.querySelectorAll(scriptSelector)).toHaveLength(1);
    });

    test('the script carries the page nonce', () => {
      const meta = document.createElement('meta');
      meta.name = 'csp-nonce';
      meta.content = 'nonce-123';
      document.head.appendChild(meta);

      const { wrapper, field } = makeForm();
      mountHook(wrapper);
      field.focus();

      expect(document.head.querySelector(scriptSelector).nonce).toBe('nonce-123');
    });

    test('once loaded, the widget starts verifying and gets the page strings', async () => {
      const { wrapper, widget, field } = makeForm();
      mountHook(wrapper);

      field.focus();
      loadScript();
      await flush();

      expect(widget.verifyCalls).toBe(1);
      expect(globalThis.$altcha.i18n.set).toHaveBeenCalledWith('de', {
        label: 'Ich bin kein Roboter'
      });
    });
  });

  describe('the widget language', () => {
    test('strings are stored under the lowercased tag the widget looks them up by', async () => {
      const { wrapper, field } = makeForm({ language: 'pt-PT' });
      mountHook(wrapper);

      field.focus();
      loadScript();
      await flush();

      expect(globalThis.$altcha.i18n.set).toHaveBeenCalledTimes(1);
      expect(globalThis.$altcha.i18n.set).toHaveBeenCalledWith('pt-pt', {
        label: 'Ich bin kein Roboter'
      });
    });
  });

  describe('submitting before the widget is verified', () => {
    test('a submit before verified is held and re-sent after a statechange to verified', async () => {
      const { form, wrapper, widget } = makeForm();
      mountHook(wrapper);

      form.requestSubmit();
      expect(submits.posted).toEqual([]);

      loadScript();
      await flush();
      expect(widget.verifyCalls).toBe(1);
      expect(submits.posted).toEqual([]);

      widget.setState('verified');
      expect(submits.posted).toEqual(['booking-form']);
    });

    test('a submit after verified goes straight through', async () => {
      const { form, wrapper, widget, field } = makeForm();
      mountHook(wrapper);
      field.focus();
      loadScript();
      await flush();
      widget.setState('verified');

      form.requestSubmit();

      expect(submits.posted).toEqual(['booking-form']);
    });

    test('it is released after the timeout while the script is still loading', async () => {
      vi.useFakeTimers();
      const { form, wrapper } = makeForm();
      mountHook(wrapper);

      form.requestSubmit();
      await vi.advanceTimersByTimeAsync(14_999);
      expect(submits.posted).toEqual([]);

      await vi.advanceTimersByTimeAsync(1);
      expect(submits.posted).toEqual(['booking-form']);
    });

    test('a solve still running at the timeout keeps the submit held until verified', async () => {
      vi.useFakeTimers();
      const { form, wrapper, widget } = makeForm();
      mountHook(wrapper);
      const posted = [];
      const listener = (event) => posted.push(new FormData(event.target).getAll('booking[altcha]'));
      window.addEventListener('submit', listener);

      form.requestSubmit();
      loadScript();
      await vi.advanceTimersByTimeAsync(0);
      expect(widget.getState()).toBe('verifying');

      await vi.advanceTimersByTimeAsync(40_000);
      expect(submits.posted).toEqual([]);
      expect(widget.resetCalls).toBe(0);

      const payload = document.createElement('input');
      payload.type = 'hidden';
      payload.name = 'booking[altcha]';
      payload.value = 'solved-payload';
      widget.appendChild(payload);
      widget.setState('verified');
      window.removeEventListener('submit', listener);

      expect(submits.posted).toEqual(['booking-form']);
      expect(posted).toEqual([['solved-payload']]);
    });

    test('a solve that never finishes releases the submit at its limit', async () => {
      vi.useFakeTimers();
      const { form, wrapper } = makeForm();
      mountHook(wrapper);

      form.requestSubmit();
      loadScript();
      await vi.advanceTimersByTimeAsync(MAX_VERIFYING_HOLD_MS - 1);
      expect(submits.posted).toEqual([]);

      await vi.advanceTimersByTimeAsync(1);
      expect(submits.posted).toEqual(['booking-form']);
    });

    test('a solve that fails after the timeout releases the submit then', async () => {
      vi.useFakeTimers();
      const { form, wrapper, widget } = makeForm();
      mountHook(wrapper);

      form.requestSubmit();
      loadScript();
      await vi.advanceTimersByTimeAsync(20_000);
      expect(submits.posted).toEqual([]);

      widget.setState('error');
      expect(submits.posted).toEqual(['booking-form']);
    });

    test('a widget error releases the held submit with the unreachable marker', async () => {
      const { form, wrapper, widget } = makeForm();
      mountHook(wrapper);
      const posted = [];
      const listener = (event) => posted.push(new FormData(event.target).getAll('booking[altcha]'));
      window.addEventListener('submit', listener);

      form.requestSubmit();
      loadScript();
      await flush();
      widget.setState('error');
      window.removeEventListener('submit', listener);

      expect(submits.posted).toEqual(['booking-form']);
      expect(posted).toEqual([[UNREACHABLE_MARKER]]);
    });

    test('the marker posts with a form the check renders outside of', async () => {
      const { form, wrapper, widget } = makeForm({ outside: true });
      mountHook(wrapper);

      form.requestSubmit();
      loadScript();
      await flush();
      widget.setState('error');

      expect(new FormData(form).getAll('booking[altcha]')).toEqual([UNREACHABLE_MARKER]);
    });

    test('the marker goes once the widget verifies again', async () => {
      const { form, wrapper, widget } = makeForm();
      mountHook(wrapper);

      form.requestSubmit();
      loadScript();
      await flush();
      widget.setState('error');
      widget.setState('verifying');

      expect(new FormData(form).getAll('booking[altcha]')).toEqual([]);
    });

    test('captcha:reset clears the marker', async () => {
      const { form, wrapper, widget } = makeForm();
      const hook = mountHook(wrapper);

      form.requestSubmit();
      loadScript();
      await flush();
      widget.setState('error');
      hook.handlers['captcha:reset']({});

      expect(new FormData(form).getAll('booking[altcha]')).toEqual([]);
    });

    test('a script that fails to load lets the submit through', async () => {
      const { form, wrapper } = makeForm();
      mountHook(wrapper);

      form.requestSubmit();
      document.head.querySelector(scriptSelector).dispatchEvent(new Event('error'));
      await flush();

      expect(submits.posted).toEqual(['booking-form']);

      form.requestSubmit();
      expect(submits.posted).toEqual(['booking-form', 'booking-form']);
    });
  });

  describe('on a page that is not a secure context', () => {
    beforeEach(() => vi.stubGlobal('isSecureContext', false));

    test('a submit goes straight through with the insecure-context marker', () => {
      const { form, wrapper, field } = makeForm();
      mountHook(wrapper);
      const posted = [];
      const listener = (event) => posted.push(new FormData(event.target).getAll('booking[altcha]'));
      window.addEventListener('submit', listener);

      field.focus();
      form.requestSubmit();
      window.removeEventListener('submit', listener);

      expect(submits.posted).toEqual(['booking-form']);
      expect(posted).toEqual([[INSECURE_CONTEXT_MARKER]]);
      expect(document.head.querySelector(scriptSelector)).toBeNull();
    });

    test('the marker posts with a form the check renders outside of', () => {
      const { form, wrapper } = makeForm({ outside: true });
      mountHook(wrapper);

      expect(new FormData(form).getAll('booking[altcha]')).toEqual([INSECURE_CONTEXT_MARKER]);
    });

    test('destroying the hook is safe', () => {
      const { wrapper } = makeForm();
      const hook = mountHook(wrapper);

      expect(() => hook.destroyed()).not.toThrow();
    });
  });

  describe('in a browser without WebAssembly', () => {
    beforeEach(() => vi.stubGlobal('WebAssembly', undefined));

    test('a submit goes straight through with no payload and no marker', () => {
      const { form, wrapper, field } = makeForm();
      const hook = mountHook(wrapper);
      const posted = [];
      const listener = (event) => posted.push(new FormData(event.target).getAll('booking[altcha]'));
      window.addEventListener('submit', listener);

      field.focus();
      form.requestSubmit();
      window.removeEventListener('submit', listener);

      expect(submits.posted).toEqual(['booking-form']);
      expect(posted).toEqual([[]]);
      expect(document.head.querySelector(scriptSelector)).toBeNull();
      expect(() => hook.destroyed()).not.toThrow();
    });
  });

  describe('rendered outside the form it names', () => {
    test('typing in that form loads the widget, and a submit waits for it', async () => {
      const { form, wrapper, widget, field } = makeForm({ outside: true });
      expect(form.contains(wrapper)).toBe(false);
      mountHook(wrapper);

      field.dispatchEvent(new Event('input', { bubbles: true }));
      expect(document.head.querySelector(scriptSelector)).not.toBeNull();

      form.requestSubmit();
      loadScript();
      await flush();
      expect(submits.posted).toEqual([]);

      widget.setState('verified');
      expect(submits.posted).toEqual(['booking-form']);
    });
  });

  describe('after the hook is destroyed', () => {
    test('a submit is not held and no verification starts', async () => {
      const { form, wrapper, widget, field } = makeForm();
      const hook = mountHook(wrapper);
      field.focus();

      hook.destroyed();
      loadScript();
      await flush();

      form.requestSubmit();

      expect(submits.posted).toEqual(['booking-form']);
      expect(widget.verifyCalls).toBe(0);
    });
  });

  describe('captcha:reset', () => {
    test('captcha:reset calls reset()', async () => {
      const { wrapper, widget, field } = makeForm();
      const hook = mountHook(wrapper);
      field.focus();
      loadScript();
      await flush();
      widget.setState('verified');

      hook.handlers['captcha:reset']({});

      expect(widget.resetCalls).toBe(1);
    });

    test('after a reset, the next submit is held until verified again', async () => {
      const { form, wrapper, widget, field } = makeForm();
      const hook = mountHook(wrapper);
      field.focus();
      loadScript();
      await flush();
      widget.setState('verified');

      hook.handlers['captcha:reset']({});
      form.requestSubmit();
      expect(submits.posted).toEqual([]);

      widget.setState('verified');
      expect(submits.posted).toEqual(['booking-form']);
    });
  });
});
