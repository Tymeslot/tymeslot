/**
 * The dashboard's copy buttons (`CopyOnClick`): a click copies the text and
 * answers with a toast, in the page's language and with the look its outcome
 * calls for, including on plain HTTP, where the browser has no
 * `navigator.clipboard` and the text is copied with `execCommand`.
 */

import { afterEach, beforeAll, beforeEach, describe, expect, test, vi } from 'vitest';
import { CopyOnClick } from '../utility_hooks';
import { installCopyToast } from '../copy_toast';

const GERMAN_FAILURE = 'Kopieren nicht möglich';

// jsdom has no `execCommand`. A browser's copies the selection of the focused
// field, so this one does too.
const stubExecCommand = (allowed) => {
  const copied = [];
  document.execCommand = vi.fn(() => {
    const field = document.activeElement;
    if (!allowed || field.tagName !== 'TEXTAREA') return false;
    copied.push(field.value.slice(field.selectionStart, field.selectionEnd));
    return true;
  });
  return copied;
};

const clickCopy = async (host = document.body) => {
  const el = document.createElement('button');
  el.dataset.copyText = 'https://example.com/alice';
  // The look must come from the outcome, not from a word like "fail" in it.
  el.dataset.copyFeedback = 'Link zu "Fail-safe" kopiert';
  host.appendChild(el);
  CopyOnClick.mounted.call({ el });
  el.click();
  await vi.advanceTimersByTimeAsync(0);
  return el;
};

const toast = () => {
  const el = document.querySelector('body > .fixed');
  return { text: el.querySelector('p').textContent, red: el.classList.contains('bg-red-50') };
};

describe('CopyOnClick', () => {
  beforeAll(() => installCopyToast());

  beforeEach(() => {
    vi.useFakeTimers();
    document.body.innerHTML = `<div id="app-flash-group" data-copy-failure="${GERMAN_FAILURE}"></div>`;
  });

  afterEach(() => {
    vi.useRealTimers();
    vi.unstubAllGlobals();
    delete document.execCommand;
  });

  test('a copy writes the text and confirms it in the button\'s words', async () => {
    const writeText = vi.fn().mockResolvedValue();
    vi.stubGlobal('navigator', { clipboard: { writeText } });

    await clickCopy();

    expect(writeText).toHaveBeenCalledWith('https://example.com/alice');
    expect(toast()).toEqual({ text: 'Link zu "Fail-safe" kopiert', red: false });
  });

  describe.each([
    ['a page without a clipboard', () => ({})],
    ['a refused write', () => ({ clipboard: { writeText: vi.fn().mockRejectedValue(new Error('no')) } })]
  ])('%s', (_case, navigatorStub) => {
    beforeEach(() => vi.stubGlobal('navigator', navigatorStub()));

    test('still copies the text, and leaves the focus on the button', async () => {
      const copied = stubExecCommand(true);

      const button = await clickCopy();

      expect(copied).toEqual(['https://example.com/alice']);
      expect(toast()).toEqual({ text: 'Link zu "Fail-safe" kopiert', red: false });
      expect(document.activeElement).toBe(button);
      expect(document.querySelector('textarea')).toBeNull();
    });

    test('says so in the page\'s language, as an error, when that fails too', async () => {
      stubExecCommand(false);

      const button = await clickCopy();

      expect(toast()).toEqual({ text: GERMAN_FAILURE, red: true });
      expect(document.activeElement).toBe(button);
      expect(document.querySelector('textarea')).toBeNull();
    });
  });

  test('a button in a dialog copies from inside it, where the focus may go', async () => {
    vi.stubGlobal('navigator', {});
    stubExecCommand(true);
    const dialog = document.createElement('div');
    dialog.setAttribute('role', 'dialog');
    document.body.appendChild(dialog);
    const focused = [];
    dialog.addEventListener('focusin', (e) => focused.push(e.target.tagName));

    const button = await clickCopy(dialog);

    expect(focused).toEqual(['TEXTAREA', 'BUTTON']);
    expect(document.activeElement).toBe(button);
  });
});
