/**
 * Tests for the DashboardTour hook's positioning cache.
 *
 * The hook short-circuits in updated() when the step's anchor/placement are
 * unchanged, to avoid re-running layout work on unrelated LiveView patches.
 * The cache must be kept in sync for *every* layout path — including the
 * centered (anchorless) welcome step. A regression here is invisible in the
 * happy path but breaks Back-then-forward navigation: returning to a centered
 * step and then advancing to the same anchored step would leave the spotlight
 * unpositioned (full-page dim, no cut-out).
 */

import { afterEach, beforeEach, describe, expect, onTestFinished, test, vi } from 'vitest';
import { DashboardTour } from '../hooks/dashboard_tour';

function buildOverlay(anchor, placement) {
  const el = document.createElement('div');
  el.id = 'dashboard-tour';
  if (anchor) el.dataset.anchor = anchor;
  if (placement) el.dataset.placement = placement;

  el.innerHTML = `
    <div class="dashboard-tour__backdrop"></div>
    <div class="dashboard-tour__spotlight"></div>
    <div class="dashboard-tour__tooltip"></div>
  `;
  document.body.appendChild(el);
  return el;
}

function makeHook(el) {
  const hook = Object.assign(Object.create(DashboardTour), {
    el,
    pushEvent: vi.fn(),
  });
  return hook;
}

describe('DashboardTour layout cache', () => {
  beforeEach(() => {
    // Force the >= 1024px branch so the hook does not bail to viewport-too-small.
    window.matchMedia = vi.fn().mockReturnValue({ matches: true });
    // Run rAF callbacks synchronously so applySpotlightLayout completes.
    vi.stubGlobal('requestAnimationFrame', (cb) => {
      cb();
      return 1;
    });
    vi.stubGlobal('cancelAnimationFrame', vi.fn());
  });

  afterEach(() => {
    document.body.innerHTML = '';
    vi.unstubAllGlobals();
    vi.restoreAllMocks();
  });

  test('applyCenteredLayout records the centered step in the cache', () => {
    const el = buildOverlay(null, null);
    const hook = makeHook(el);
    // Pretend a previous anchored step left a stale cache.
    hook.lastAnchor = 'meetings';
    hook.lastPlacement = 'right';

    hook.applyCenteredLayout();

    expect(hook.lastAnchor).toBeUndefined();
    expect(hook.lastPlacement).toBe('bottom');
  });

  test('Back to centered then forward to the same anchored step repositions', async () => {
    // Step starts anchored.
    const el = buildOverlay('meetings', 'right');
    const target = document.createElement('div');
    target.dataset.tour = 'meetings';
    document.body.appendChild(target);

    const hook = makeHook(el);
    // position() resolves the anchor via a Promise; await it so the spotlight
    // layout (and the cache update inside it) has run before asserting.
    await hook.position({ scroll: false });

    // After positioning the anchored step, the cache reflects it.
    expect(hook.lastAnchor).toBe('meetings');
    expect(hook.lastPlacement).toBe('right');

    // Back to the centered welcome step: anchor/placement removed.
    delete el.dataset.anchor;
    delete el.dataset.placement;
    hook.updated();

    // The cache must no longer claim the anchored step.
    expect(hook.lastAnchor).toBeUndefined();

    // Forward again to the same anchored step.
    el.dataset.anchor = 'meetings';
    el.dataset.placement = 'right';
    const positionSpy = vi.spyOn(hook, 'position');
    hook.updated();

    // updated() must NOT early-return — it must re-run positioning so the
    // spotlight is placed over the anchor again.
    expect(positionSpy).toHaveBeenCalled();
  });
});

describe('DashboardTour missing anchor', () => {
  afterEach(() => {
    document.body.innerHTML = '';
    vi.useRealTimers();
  });

  test('an anchor that never appears is reported by name', async () => {
    vi.useFakeTimers();
    const hook = makeHook(buildOverlay('quick-actions', 'bottom'));

    hook.position();
    await vi.advanceTimersByTimeAsync(1500);

    expect(hook.pushEvent).toHaveBeenCalledExactlyOnceWith('tour:skip-step', {
      anchor: 'quick-actions',
    });
  });
});

