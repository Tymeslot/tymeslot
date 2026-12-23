/**
 * Tests for focus_first_error.js: after a refused submit the first refused
 * field in reading order takes the focus, whether it marks itself or is a
 * control of a refused question, and a page with none keeps its focus.
 */

import { afterEach, beforeEach, describe, expect, test } from 'vitest';
import { FOCUS_FIRST_ERROR_EVENT, installFocusFirstError } from '../focus_first_error';

let uninstall;

function refuse(html) {
  document.body.innerHTML = `${html}<button id="submit">Book</button>`;
  document.getElementById('submit').focus();
  window.dispatchEvent(new CustomEvent(FOCUS_FIRST_ERROR_EVENT));
  return document.activeElement.id;
}

describe('focus on the first refused field', () => {
  beforeEach(() => {
    uninstall = installFocusFirstError();
  });

  afterEach(() => {
    uninstall();
    document.body.innerHTML = '';
  });

  test('goes to the first field marked invalid', () => {
    const focused = refuse(`
      <input id="phone">
      <input id="name" aria-invalid="true">
      <input id="email" aria-invalid="true">
    `);
    expect(focused).toBe('name');
  });

  test('goes to the first control of a refused question', () => {
    const focused = refuse(`
      <div><input id="answered"></div>
      <div data-invalid>
        <input type="hidden" id="token">
        <button id="choice-a">A</button>
        <button id="choice-b">B</button>
      </div>
      <input id="name" aria-invalid="true">
    `);
    expect(focused).toBe('choice-a');
  });

  test('stays where it is when no field was refused', () => {
    expect(refuse('<input id="name" aria-invalid="false">')).toBe('submit');
  });
});
