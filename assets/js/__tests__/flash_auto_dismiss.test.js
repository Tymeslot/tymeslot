/**
 * Tests for the Flash hook (utility_hooks.js), which dismisses a flash after
 * six seconds. It must do so by running the flash's own `phx-click` command:
 * a synthetic click would bubble to the window, and every open dialog's
 * `phx-click-away` would read it as a click outside and close.
 */

import { describe, it, expect, beforeEach, afterEach, vi } from 'vitest';
import { Flash } from '../utility_hooks';

const DISMISS = '[["push",{"event":"lv:clear-flash","value":{"key":"info"}}]]';

function mountHook({ phxClick = DISMISS, close } = {}) {
  const el = document.createElement('div');
  el.id = 'flash-info';
  if (phxClick) el.setAttribute('phx-click', phxClick);
  if (close !== undefined) el.dataset.close = close;
  document.body.append(el);

  const hook = Object.create(Flash);
  hook.el = el;
  hook.liveSocket = { execJS: vi.fn() };
  hook.mounted();
  return hook;
}

describe('Flash', () => {
  let hook;

  beforeEach(() => {
    vi.useFakeTimers();
    document.body.innerHTML = '';
  });

  afterEach(() => {
    hook?.destroyed();
    hook = null;
    vi.useRealTimers();
  });

  it('runs the dismiss command after six seconds', () => {
    hook = mountHook();

    vi.advanceTimersByTime(5999);
    expect(hook.liveSocket.execJS).not.toHaveBeenCalled();

    vi.advanceTimersByTime(1);
    expect(hook.liveSocket.execJS).toHaveBeenCalledWith(hook.el, DISMISS);
  });

  it('dispatches no click, so an open dialog is not dismissed by its click-away', () => {
    const clicks = vi.fn();
    window.addEventListener('click', clicks);
    hook = mountHook();

    vi.advanceTimersByTime(6000);

    expect(hook.liveSocket.execJS).toHaveBeenCalledTimes(1);
    expect(clicks).not.toHaveBeenCalled();
    window.removeEventListener('click', clicks);
  });

  it('leaves a flash without a dismiss command alone', () => {
    hook = mountHook({ phxClick: null });

    vi.advanceTimersByTime(6000);

    expect(hook.liveSocket.execJS).not.toHaveBeenCalled();
  });

  it('leaves a flash marked data-close="false" alone', () => {
    hook = mountHook({ close: 'false' });

    vi.advanceTimersByTime(6000);

    expect(hook.liveSocket.execJS).not.toHaveBeenCalled();
  });

  it('cancels the dismissal when the flash goes first', () => {
    hook = mountHook();
    hook.destroyed();

    vi.advanceTimersByTime(6000);

    expect(hook.liveSocket.execJS).not.toHaveBeenCalled();
    hook = null;
  });
});

// jsdom lays nothing out, so each element is given the box it would have.
function place(el, { top, height, left = 0, width = 300 }) {
  el.getBoundingClientRect = () => ({
    top,
    bottom: top + height,
    left,
    right: left + width,
    width,
    height,
  });
}

describe('Flash over a focused field', () => {
  let hook;
  let under;
  let elsewhere;

  beforeEach(() => {
    vi.useFakeTimers();
    document.body.innerHTML = '';

    under = document.createElement('input');
    elsewhere = document.createElement('input');
    document.body.append(under, elsewhere);
    place(under, { top: 700, height: 40 });
    place(elsewhere, { top: 100, height: 40 });
  });

  afterEach(() => {
    hook?.destroyed();
    hook = null;
    vi.useRealTimers();
  });

  function mountOverField() {
    const h = mountHook();
    place(h.el, { top: 690, height: 80 });
    h.yieldToFocus();
    return h;
  }

  it('steps aside while the field under it has the focus, and returns when it leaves', () => {
    hook = mountOverField();
    expect(hook.el.classList.contains('flash-yield')).toBe(false);

    under.focus();
    expect(hook.el.classList.contains('flash-yield')).toBe(true);

    elsewhere.focus();
    expect(hook.el.classList.contains('flash-yield')).toBe(false);

    under.focus();
    under.blur();
    expect(hook.el.classList.contains('flash-yield')).toBe(false);
  });

  it('steps aside at once when it appears over the field already focused', () => {
    under.focus();
    hook = mountOverField();

    expect(hook.el.classList.contains('flash-yield')).toBe(true);
  });

  it('keeps stepping aside after a patch rewrites its classes', () => {
    hook = mountOverField();
    under.focus();

    hook.el.className = '';
    hook.updated();

    expect(hook.el.classList.contains('flash-yield')).toBe(true);
  });

  it('stays for a focused control that is not a field', () => {
    const button = document.createElement('button');
    document.body.append(button);
    place(button, { top: 700, height: 40 });
    hook = mountOverField();

    button.focus();

    expect(hook.el.classList.contains('flash-yield')).toBe(false);
  });

  it('stops listening once gone', () => {
    hook = mountOverField();
    hook.destroyed();

    under.focus();

    expect(hook.el.classList.contains('flash-yield')).toBe(false);
    hook = null;
  });

  it('is not dismissed while it steps aside, and gets its full time once back', () => {
    hook = mountOverField();
    under.focus();

    vi.advanceTimersByTime(10000);
    expect(hook.liveSocket.execJS).not.toHaveBeenCalled();

    elsewhere.focus();
    vi.advanceTimersByTime(5999);
    expect(hook.liveSocket.execJS).not.toHaveBeenCalled();

    vi.advanceTimersByTime(1);
    expect(hook.liveSocket.execJS).toHaveBeenCalledTimes(1);
  });

  it('steps aside when a scroll brings the focused field under it', () => {
    hook = mountOverField();
    place(under, { top: 100, height: 40 });
    under.focus();
    expect(hook.el.classList.contains('flash-yield')).toBe(false);

    place(under, { top: 700, height: 40 });
    document.dispatchEvent(new Event('scroll'));

    expect(hook.el.classList.contains('flash-yield')).toBe(true);
  });
});