describe('DashboardTour tooltip placement', () => {
  const VIEWPORT_WIDTH = 1280;
  const VIEWPORT_HEIGHT = 800;
  const TOOLTIP_WIDTH = 352;
  const TOOLTIP_HEIGHT = 180;

  // Places a tooltip of a fixed size against `rect` and returns the resulting
  // box, so assertions can talk about where the card actually landed.
  function place(rect, placement) {
    const el = buildOverlay(null, null);
    const hook = makeHook(el);
    const tooltip = el.querySelector('.dashboard-tour__tooltip');
    tooltip.getBoundingClientRect = () => ({
      width: TOOLTIP_WIDTH,
      height: TOOLTIP_HEIGHT,
    });

    hook.placeTooltip(tooltip, rect, placement);

    const top = parseFloat(tooltip.style.top);
    const left = parseFloat(tooltip.style.left);
    return { top, left, bottom: top + TOOLTIP_HEIGHT, right: left + TOOLTIP_WIDTH };
  }

  function anchorRect({ top, left, width = 200, height = 40 }) {
    return { top, left, width, height, bottom: top + height, right: left + width };
  }

  beforeEach(() => {
    vi.stubGlobal('innerWidth', VIEWPORT_WIDTH);
    vi.stubGlobal('innerHeight', VIEWPORT_HEIGHT);
  });

  afterEach(() => {
    document.body.innerHTML = '';
    vi.unstubAllGlobals();
    vi.restoreAllMocks();
  });

  test('a tooltip that would overflow the top is flipped below its anchor', () => {
    // The calendar's setup-checklist strip: pinned just under the 64px header,
    // so a card placed above it has nowhere to go.
    const rect = anchorRect({ top: 72, left: 300 });

    const box = place(rect, 'top');

    expect(box.top).toBeGreaterThanOrEqual(0);
    // Flipped, not merely nudged: it now sits below the anchor.
    expect(box.top).toBeGreaterThanOrEqual(rect.bottom);
  });

  test('a tooltip that would overflow the bottom is flipped above its anchor', () => {
    const rect = anchorRect({ top: VIEWPORT_HEIGHT - 60, left: 300 });

    const box = place(rect, 'bottom');

    expect(box.bottom).toBeLessThanOrEqual(VIEWPORT_HEIGHT);
    expect(box.bottom).toBeLessThanOrEqual(rect.top);
  });

  test('a tooltip is clamped when neither side of the anchor has room', () => {
    // Anchor taller than the viewport leaves no room above or below, so the
    // flip cannot help and only the clamp keeps the card readable.
    const rect = anchorRect({ top: -50, left: 300, height: VIEWPORT_HEIGHT + 100 });

    const box = place(rect, 'top');

    expect(box.top).toBeGreaterThanOrEqual(0);
    expect(box.bottom).toBeLessThanOrEqual(VIEWPORT_HEIGHT);
  });

  test('a tooltip beside an edge-hugging anchor stays within the viewport', () => {
    // `right` placement against an anchor flush to the right edge.
    const rect = anchorRect({ top: 300, left: VIEWPORT_WIDTH - 210 });

    const box = place(rect, 'right');

    expect(box.left).toBeGreaterThanOrEqual(0);
    expect(box.right).toBeLessThanOrEqual(VIEWPORT_WIDTH);
  });

  test('bottom_end right-aligns the card with its anchor and stays on screen', () => {
    // The user menu: top-right of the header, tooltip hangs down and left.
    const rect = anchorRect({ top: 12, left: VIEWPORT_WIDTH - 60, width: 48 });

    const box = place(rect, 'bottom_end');

    expect(box.top).toBeGreaterThanOrEqual(rect.bottom);
    expect(box.right).toBeLessThanOrEqual(VIEWPORT_WIDTH);
    expect(box.left).toBeGreaterThanOrEqual(0);
  });

  test('a placement with room to spare is left where it was asked for', () => {
    const rect = anchorRect({ top: 400, left: 500 });

    const box = place(rect, 'bottom');

    // 12px gap below the anchor, horizontally centred on it — no flip, no clamp.
    expect(box.top).toBe(rect.bottom + 12);
    expect(box.left).toBe(rect.left + rect.width / 2 - TOOLTIP_WIDTH / 2);
  });
});

