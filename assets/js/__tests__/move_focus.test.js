/**
 * Tests for move_focus.js: the element the server names takes the focus, or
 * the first of its fallbacks that can when it is gone or disabled.
 */

import { afterEach, beforeEach, describe, expect, test } from 'vitest';
import { MOVE_FOCUS_EVENT, installMoveFocus } from '../move_focus';

let uninstall;

function focusAfter(html, detail) {
  document.body.innerHTML = html;
  window.dispatchEvent(new CustomEvent(MOVE_FOCUS_EVENT, { detail }));
  return document.activeElement.id;
}

describe('focus moved by the server', () => {
  beforeEach(() => {
    uninstall = installMoveFocus();
  });

  afterEach(() => {
    uninstall();
    document.body.innerHTML = '';
  });

  const page = '<h1 id="title" tabindex="-1">Polls</h1><button id="add">New</button>';

  test('goes to the element named', () => {
    const html = `${page}<button id="row">Edit</button>`;
    expect(focusAfter(html, { id: 'row', fallbacks: ['add', 'title'] })).toBe('row');
  });

  test('goes to the first fallback on the page when the element is gone', () => {
    expect(focusAfter(page, { id: 'row', fallbacks: ['other-row', 'title'] })).toBe('title');
  });

  test('passes over an element that cannot take the focus', () => {
    const html = `${page}<button id="row" disabled>Edit</button>`;
    expect(focusAfter(html, { id: 'row', fallbacks: ['title'] })).toBe('title');
  });

  test('leaves the focus alone when nothing named is there', () => {
    document.body.innerHTML = page;
    document.getElementById('add').focus();
    window.dispatchEvent(new CustomEvent(MOVE_FOCUS_EVENT, { detail: { id: 'row' } }));
    expect(document.activeElement.id).toBe('add');
  });
});
