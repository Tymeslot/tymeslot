/**
 * `copyText` copies by selection where the clipboard API is missing. iOS Safari
 * copies nothing from `select()` alone, so the whole text must also be selected
 * explicitly with `setSelectionRange`.
 */

import { afterEach, describe, expect, test, vi } from 'vitest';
import { copyText } from '../copy_text';

describe('copyText without navigator.clipboard', () => {
  afterEach(() => {
    vi.restoreAllMocks();
    vi.unstubAllGlobals();
    delete document.execCommand;
  });

  test('selects the whole text by range before copying', async () => {
    vi.stubGlobal('navigator', {});
    const text = 'https://example.com/alice';
    const ranges = [];
    vi.spyOn(HTMLTextAreaElement.prototype, 'setSelectionRange').mockImplementation(function (start, end) {
      ranges.push([start, end, this.value]);
    });
    document.execCommand = vi.fn(() => true);

    expect(await copyText(text)).toBe(true);

    expect(ranges).toEqual([[0, text.length, text]]);
    expect(document.execCommand).toHaveBeenCalledWith('copy');
  });
});