describe('DashboardTour per-step fade', () => {
  beforeEach(() => {
    window.matchMedia = vi.fn().mockReturnValue({ matches: true });
    vi.stubGlobal('requestAnimationFrame', (cb) => {
      cb();
      return 1;
    });
    vi.stubGlobal('cancelAnimationFrame', vi.fn());
  });

  afterEach(() => {
    document.body.innerHTML = '';
    vi.unstubAllGlobals();
    vi.restoreAllMocks();
  });

  test('a step change fades the card in', () => {
    const el = buildOverlay(null, null);
    el.dataset.step = 'sidebar_nav';
    const hook = makeHook(el);
    hook.lastStep = 'welcome';

    const beginSpy = vi.spyOn(hook, 'beginStepEnter');
    hook.updated();

    // The step changed, so the fade was kicked off and the cache advanced.
    expect(beginSpy).toHaveBeenCalled();
    expect(hook.lastStep).toBe('sidebar_nav');
    // With rAF running synchronously, the card has already been released back
    // to fully visible after positioning.
    const tooltip = el.querySelector('.dashboard-tour__tooltip');
    expect(tooltip.classList.contains('is-entering')).toBe(false);
  });

  test('a step taking the place of a dropped one, at the same index, fades in', () => {
    const el = buildOverlay(null, null);
    el.dataset.step = 'user_menu';
    el.dataset.stepIndex = '2';
    const hook = makeHook(el);
    hook.lastStep = 'quick_actions';

    const beginSpy = vi.spyOn(hook, 'beginStepEnter');
    hook.updated();

    expect(beginSpy).toHaveBeenCalled();
  });

  test('beginStepEnter hides the card until the next frame releases it', () => {
    // Do NOT run rAF callbacks: the card must stay hidden until repositioned.
    vi.stubGlobal('requestAnimationFrame', () => 1);
    const el = buildOverlay(null, null);
    const hook = makeHook(el);
    const tooltip = el.querySelector('.dashboard-tour__tooltip');

    hook.beginStepEnter();
    expect(tooltip.classList.contains('is-entering')).toBe(true);

    // finishStepEnter only schedules the release for the next frame, so the
    // card is still hidden until that frame actually runs.
    hook.finishStepEnter();
    expect(tooltip.classList.contains('is-entering')).toBe(true);
  });

  test('an unrelated patch with no step change does not re-fade', async () => {
    const el = buildOverlay('meetings', 'right');
    el.dataset.step = 'quick_actions';
    const target = document.createElement('div');
    target.dataset.tour = 'meetings';
    document.body.appendChild(target);

    const hook = makeHook(el);
    await hook.position({ scroll: false });
    hook.lastStep = 'quick_actions';

    const beginSpy = vi.spyOn(hook, 'beginStepEnter');
    const positionSpy = vi.spyOn(hook, 'position');
    hook.updated();

    expect(beginSpy).not.toHaveBeenCalled();
    expect(positionSpy).not.toHaveBeenCalled();
  });
});

