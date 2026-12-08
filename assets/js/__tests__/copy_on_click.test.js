/**
 * The dashboard's copy buttons (`CopyOnClick`): a click copies the text and
 * answers with a toast, in the page's language and with the look its outcome
 * calls for, including on plain HTTP, where the browser has no clipboard.
 */

import { afterEach, beforeAll, beforeEach, describe, expect, test, vi } from 'vitest';
import { CopyOnClick } from '../utility_hooks';
import { installCopyToast } from '../copy_toast';

const GERMAN_FAILURE = 'Kopieren nicht möglich';

const clickCopy = async () => {
  const el = document.createElement('button');
  el.dataset.copyText = 'https://example.com/alice';
  // The look must come from the outcome, not from a word like "fail" in it.
  el.dataset.copyFeedback = 'Link zu "Fail-safe" kopiert';
  document.body.appendChild(el);
  CopyOnClick.mounted.call({ el });
  el.click();
  await vi.advanceTimersByTimeAsync(0);
};

const toast = () => {
  const el = document.querySelector('body > .fixed');
  return { text: el.querySelector('p').textContent, red: el.classList.contains('bg-red-50') };
};

describe('CopyOnClick', () => {
  beforeAll(() => installCopyToast());

  beforeEach(() => {
    vi.useFakeTimers();
    vi.spyOn(console, 'error').mockImplementation(() => {});
    document.body.innerHTML = `<div id="app-flash-group" data-copy-failure="${GERMAN_FAILURE}"></div>`;
  });

  afterEach(() => {
    vi.useRealTimers();
    vi.unstubAllGlobals();
    vi.restoreAllMocks();
  });

  test('a copy writes the text and confirms it in the button\'s words', async () => {
    const writeText = vi.fn().mockResolvedValue();
    vi.stubGlobal('navigator', { clipboard: { writeText } });

    await clickCopy();

    expect(writeText).toHaveBeenCalledWith('https://example.com/alice');
    expect(toast()).toEqual({ text: 'Link zu "Fail-safe" kopiert', red: false });
  });

  test('a page without a clipboard says so in its own language, as an error', async () => {
    vi.stubGlobal('navigator', {});

    await clickCopy();

    expect(toast()).toEqual({ text: GERMAN_FAILURE, red: true });
  });

  test('a refused copy says so in the page\'s language, as an error', async () => {
    vi.stubGlobal('navigator', { clipboard: { writeText: vi.fn().mockRejectedValue(new Error('no')) } });

    await clickCopy();

    expect(toast()).toEqual({ text: GERMAN_FAILURE, red: true });
  });
});