describe('DashboardTour keyboard', () => {
  let hook;

  // jsdom lays nothing out, so an element counts as rendered unless it, or
  // something around it, is hidden.
  beforeEach(() => {
    window.matchMedia = vi.fn().mockReturnValue({ matches: true });
    vi.spyOn(Element.prototype, 'getClientRects').mockImplementation(function () {
      return this.isConnected && !this.closest('[hidden]') ? [{}] : [];
    });
  });

  afterEach(() => {
    hook?.destroyed();
    hook = null;
    document.body.innerHTML = '';
    vi.restoreAllMocks();
  });

  function page(html) {
    document.body.innerHTML = html;
  }

  function mountTour() {
    const el = buildOverlay(null, null);
    el.dataset.step = 'welcome';
    const card = el.querySelector('.dashboard-tour__tooltip');
    card.tabIndex = -1;
    card.innerHTML = '<button id="skip">Skip</button>';
    hook = makeHook(el);
    hook.js = () => ({ setAttribute: (target, name, value) => target.setAttribute(name, value) });
    hook.mounted();
    return { el, card };
  }

  function goTo(el, step) {
    el.dataset.step = step;
    hook.updated();
  }

  // As LiveView does when the tour is over: the overlay fades out first.
  async function leave(el) {
    el.classList.add('dashboard-tour--leaving');
    await Promise.resolve();
  }

  function pressEscape(target = document.activeElement, init = {}) {
    target.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true, cancelable: true, ...init }));
  }

  const skips = () => hook.pushEvent.mock.calls.filter(([event]) => event === 'tour:skip').length;

  test('the card takes focus when the tour opens and at each step', () => {
    const { el, card } = mountTour();
    expect(document.activeElement).toBe(card);

    document.getElementById('skip').focus();
    goTo(el, 'sidebar_nav');
    expect(document.activeElement).toBe(card);
  });

  test('opening under a dialog, the card takes focus once it has closed', () => {
    vi.useFakeTimers();
    onTestFinished(() => vi.useRealTimers());
    page('<div role="dialog" id="dialog"><button id="inside"></button></div>');
    document.getElementById('inside').focus();
    const { card } = mountTour();

    vi.advanceTimersByTime(5000);
    expect(document.activeElement.id).toBe('inside');

    document.getElementById('dialog').hidden = true;
    vi.advanceTimersByTime(200);
    expect(document.activeElement).toBe(card);

    // It asks once: focus moved on since stays where it is.
    document.getElementById('skip').focus();
    vi.advanceTimersByTime(5000);
    expect(document.activeElement.id).toBe('skip');
  });

  test('a patch that leaves the step alone moves no focus', () => {
    page('<button id="elsewhere"></button>');
    mountTour();
    document.getElementById('elsewhere').focus();

    hook.updated();

    expect(document.activeElement.id).toBe('elsewhere');
  });

  test('a step change interrupts neither typing nor an open dialog', () => {
    page('<input id="field"><div role="dialog" id="dialog" hidden><button id="inside"></button></div>');
    const { el } = mountTour();

    document.getElementById('field').focus();
    goTo(el, 'sidebar_nav');
    expect(document.activeElement.id).toBe('field');

    document.getElementById('dialog').hidden = false;
    document.getElementById('inside').focus();
    goTo(el, 'user_menu');
    expect(document.activeElement.id).toBe('inside');
  });

  test('Escape skips the tour, wherever the focus is', () => {
    page('<button id="elsewhere"></button>');
    mountTour();

    pressEscape();
    expect(skips()).toBe(1);

    pressEscape(document.getElementById('elsewhere'));
    expect(skips()).toBe(2);
  });

  test('Escape in a field is the field\'s', () => {
    page('<input id="field">');
    mountTour();

    pressEscape(document.getElementById('field'));

    expect(skips()).toBe(0);
  });

  test.each(['dialog', 'menu', 'listbox'])('Escape closes an open %s alone', (role) => {
    page(`<div role="${role}" id="layer"></div>`);
    mountTour();
    const layer = document.getElementById('layer');
    // It is closed before the key reaches the tour.
    document.addEventListener('keydown', () => (layer.hidden = true), { once: true });

    pressEscape();
    expect(layer.hidden).toBe(true);
    expect(skips()).toBe(0);

    // Held down, the same press doesn't go on to end the tour.
    pressEscape(document.activeElement, { repeat: true });
    expect(skips()).toBe(0);

    pressEscape();
    expect(skips()).toBe(1);
  });

  test('an Escape something else has handled is left alone', () => {
    mountTour();
    document.addEventListener('keydown', (e) => e.preventDefault(), { once: true });

    pressEscape();

    expect(skips()).toBe(0);
  });

  test('Escape does nothing once the hook is gone', () => {
    mountTour();
    hook.destroyed();

    pressEscape(document.body);

    expect(skips()).toBe(0);
  });

  test('focus goes back to where it was when the tour ends', async () => {
    page('<h1>Calendar</h1><button id="before"></button>');
    document.getElementById('before').focus();
    const { el } = mountTour();
    document.getElementById('skip').focus();

    await leave(el);

    expect(document.activeElement.id).toBe('before');
  });

  test('focus goes to the heading when where it was has gone', async () => {
    page('<h1>Calendar</h1><button id="before"></button>');
    document.getElementById('before').focus();
    const { el } = mountTour();
    document.getElementById('before').remove();

    await leave(el);

    expect(document.activeElement.tagName).toBe('H1');
  });

  test('focus goes to the heading when nothing had it', async () => {
    page('<h1>Calendar</h1>');
    const { el } = mountTour();

    await leave(el);

    expect(document.activeElement.tagName).toBe('H1');
  });

  test('focus the host has moved elsewhere stays there when the tour ends', async () => {
    page('<h1>Calendar</h1><button id="before"></button><a id="link" href="#"></a>');
    document.getElementById('before').focus();
    const { el } = mountTour();
    document.getElementById('link').focus();

    await leave(el);

    expect(document.activeElement.id).toBe('link');
  });
});
